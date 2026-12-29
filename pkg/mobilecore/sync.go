package mobilecore

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/pi-dal/sakamoto/pkg/sourcesync"
)

// ValidateS3SettingsJSON checks non-secret connection settings before storage.
func ValidateS3SettingsJSON(settings string) error {
	var s sourcesync.Settings
	if json.Unmarshal([]byte(settings), &s) != nil {
		return errors.New("invalid S3 settings")
	}
	_, err := s.ObjectURL()
	return err
}

// SyncSourcesS3JSON is the shared TUI/iOS/Android wire contract. Credentials
// stay device-local; generated config JSON is never an accepted source name.
// The caller adopts bundle then saves baseline, never the reverse.
func SyncSourcesS3JSON(settings, credentials, local, baseline string) (string, error) {
	request := NewS3SyncRequest()
	return request.Run(settings, credentials, local, baseline)
}

// S3SyncRequest binds the caller's lifetime to both signed HTTP requests.
type S3SyncRequest struct {
	ctx              context.Context
	cancel           context.CancelFunc
	client           *http.Client
	mu               sync.Mutex
	conflictETag     string
	conflictNames    string
	conflictSnapshot string
}

func NewS3SyncRequest() *S3SyncRequest {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	return &S3SyncRequest{ctx: ctx, cancel: cancel}
}

func (r *S3SyncRequest) Cancel() { r.cancel() }

func (r *S3SyncRequest) ConflictETag() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.conflictETag
}

func (r *S3SyncRequest) ConflictNamesJSON() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.conflictNames
}

func (r *S3SyncRequest) ConflictSnapshotJSON() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.conflictSnapshot
}

func (r *S3SyncRequest) Run(settings, credentials, local, baseline string) (string, error) {
	return r.run(settings, credentials, local, baseline, sourcesync.Resolution{}, "")
}

func (r *S3SyncRequest) RunWithChoice(settings, credentials, local, baseline, choice, reviewedETag string) (string, error) {
	parsed := sourcesync.ConflictChoice(choice)
	if parsed != sourcesync.ChoiceUseDevice && parsed != sourcesync.ChoiceUseCloud {
		return "", errors.New("invalid S3 conflict resolution choice")
	}
	return r.run(settings, credentials, local, baseline, sourcesync.Resolution{Choice: parsed}, reviewedETag)
}

func (r *S3SyncRequest) RunWithResolution(settings, credentials, local, baseline, resolutionJSON, reviewedETag string) (string, error) {
	var res sourcesync.Resolution
	if json.Unmarshal([]byte(resolutionJSON), &res) != nil || res.IsEmpty() || reviewedETag == "" {
		return "", errors.New("invalid S3 conflict resolution request")
	}
	return r.run(settings, credentials, local, baseline, res, reviewedETag)
}

func (r *S3SyncRequest) run(settings, credentials, local, baseline string, res sourcesync.Resolution, reviewedETag string) (string, error) {
	defer r.Cancel()
	r.mu.Lock()
	r.conflictETag = ""
	r.conflictNames = ""
	r.conflictSnapshot = ""
	r.mu.Unlock()
	var s sourcesync.Settings
	var c sourcesync.Credentials
	var base sourcesync.Baseline
	if json.Unmarshal([]byte(settings), &s) != nil || json.Unmarshal([]byte(credentials), &c) != nil {
		return "", errors.New("invalid S3 settings or credentials")
	}
	if baseline != "" && json.Unmarshal([]byte(baseline), &base) != nil {
		return "", errors.New("invalid S3 baseline; restore local sync state")
	}
	bundle, err := sourcesync.Decode(local)
	if err != nil {
		return "", err
	}
	result, err := sourcesync.SyncWithResolution(r.ctx, s, c, bundle, base, res, reviewedETag, r.client)
	if err != nil {
		var conflictErr *sourcesync.ConflictError
		if errors.As(err, &conflictErr) {
			namesJSON, _ := json.Marshal(conflictErr.Conflicts)
			snapJSON, _ := json.Marshal(conflictErr.Snapshot())
			r.mu.Lock()
			r.conflictETag = conflictErr.ETag
			r.conflictNames = string(namesJSON)
			r.conflictSnapshot = string(snapJSON)
			r.mu.Unlock()
		}
		return "", err
	}
	raw, err := json.Marshal(result)
	return string(raw), err
}

func ValidateSourceBundleJSON(raw string) error { _, err := sourcesync.Decode(raw); return err }

// ValidateSourceFile checks a single syncable source file (supporting both
// S3's conf/-prefixed and iCloud's unprefixed relative .conf names).
func ValidateSourceFile(name, content string) error {
	normalized := name
	if strings.HasSuffix(strings.ToLower(normalized), ".conf") && !strings.HasPrefix(normalized, "conf/") {
		normalized = "conf/" + normalized
	}
	return sourcesync.ValidateFile(normalized, content)
}
