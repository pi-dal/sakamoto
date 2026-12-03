package icloud

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/pkg/sourcesync"
)

// settingsSource is portable intent stored in sakamoto.yaml and exchanged as a
// structured cloud file in the format iOS and Android already sync. Only node
// sources and routing rules travel; proxy chains, chain exits, fingerprints,
// API credentials and sync settings stay on their device.
type settingsSource struct {
	name    string
	present func(*config.Config) bool
	export  func(*config.Config) []byte
	adopt   func(*config.Config, []byte) error
}

var settingsSources = []settingsSource{
	{
		name:    "policy.json",
		present: func(c *config.Config) bool { return len(c.PolicyRules) > 0 },
		export: func(c *config.Config) []byte {
			rows := make([]sourcesync.Policy, 0, len(c.PolicyRules))
			for _, r := range c.PolicyRules {
				rows = append(rows, sourcesync.Policy{Match: r.Match, Action: r.Action})
			}
			raw, _ := json.Marshal(rows)
			return raw
		},
		adopt: func(c *config.Config, raw []byte) error {
			var rows []sourcesync.Policy
			if err := json.Unmarshal(raw, &rows); err != nil {
				return err
			}
			c.PolicyRules = nil
			for _, r := range rows {
				c.PolicyRules = append(c.PolicyRules, config.PolicyRule{Match: r.Match, Action: r.Action})
			}
			return c.ValidatePolicy()
		},
	},
	{
		name:    "subscriptions.json",
		present: func(c *config.Config) bool { return len(c.Subscriptions) > 0 },
		export: func(c *config.Config) []byte {
			rows := make([]sourcesync.Subscription, 0, len(c.Subscriptions))
			for _, s := range c.Subscriptions {
				rows = append(rows, sourcesync.Subscription{Name: s.Name, URL: s.URL, Format: s.Format})
			}
			raw, _ := json.Marshal(rows)
			return raw
		},
		adopt: func(c *config.Config, raw []byte) error {
			var rows []sourcesync.Subscription
			if err := json.Unmarshal(raw, &rows); err != nil {
				return err
			}
			c.Subscriptions = nil
			for _, s := range rows {
				c.Subscriptions = append(c.Subscriptions, config.SubSource{Name: s.Name, URL: s.URL, Format: s.Format})
			}
			return nil
		},
	},
}

func settingsSourceNamed(name string) *settingsSource {
	for i := range settingsSources {
		if settingsSources[i].name == name {
			return &settingsSources[i]
		}
	}
	return nil
}

// canonicalSetting validates a structured file with the same rules every
// platform applies and folds Swift/Kotlin/Go JSON spelling into one form, so
// key order or escaped slashes never look like an edit or a conflict.
func canonicalSetting(name string, data []byte) ([]byte, error) {
	b := sourcesync.Bundle{Version: 1, Files: map[string]string{name: string(data)}}
	if err := b.Validate(); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	return []byte(sourcesync.Canonical(b).Files[name]), nil
}

// includeSetting syncs a setting once it exists anywhere: configured locally,
// already mirrored, already in the cloud, or previously synchronized (so an
// emptied list is published as [] instead of looking deleted).
func includeSetting(s settingsSource, localDir string, cfg *config.Config, known bool) bool {
	_, local := os.Lstat(filepath.Join(localDir, s.name))
	_, remote := os.Lstat(filepath.Join(cfg.ICloud.Directory, s.name))
	return known || s.present(cfg) || !os.IsNotExist(local) || !os.IsNotExist(remote)
}

// mirrorSetting writes the local cloud copy from sakamoto.yaml, which stays
// the single source of truth on the desktop.
func mirrorSetting(s settingsSource, localDir string, cfg *config.Config, readSource func(string) ([]byte, bool, error)) error {
	path := filepath.Join(localDir, s.name)
	want := s.export(cfg)
	if current, exists, err := readSource(path); err == nil && exists && string(current) == string(want) {
		return nil
	}
	return atomic(path, want)
}

// adoptSetting saves a downloaded setting into sakamoto.yaml before the mirror
// and baseline are updated, refusing to overwrite a concurrent local edit.
func adoptSetting(s settingsSource, cfg *config.Config, cfgPath string, data []byte) error {
	if cfgPath != "" {
		latest, err := config.Load(cfgPath)
		if err != nil {
			return err
		}
		if string(s.export(latest)) != string(s.export(cfg)) {
			return fmt.Errorf("%s changed locally during iCloud sync; retry", s.name)
		}
		if err := s.adopt(latest, data); err != nil {
			return fmt.Errorf("%s: %w", s.name, err)
		}
		if err := latest.Save(cfgPath); err != nil {
			return err
		}
	}
	return s.adopt(cfg, data)
}
