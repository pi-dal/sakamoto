// Package sourcesync exchanges validated source bundles across S3-compatible
// stores. It never carries generated configurations or device credentials.
package sourcesync

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path"
	"sort"
	"strings"

	"github.com/pi-dal/sakamoto/pkg/mobileconf"
)

const MaxBytes = 32 << 20

type Bundle struct {
	Version  int               `json:"version"`
	MainConf string            `json:"main_conf,omitempty"`
	Files    map[string]string `json:"files"`
}
type Policy struct {
	Match  string `json:"match"`
	Action string `json:"action"`
}
type Subscription struct {
	Name   string `json:"name"`
	URL    string `json:"url"`
	Format string `json:"format"`
}
type Baseline struct {
	Target   string            `json:"target"`
	Hashes   map[string]string `json:"hashes"`
	MainConf string            `json:"main_conf,omitempty"`
}

type ConflictChoice string

const (
	ChoiceNone      ConflictChoice = ""
	ChoiceUseDevice ConflictChoice = "use_device"
	ChoiceUseCloud  ConflictChoice = "use_cloud"
	AbsentETag                     = "*"
)

type FileAction string

const (
	ActionUseDevice FileAction = "use_device"
	ActionUseCloud  FileAction = "use_cloud"
	ActionCustom    FileAction = "custom"
	ActionDelete    FileAction = "delete"
)

type FileResolution struct {
	Action  FileAction `json:"action"`
	Content string     `json:"content,omitempty"`
}

type Resolution struct {
	Choice   ConflictChoice            `json:"choice,omitempty"`
	Files    map[string]FileResolution `json:"files,omitempty"`
	MainConf string                    `json:"main_conf,omitempty"`
}

func (r Resolution) IsEmpty() bool {
	return r.Choice == ChoiceNone && len(r.Files) == 0 && r.MainConf == ""
}

type ConflictFile struct {
	Name      string `json:"name"`
	Local     string `json:"local,omitempty"`
	HasLocal  bool   `json:"has_local"`
	Remote    string `json:"remote,omitempty"`
	HasRemote bool   `json:"has_remote"`
}

type MainConfConflict struct {
	Local  string `json:"local,omitempty"`
	Remote string `json:"remote,omitempty"`
}

type ConflictSnapshot struct {
	ETag     string            `json:"etag"`
	Files    []ConflictFile    `json:"files"`
	MainConf *MainConfConflict `json:"main_conf,omitempty"`
}

// ConflictError carries the reviewed remote ETag, every conflicting source
// name, and both copies' contents so mobile clients can inspect, edit and
// resolve reviewed conflicts conditionally without overwriting concurrent edits.
type ConflictError struct {
	Message   string
	ETag      string
	Conflicts []string
	Files     []ConflictFile
	MainConf  *MainConfConflict
}

func (e *ConflictError) Error() string { return e.Message }

func (e *ConflictError) Snapshot() ConflictSnapshot {
	var mainCopy *MainConfConflict
	if e.MainConf != nil {
		cp := *e.MainConf
		mainCopy = &cp
	}
	return ConflictSnapshot{
		ETag:     e.ETag,
		Files:    append([]ConflictFile(nil), e.Files...),
		MainConf: mainCopy,
	}
}

func ValidName(name string) bool {
	if name == "nodes.txt" || name == "policy.json" || name == "subscriptions.json" || name == GroupsFile {
		return true
	}
	if !strings.HasPrefix(name, "conf/") || !strings.HasSuffix(name, ".conf") || path.Clean(name) != name || strings.ContainsAny(name, "\\\x00\r\n") {
		return false
	}
	for _, part := range strings.Split(name, "/") {
		if part == "" || strings.HasPrefix(part, ".") {
			return false
		}
	}
	return true
}

// Canonical folds structured source JSON into a common representation so Swift,
// Kotlin and Go key ordering cannot fabricate edits or conflicts.
func Canonical(b Bundle) Bundle {
	files := make(map[string]string, len(b.Files))
	for name, content := range b.Files {
		switch name {
		case GroupsFile:
			if groups, err := DecodeGroups(content); err == nil {
				content, _ = groups.JSON()
			}
		case "policy.json":
			var rows []Policy
			if json.Unmarshal([]byte(content), &rows) == nil {
				if rows == nil {
					rows = []Policy{}
				}
				raw, _ := json.Marshal(rows)
				content = string(raw)
			}
		case "subscriptions.json":
			var rows []Subscription
			if json.Unmarshal([]byte(content), &rows) == nil {
				if rows == nil {
					rows = []Subscription{}
				}
				raw, _ := json.Marshal(rows)
				content = string(raw)
			}
		}
		files[name] = content
	}
	b.Files = files
	return b
}
func Decode(raw string) (Bundle, error) {
	if len(raw) > MaxBytes {
		return Bundle{}, errors.New("source bundle exceeds 32 MiB")
	}
	var b Bundle
	if err := json.Unmarshal([]byte(raw), &b); err != nil {
		return b, errors.New("invalid source bundle JSON")
	}
	if b.Files == nil {
		b.Files = map[string]string{}
	}
	if err := b.Validate(); err != nil {
		return b, err
	}
	return Canonical(b), nil
}
func ValidateFile(name, content string) error {
	if !ValidName(name) || len(content) > MaxBytes {
		return errors.New("invalid source name or bundle size")
	}
	switch name {
	case GroupsFile:
		if _, err := DecodeGroups(content); err != nil {
			return err
		}
	case "nodes.txt":
		for _, line := range strings.Split(content, "\n") {
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			nodes, _ := mobileconf.ParseShareLines([]string{line})
			if len(nodes) != 1 {
				return errors.New("invalid node source in bundle")
			}
		}
	case "policy.json":
		var rules []Policy
		if err := json.Unmarshal([]byte(content), &rules); err != nil {
			return errors.New("invalid policy source")
		}
		for _, r := range rules {
			if _, _, _, err := mobileconf.NormalizePolicyRule(r.Match, r.Action); err != nil {
				return errors.New("invalid policy rule in bundle")
			}
		}
	case "subscriptions.json":
		var subs []Subscription
		if err := json.Unmarshal([]byte(content), &subs); err != nil {
			return errors.New("invalid subscription source")
		}
		for _, s := range subs {
			if strings.TrimSpace(s.Name) == "" || !mobileconf.IsRemote(s.URL) || mobileconf.ValidSource(s.URL) != nil {
				return errors.New("invalid subscription source")
			}
			switch s.Format {
			case "", "auto", "singbox", "clash", "base64":
			default:
				return errors.New("invalid subscription format")
			}
		}
	default:
		if _, err := mobileconf.ParseDocument(content, mobileconf.Hooks{}); err != nil {
			return fmt.Errorf("invalid conf source: %s", name)
		}
	}
	return nil
}

func (b Bundle) Validate() error {
	if b.Version != 1 || len(b.Files) > 128 {
		return errors.New("unsupported source bundle version or too many files")
	}
	size := 0
	for name, content := range b.Files {
		size += len(content)
		if size > MaxBytes {
			return errors.New("invalid source name or bundle size")
		}
		if err := ValidateFile(name, content); err != nil {
			return err
		}
	}
	if b.MainConf != "" {
		if !strings.HasPrefix(b.MainConf, "conf/") || !ValidName(b.MainConf) {
			return errors.New("invalid main conf path")
		}
		visiting, done := map[string]bool{}, map[string]bool{}
		var visit func(string, int) error
		visit = func(name string, depth int) error {
			if depth > 8 || visiting[name] {
				return errors.New("conf include cycle or depth limit")
			}
			if done[name] {
				return nil
			}
			content, ok := b.Files[name]
			if !ok {
				return errors.New("conf include missing from source bundle")
			}
			doc, err := mobileconf.ParseDocument(content, mobileconf.Hooks{})
			if err != nil {
				return errors.New("invalid conf include")
			}
			visiting[name] = true
			for _, inc := range doc.Includes {
				inc = strings.TrimSpace(inc)
				if inc == "" || mobileconf.IsRemote(inc) {
					continue
				}
				child := path.Join(path.Dir(name), inc)
				if !ValidName(child) || path.IsAbs(inc) || strings.Contains(inc, "..") {
					return errors.New("unsafe conf include")
				}
				if err := visit(child, depth+1); err != nil {
					return err
				}
			}
			delete(visiting, name)
			done[name] = true
			return nil
		}
		if err := visit(b.MainConf, 0); err != nil {
			return err
		}
	}
	return nil
}
func Hash(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:])
}
func baseline(b Bundle, target string) Baseline {
	result := Baseline{Target: target, Hashes: map[string]string{}, MainConf: b.MainConf}
	for name, value := range b.Files {
		result.Hashes[name] = Hash(value)
	}
	return result
}

// Merge is a three-way merge per source. Unknown differing copies and deletions
// are conflicts; no timestamps or device clocks decide which copy wins.
func Merge(local, remote Bundle, base Baseline) (Bundle, []string, error) {
	return MergeWithChoice(local, remote, base, ChoiceNone)
}

// MergeWithChoice resolves only conflicting items according to choice while
// still merging non-conflicting one-sided updates normally.
func MergeWithChoice(local, remote Bundle, base Baseline, choice ConflictChoice) (Bundle, []string, error) {
	return MergeWithResolution(local, remote, base, Resolution{Choice: choice})
}

// MergeWithResolution resolves conflicting items per file (including user-edited
// merged content or explicit deletions) and/or main_conf selection while still
// merging non-conflicting one-sided updates via three-way merge.
func MergeWithResolution(local, remote Bundle, base Baseline, res Resolution) (Bundle, []string, error) {
	if res.Choice != ChoiceNone && res.Choice != ChoiceUseDevice && res.Choice != ChoiceUseCloud {
		return Bundle{}, nil, errors.New("invalid conflict resolution choice")
	}
	for name, fr := range res.Files {
		if !ValidName(name) {
			return Bundle{}, nil, errors.New("invalid source name or bundle size")
		}
		switch fr.Action {
		case ActionUseDevice, ActionUseCloud, ActionCustom, ActionDelete:
		default:
			return Bundle{}, nil, errors.New("invalid conflict resolution choice")
		}
	}
	if res.MainConf != "" && (!strings.HasPrefix(res.MainConf, "conf/") || !ValidName(res.MainConf)) {
		return Bundle{}, nil, errors.New("invalid main conf path")
	}

	merged := Bundle{Version: 1, Files: map[string]string{}}
	names := map[string]bool{}
	for n := range local.Files {
		names[n] = true
	}
	for n := range remote.Files {
		names[n] = true
	}
	for n := range base.Hashes {
		names[n] = true
	}
	for n := range res.Files {
		names[n] = true
	}
	downloadSet := map[string]bool{}
	customResolved := map[string]bool{}
	ordered := make([]string, 0, len(names))
	for n := range names {
		ordered = append(ordered, n)
	}
	sort.Strings(ordered)
	var firstMessage string
	conflictSet := map[string]bool{}
	var mainConflict *MainConfConflict
	recordConflict := func(msg string, items ...string) {
		if firstMessage == "" {
			firstMessage = msg
		}
		for _, item := range items {
			if item != "" {
				conflictSet[item] = true
			}
		}
	}
	resolveFor := func(name string) (FileResolution, bool) {
		if fr, ok := res.Files[name]; ok {
			return fr, true
		}
		switch res.Choice {
		case ChoiceUseDevice:
			return FileResolution{Action: ActionUseDevice}, true
		case ChoiceUseCloud:
			return FileResolution{Action: ActionUseCloud}, true
		default:
			return FileResolution{}, false
		}
	}
	applyDecision := func(name string, l string, le bool, r string, re bool, fr FileResolution) {
		switch fr.Action {
		case ActionUseDevice:
			if le {
				merged.Files[name] = l
			}
		case ActionUseCloud:
			if re {
				merged.Files[name] = r
				if !le || l != r {
					downloadSet[name] = true
				}
			} else if le && len(res.Files) > 0 {
				downloadSet[name] = true
			}
		case ActionCustom:
			merged.Files[name] = fr.Content
			customResolved[name] = true
		case ActionDelete:
			if le {
				downloadSet[name] = true
			}
		}
	}
	for _, name := range ordered {
		l, le := local.Files[name]
		r, re := remote.Files[name]
		prev, known := base.Hashes[name]
		if explicit, hasExplicit := res.Files[name]; hasExplicit {
			applyDecision(name, l, le, r, re, explicit)
			continue
		}
		switch {
		case le && re && l == r:
			merged.Files[name] = l
		case !le && !re:
			if known {
				if fr, ok := resolveFor(name); ok {
					applyDecision(name, l, le, r, re, fr)
				} else {
					recordConflict(fmt.Sprintf("sync conflict: source removed: %s", name), name)
				}
			}
		case !le && re:
			if known {
				if fr, ok := resolveFor(name); ok {
					applyDecision(name, l, le, r, re, fr)
				} else {
					recordConflict(fmt.Sprintf("sync conflict: local source removed: %s", name), name)
				}
				continue
			}
			merged.Files[name] = r
			downloadSet[name] = true
		case le && !re:
			if known {
				if fr, ok := resolveFor(name); ok {
					applyDecision(name, l, le, r, re, fr)
				} else {
					recordConflict(fmt.Sprintf("sync conflict: remote source removed: %s", name), name)
				}
				continue
			}
			merged.Files[name] = l
		case known && Hash(l) == prev:
			merged.Files[name] = r
			downloadSet[name] = true
		case known && Hash(r) == prev:
			merged.Files[name] = l
		default:
			if fr, ok := resolveFor(name); ok {
				applyDecision(name, l, le, r, re, fr)
			} else {
				recordConflict(fmt.Sprintf("sync conflict: both copies changed: %s", name), name)
			}
		}
	}

	var downloads []string
	for name := range downloadSet {
		downloads = append(downloads, name)
	}
	sort.Strings(downloads)

	switch {
	case local.MainConf == remote.MainConf:
		merged.MainConf = local.MainConf
	case local.MainConf == "" && base.MainConf == "":
		merged.MainConf = remote.MainConf
	case remote.MainConf == "" && base.MainConf == "":
		merged.MainConf = local.MainConf
	case base.MainConf == local.MainConf:
		merged.MainConf = remote.MainConf
	case base.MainConf == remote.MainConf:
		merged.MainConf = local.MainConf
	default:
		switch {
		case res.MainConf != "":
			merged.MainConf = res.MainConf
		case res.Choice == ChoiceUseCloud && len(res.Files) == 0:
			merged = withConf(merged, remote)
			downloads = replaceConfDownloads(downloads, local, remote)
		case res.Choice == ChoiceUseDevice && len(res.Files) == 0:
			merged = withConf(merged, local)
			downloads = stripConfDownloads(downloads)
		case res.Choice == ChoiceUseCloud:
			merged.MainConf = remote.MainConf
		case res.Choice == ChoiceUseDevice:
			merged.MainConf = local.MainConf
		default:
			mainConflict = &MainConfConflict{Local: local.MainConf, Remote: remote.MainConf}
			recordConflict("sync conflict: main conf changed on both devices", local.MainConf, remote.MainConf)
		}
	}
	if firstMessage != "" {
		conflicts := make([]string, 0, len(conflictSet))
		for item := range conflictSet {
			conflicts = append(conflicts, item)
		}
		sort.Strings(conflicts)
		conflictFiles := make([]ConflictFile, 0, len(conflicts))
		for _, item := range conflicts {
			l, le := local.Files[item]
			r, re := remote.Files[item]
			conflictFiles = append(conflictFiles, ConflictFile{
				Name:      item,
				Local:     l,
				HasLocal:  le,
				Remote:    r,
				HasRemote: re,
			})
		}
		return Bundle{}, nil, &ConflictError{
			Message:   firstMessage,
			Conflicts: conflicts,
			Files:     conflictFiles,
			MainConf:  mainConflict,
		}
	}
	if err := merged.Validate(); err != nil {
		return Bundle{}, nil, err
	}
	merged = Canonical(merged)
	if len(customResolved) > 0 {
		finalDownloads := map[string]bool{}
		for _, name := range downloads {
			finalDownloads[name] = true
		}
		for name := range customResolved {
			l, le := local.Files[name]
			if !le || merged.Files[name] != l {
				finalDownloads[name] = true
			}
		}
		downloads = make([]string, 0, len(finalDownloads))
		for name := range finalDownloads {
			downloads = append(downloads, name)
		}
		sort.Strings(downloads)
	}
	return merged, downloads, nil
}

func stripConfDownloads(downloads []string) []string {
	var out []string
	for _, name := range downloads {
		if !strings.HasPrefix(name, "conf/") {
			out = append(out, name)
		}
	}
	return out
}

func replaceConfDownloads(downloads []string, local, remote Bundle) []string {
	out := stripConfDownloads(downloads)
	for name, body := range remote.Files {
		if strings.HasPrefix(name, "conf/") {
			if localBody, ok := local.Files[name]; !ok || localBody != body {
				out = append(out, name)
			}
		}
	}
	sort.Strings(out)
	return out
}
