// Package watch implements ordered fallback groups through sing-box's gRPC API.
package watch

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/experiment"
	"github.com/pi-dal/sakamoto/internal/icloud"
	"github.com/pi-dal/sakamoto/internal/recovery"
	"github.com/pi-dal/sakamoto/internal/s3sync"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/pi-dal/sakamoto/internal/sysproxy"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const steadyProxyVerifyInterval = 5 * time.Minute

type probeSchedule struct {
	healthyRounds int
}

func (s *probeSchedule) reset() { s.healthyRounds = 0 }

func (s *probeSchedule) record(healthy bool) {
	if healthy {
		s.healthyRounds = min(3, s.healthyRounds+1)
	} else {
		s.healthyRounds = 0
	}
}

func (s *probeSchedule) nextDelay(base time.Duration, learning bool) time.Duration {
	if base <= 0 {
		base = 30 * time.Second
	}
	mult := [...]time.Duration{1, 2, 4, 10}[s.healthyRounds]
	delay := base * mult
	if maxIdle := max(base, 5*time.Minute); delay > maxIdle {
		delay = maxIdle
	}
	if learning && delay > time.Minute {
		delay = max(base, time.Minute)
	}
	return delay
}

func shouldSyncSystemProxy(hadCheck, wantManaged, lastWantManaged bool, proxyKey, lastProxyKey string, hasStateFile bool, lastSync, now time.Time) bool {
	if !hadCheck || wantManaged != lastWantManaged || proxyKey != lastProxyKey {
		return true
	}
	if !wantManaged {
		return hasStateFile
	}
	if !hasStateFile {
		return true
	}
	return now.Sub(lastSync) >= steadyProxyVerifyInterval
}

// Event reports a watcher transition to the TUI or logs.
type Event struct {
	Time    time.Time
	Message string
	Level   string // "info" | "switch" | "error"
}

type Watcher struct {
	cfg     *config.Config
	cfgPath string
	dialFn  func(ctx context.Context) (*sbclient.Client, error)

	events              chan Event
	healthy             map[string]int // Candidate tag to consecutive healthy checks for recovery.
	lastSnap            *daemon.Groups
	lastSwitch          map[string]time.Time // Selector tag to most recent SelectOutbound we issued.
	recoveryCh          chan recoveryRequest
	lastRecovery        time.Time
	lastLearning        time.Time
	learningCooldown    map[string]time.Time
	learningBusy        atomic.Bool
	learningWorkers     sync.WaitGroup
	version             string
	apiConnected        atomic.Bool
	maintenanceHeld     atomic.Bool
	heldFn              func(string) bool
	loadConfigFn        func(string) (*config.Config, error)
	maintenanceInterval time.Duration
	s3ApplyCh           chan struct{}
	repairFn            func(context.Context, string, svc.RepairOptions) (svc.RepairResult, error)
}

type configCache struct {
	valid   bool
	modTime time.Time
	size    int64
	cfg     *config.Config
}

func (c *configCache) load(path string, loadFn func(string) (*config.Config, error)) (*config.Config, error) {
	st, statErr := os.Stat(path)
	if statErr == nil && c.valid && st.ModTime().Equal(c.modTime) && st.Size() == c.size {
		return c.cfg, nil
	}
	if loadFn == nil {
		loadFn = config.Load
	}
	cfg, err := loadFn(path)
	if err == nil && statErr == nil {
		c.valid = true
		c.modTime = st.ModTime()
		c.size = st.Size()
		c.cfg = cfg
	} else {
		c.valid = false
		c.cfg = nil
	}
	return cfg, err
}

func New(cfg *config.Config, dialFn func(ctx context.Context) (*sbclient.Client, error)) *Watcher {
	return &Watcher{
		cfg:        cfg,
		cfgPath:    config.DefaultPath(),
		dialFn:     dialFn,
		events:     make(chan Event, 64),
		healthy:    map[string]int{},
		lastSwitch: map[string]time.Time{},
		recoveryCh: make(chan recoveryRequest, 1),
		s3ApplyCh:  make(chan struct{}, 1),
		repairFn:   svc.RepairAt,
	}
}

func (w *Watcher) SetConfigPath(path string) { w.cfgPath = path }
func (w *Watcher) SetVersion(version string) { w.version = version }

// Events returns the read-only transition stream.
func (w *Watcher) Events() <-chan Event { return w.events }

func (w *Watcher) emit(level, format string, args ...any) {
	select {
	case w.events <- Event{Time: time.Now(), Level: level, Message: fmt.Sprintf(format, args...)}:
	default: // Drop when full instead of blocking the main loop.
	}
}

// queueS3Apply coalesces download notifications while a repair is running.
func (w *Watcher) queueS3Apply() {
	select {
	case w.s3ApplyCh <- struct{}{}:
	default:
	}
}

func (w *Watcher) handleS3Report(optedIn bool, report s3sync.SyncReport) {
	queueApply := optedIn && report.S3AutoApply && report.Downloaded
	for _, message := range report.Messages {
		if queueApply && message == s3sync.DownloadedManualMessage {
			message = "Sources downloaded from S3; automatic apply queued"
		}
		w.emit("info", "S3: %s", message)
	}
	if queueApply {
		w.queueS3Apply()
	}
}

func orUnknown(v string) string {
	if v == "" {
		return "unknown"
	}
	return v
}

// applyS3Loop uses the supervisor's checked regeneration path. It is a separate
// worker so DNS/TUN reconciliation is not blocked during core verification, and
// the supervisor retains ownership of validation and rollback.
func (w *Watcher) applyS3Loop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-w.s3ApplyCh:
			if w.repairFn == nil {
				continue
			}
			cfg, err := config.Load(w.cfgPath)
			if err != nil {
				w.emit("error", "S3 auto-apply skipped: cannot reload configuration: %v", err)
				continue
			}
			if !cfg.S3.Enabled || !cfg.S3AutoApply {
				w.emit("info", "S3 auto-apply skipped: sync or automatic apply was disabled")
				continue
			}
			repairCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
			result, err := w.repairFn(repairCtx, w.cfgPath, svc.RepairOptions{
				Regenerate:    true,
				Restart:       true,
				OnlyIfRunning: true,
			})
			cancel()
			if result.Problem == "core_stopped" {
				w.emit("info", "S3 sources staged while core is stopped; regenerate and connect to apply")
				continue
			}
			if err != nil {
				w.emit("error", "S3 auto-apply failed (state=%s stage=%s problem=%s): %v",
					orUnknown(result.State), orUnknown(result.Stage), orUnknown(result.Problem), err)
				continue
			}
			if result.Verified && result.Action == "regenerated" {
				w.emit("info", "S3 sources applied: configuration regenerated and core verified")
				continue
			}
			w.emit("error", "S3 auto-apply did not activate the new configuration (action=%s verified=%t): %s", result.Action, result.Verified, result.Detail)
		}
	}
}

// Run reconnects on stream failure and exits when ctx is canceled.
func (w *Watcher) Run(ctx context.Context) error {
	defer w.learningWorkers.Wait()
	ready := make(chan error, 1)
	go w.serveRecovery(ctx, ready)
	select {
	case err := <-ready:
		if err != nil {
			return err
		} // A second watcher must not control selectors.
	case <-ctx.Done():
		return ctx.Err()
	}
	go w.applyS3Loop(ctx)
	if err := w.prepareLearning(); err != nil {
		w.emit("error", "auto: verification setup failed: %v", err)
	}
	go w.proxyLoop(ctx)
	backoff := time.Second
	for {
		if w.refreshMaintenanceHeld() {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(5 * time.Second):
				continue
			}
		}
		sockPath := filepath.Join(filepath.Dir(w.cfgPath), svc.SockName)
		if _, statErr := os.Lstat(sockPath); statErr == nil {
			if statusReply, statusErr := svc.SendTo(sockPath, "status"); statusErr == nil && !strings.HasPrefix(statusReply, "connected") {
				backoff = time.Second
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(5 * time.Second):
					continue
				}
			}
		}
		connectedAt := time.Now()
		err := w.runOnce(ctx)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if time.Since(connectedAt) >= time.Minute {
			backoff = time.Second
		}
		w.emit("error", "API disconnected: %v; reconnecting in %s", err, backoff)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
		if backoff < 30*time.Second {
			backoff *= 2
		}
	}
}

func (w *Watcher) proxyLoop(ctx context.Context) {
	stateFile := filepath.Join(filepath.Dir(w.cfgPath), "proxy-restore.json")
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	var lastSync time.Time
	var lastS3Sync time.Time
	var cfgCache configCache
	var lastProxySync time.Time
	var lastWantManaged bool
	var lastProxyKey string
	var hadProxyCheck bool
	for {
		if w.refreshMaintenanceHeld() {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				continue
			}
		}
		cfg, err := cfgCache.load(w.cfgPath, w.loadConfigFn)
		if err == nil {
			if cfg.S3.Enabled && time.Since(lastS3Sync) >= time.Minute {
				lastS3Sync = time.Now()
				report, err := s3sync.Sync(ctx, w.cfgPath)
				if err != nil {
					w.emit("error", "S3 sync failed: %v", err)
				} else {
					w.handleS3Report(cfg.S3AutoApply, report)
				}
			}
			if cfg.ICloud.Enabled && time.Since(lastSync) >= time.Minute {
				lastSync = time.Now()
				updates, syncErr := icloud.SyncConfig(w.cfgPath, cfg)
				if syncErr != nil {
					w.emit("error", "iCloud sync failed: %v", syncErr)
				} else {
					for _, item := range updates {
						w.emit("info", "iCloud: %s", item)
					}
				}
			}
			status, e := svc.SendTo(filepath.Join(filepath.Dir(w.cfgPath), svc.SockName), "status")
			connected := e == nil && strings.HasPrefix(status, "connected")
			wantManaged := connected && cfg.SystemProxy.Enabled && cfg.MixedInbound.Enabled
			proxyKey := fmt.Sprintf("%v|%s|%v|%d", cfg.SystemProxy.Enabled, cfg.SystemProxy.Service, cfg.MixedInbound.Enabled, cfg.MixedInbound.Port)
			_, beforeErr := os.Stat(stateFile)
			now := time.Now()
			needProxySync := shouldSyncSystemProxy(hadProxyCheck, wantManaged, lastWantManaged, proxyKey, lastProxyKey, beforeErr == nil, lastProxySync, now)
			if needProxySync {
				if err = sysproxy.Sync(stateFile, cfg, connected, sysproxy.Networksetup); err != nil {
					w.emit("error", "system proxy sync failed: %v", err)
				} else {
					hadProxyCheck = true
					lastWantManaged = wantManaged
					lastProxyKey = proxyKey
					lastProxySync = now
					_, afterErr := os.Stat(stateFile)
					if os.IsNotExist(beforeErr) && afterErr == nil {
						w.emit("info", "system HTTP/HTTPS proxy enabled for browsers on port %d", cfg.MixedInbound.Port)
					}
					if beforeErr == nil && os.IsNotExist(afterErr) {
						w.emit("info", "previous system proxy settings restored")
					}
				}
			}
		} else {
			w.emit("error", "could not read sidecar config: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (w *Watcher) runOnce(ctx context.Context) error {
	c, err := w.dialFn(ctx)
	if err != nil {
		return err
	}
	defer c.Close()
	defer w.apiConnected.Store(false)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	maintenanceInterval := w.maintenanceInterval
	if maintenanceInterval <= 0 {
		maintenanceInterval = 10 * time.Second
	}
	maintenance := time.NewTicker(maintenanceInterval)
	defer maintenance.Stop()
	var cfgCache configCache
	w.refreshMaintenanceHeld()
	w.lastSnap = nil // Never evaluate a stale snapshot from a prior API connection.
	w.emit("info", "connected to sing-box API")

	groupsCh, errCh := c.SubscribeGroups(ctx)
	modeCh, modeErrCh := c.SubscribeClashMode(ctx)
	clashMode := "rule"
	var connectionCh <-chan *daemon.ConnectionEvents
	var connectionErrors <-chan error
	var logCh <-chan *daemon.Log
	var logErrors <-chan error
	var autoCancel context.CancelFunc
	defer func() {
		if autoCancel != nil {
			autoCancel()
		}
	}()
	tracker := experiment.NewTracker(w.cfg.Experiment.Threshold)
	startAuto := func() {
		if autoCancel != nil {
			return
		}
		var subCtx context.Context
		subCtx, autoCancel = context.WithCancel(ctx)
		connectionCh, connectionErrors = c.SubscribeConnections(subCtx, 5*time.Second)
		logCh, logErrors = c.SubscribeLog(subCtx)
	}
	if w.experimentEnabled() {
		startAuto()
	}
	var schedule probeSchedule
	probeTimer := time.NewTimer(schedule.nextDelay(w.cfg.CheckInterval, w.experimentEnabled()))
	defer probeTimer.Stop()
	resetProbeTimer := func(d time.Duration) {
		if !probeTimer.Stop() {
			select {
			case <-probeTimer.C:
			default:
			}
		}
		probeTimer.Reset(d)
	}
	var settle *time.Timer
	var settleCh <-chan time.Time
	var started int64
	var roundAccepted bool
	defer func() {
		if settle != nil {
			settle.Stop()
		}
	}()
	type testDispatchResult struct {
		started       int64
		roundAccepted bool
		testedTags    []string
	}
	testDoneCh := make(chan testDispatchResult, 1)
	testInFlight := false
	startTests := func() {
		if testInFlight {
			return
		}
		var tags []string
		seenTags := map[string]bool{}
		for _, chain := range w.cfg.Fallbacks {
			for _, tag := range chain {
				if !seenTags[tag] {
					seenTags[tag] = true
					tags = append(tags, tag)
				}
			}
		}
		if len(tags) == 0 {
			return
		}
		testInFlight = true
		go func(tags []string) {
			// Whole-second native history requires crossing a timestamp boundary
			// before dispatch, so a previous quick result is not current-round data.
			boundary := time.Now().Truncate(time.Second).Add(time.Second)
			timer := time.NewTimer(time.Until(boundary))
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			res := testDispatchResult{
				started:       boundary.Unix(),
				roundAccepted: true,
				testedTags:    tags,
			}
			if w.refreshMaintenanceHeld() {
				res.roundAccepted = false
				select {
				case testDoneCh <- res:
				case <-ctx.Done():
				}
				return
			}
			var wg sync.WaitGroup
			var failed atomic.Bool
			sem := make(chan struct{}, 4)
			for _, tag := range tags {
				select {
				case sem <- struct{}{}:
				case <-ctx.Done():
					wg.Wait()
					return
				}
				wg.Add(1)
				go func(tag string) {
					defer wg.Done()
					defer func() { <-sem }()
					if w.refreshMaintenanceHeld() {
						failed.Store(true)
						return
					}
					testCtx, cancel := context.WithTimeout(ctx, sbclient.URLTestRequestTimeout)
					err := c.URLTest(testCtx, tag)
					cancel()
					if err != nil {
						failed.Store(true)
						if ctx.Err() == nil {
							w.emit("error", "URL test %s request failed: %v", tag, err)
						}
					}
				}(tag)
			}
			wg.Wait()
			res.roundAccepted = !failed.Load()
			select {
			case testDoneCh <- res:
			case <-ctx.Done():
			}
		}(tags)
	}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-maintenance.C:
			if w.refreshMaintenanceHeld() {
				return fmt.Errorf("maintenance hold")
			}
		case err := <-errCh:
			return err
		case err := <-modeErrCh:
			if code := status.Code(err); code == codes.Unimplemented || code == codes.NotFound {
				modeCh = nil
				modeErrCh = nil
				continue
			}
			return err
		case modeVal, ok := <-modeCh:
			if !ok {
				modeCh = nil
				continue
			}
			nextMode := strings.ToLower(strings.TrimSpace(modeVal.GetMode()))
			if nextMode == "" {
				nextMode = "rule"
			}
			if nextMode != clashMode {
				clashMode = nextMode
				if clashMode == "rule" {
					schedule.reset()
					resetProbeTimer(time.Millisecond)
				}
			}
		case err := <-connectionErrors:
			return err
		case err := <-logErrors:
			return err
		case events, ok := <-connectionCh:
			if !ok {
				return fmt.Errorf("auto connection stream closed")
			}
			if w.experimentEnabled() && events != nil && !events.Reset_ {
				for _, ev := range events.Events {
					if candidate := tracker.ObserveConnection(ev, time.Now()); candidate != nil {
						w.considerLearning(ctx, *candidate)
					}
				}
			}
		case entry, ok := <-logCh:
			if !ok {
				return fmt.Errorf("auto log stream closed")
			}
			if w.experimentEnabled() && entry != nil && !entry.Reset_ {
				proxyHealthyChecked := false
				proxyHealthy := false
				for _, msg := range entry.Messages {
					if msg.Level != daemon.LogLevel_ERROR && !w.cfg.Experiment.CFRegionBlock {
						continue
					}
					if w.cfg.Experiment.Mode == "auto" {
						if candidate := tracker.ObserveFailure(msg.Message, time.Now(), true); candidate != nil {
							w.considerLearning(ctx, *candidate)
						}
					}
					if w.cfg.Experiment.CFRegionBlock {
						if !proxyHealthyChecked {
							proxyHealthy = w.proxyHealthy()
							proxyHealthyChecked = true
						}
						if candidate := tracker.ObserveRegionBlock(msg.Message, time.Now(), proxyHealthy); candidate != nil {
							w.considerLearning(ctx, *candidate)
						}
					}
				}
			}
		case g, ok := <-groupsCh:
			if !ok {
				return fmt.Errorf("groups stream closed")
			}
			selectionChanged := w.fallbackSelectionChanged(w.lastSnap, g)
			w.lastSnap = g // Consume results continuously; sleeping would stall the stream.
			w.apiConnected.Store(true)
			if selectionChanged && settleCh == nil && !testInFlight {
				schedule.reset()
				if clashMode == "rule" && w.hasEligibleFallbackSelector(g) {
					resetProbeTimer(w.cfg.CheckInterval)
				}
			}
		case req := <-w.recoveryCh:
			if req.ctx.Err() != nil {
				continue
			}
			if w.learningBusy.Load() {
				req.reply <- "busy"
				continue
			}
			latest, err := cfgCache.load(w.cfgPath, w.loadConfigFn)
			if err != nil {
				req.reply <- "unavailable"
				continue
			}
			w.cfg = latest
			decision := recoveryDecision(w.cfg.FallbackEnabled, w.cfg.Fallbacks["MainProxy"], w.lastSnap, settleCh != nil || testInFlight, w.lastRecovery, time.Now())
			if decision == "queued" {
				w.lastRecovery = time.Now()
				schedule.reset()
				req.reply <- "queued"
				startTests()
				w.emit("info", "on-demand URL tests queued for MainProxy")
				continue
			}
			req.reply <- decision
		case res := <-testDoneCh:
			testInFlight = false
			started = res.started
			roundAccepted = res.roundAccepted
			if w.refreshMaintenanceHeld() {
				continue
			}
			minimumSettle := sbclient.URLTestGroupWait(w.lastSnap.GetGroup(), res.testedTags)
			settleDuration := w.cfg.TestSettle
			if settleDuration < minimumSettle {
				settleDuration = minimumSettle
			}
			settle = time.NewTimer(settleDuration)
			settleCh = settle.C
		case <-probeTimer.C:
			if latest, err := cfgCache.load(w.cfgPath, w.loadConfigFn); err == nil {
				if experimentEnabled(latest) && autoCancel == nil {
					startAuto()
				}
				if !experimentEnabled(latest) && autoCancel != nil {
					autoCancel()
					autoCancel = nil
					connectionCh = nil
					connectionErrors = nil
					logCh = nil
					logErrors = nil
				}
				if latest.Experiment.Threshold != w.cfg.Experiment.Threshold {
					tracker = experiment.NewTracker(latest.Experiment.Threshold)
				}
				if latest.CheckInterval != w.cfg.CheckInterval || latest.FallbackEnabled != w.cfg.FallbackEnabled {
					schedule.reset()
				}
				w.cfg = latest
			}
			resetProbeTimer(schedule.nextDelay(w.cfg.CheckInterval, w.experimentEnabled()))
			if settleCh != nil || testInFlight || w.lastSnap == nil || w.learningBusy.Load() {
				continue
			}
			if clashMode != "rule" || !w.hasEligibleFallbackSelector(w.lastSnap) {
				continue
			}
			startTests()
		case <-settleCh:
			settleCh = nil
			if roundAccepted {
				steadyPrimaryHealthy := w.evaluate(ctx, c, started)
				schedule.record(steadyPrimaryHealthy)
			} else {
				schedule.reset()
				clear(w.healthy)
				w.emit("error", "URL test round was not fully accepted; retaining current selection")
			}
			resetProbeTimer(schedule.nextDelay(w.cfg.CheckInterval, w.experimentEnabled()))
		}
	}
}

func (w *Watcher) fallbackSelectionChanged(prev, next *daemon.Groups) bool {
	if prev == nil || next == nil {
		return false
	}
	for selTag := range w.cfg.Fallbacks {
		a, b := findGroup(prev, selTag), findGroup(next, selTag)
		if a != nil && b != nil && a.Selected != b.Selected {
			return true
		}
	}
	return false
}

func (w *Watcher) hasEligibleFallbackSelector(snap *daemon.Groups) bool {
	if !w.cfg.FallbackEnabled || len(w.cfg.Fallbacks) == 0 || snap == nil {
		return false
	}
	for selTag, chain := range w.cfg.Fallbacks {
		if sel := findGroup(snap, selTag); sel != nil && indexOf(chain, sel.Selected) >= 0 {
			return true
		}
	}
	return false
}

// evaluate uses fresh group snapshots rather than stale cached delays.
// It returns true only when every monitored automatic selector is resting on
// its preferred primary chain head (index 0) and tested freshly healthy.
func (w *Watcher) evaluate(ctx context.Context, c *sbclient.Client, started int64) bool {
	if w.refreshMaintenanceHeld() {
		return false
	}
	snap := w.lastSnap
	if snap == nil {
		return false
	}
	monitored := 0
	allPrimaryHealthy := true
	for selTag, chain := range w.cfg.Fallbacks {
		sel := findGroup(snap, selTag)
		if sel == nil {
			continue
		}
		cur := sel.Selected
		curIdx := indexOf(chain, cur)
		if curIdx < 0 {
			continue // Respect a manual selection outside the fallback chain.
		}
		monitored++
		// Only current-round tests may prevent failover.
		desired, desiredIdx := pickFallback(snap, chain, started)
		if desired == "" {
			allPrimaryHealthy = false
			w.emit("error", "%s: no healthy group in fallback chain", selTag)
			continue
		}
		if desired == cur {
			if curIdx != 0 {
				allPrimaryHealthy = false
			}
			for k := range w.healthy {
				w.healthy[k] = 0
			}
			continue
		}
		allPrimaryHealthy = false
		// Rate-limit selects on the same selector: without a minimum interval,
		// one bad URL-test round can flap the group every check cycle and
		// keep sing-box recomputing state at high CPU cost.
		if cooldown := w.cfg.SwitchMinInterval; cooldown > 0 {
			if last, ok := w.lastSwitch[selTag]; ok && time.Since(last) < cooldown {
				w.emit("info", "%s: %s -> %s suppressed (cooldown %s)", selTag, cur, desired, cooldown-time.Since(last))
				continue
			}
		}
		if desiredIdx > curIdx {
			// Fail over immediately when the current choice is unhealthy.
			w.emit("switch", "%s: %s unhealthy; switching to %s", selTag, cur, desired)
			if err := c.SelectOutbound(ctx, selTag, desired); err != nil {
				w.emit("error", "%s: switch failed: %v", selTag, err)
			} else {
				w.lastSwitch[selTag] = time.Now()
			}
		} else {
			// Count consecutive healthy checks before restoring a preferred group.
			w.healthy[desired]++
			if w.healthy[desired] >= w.cfg.RecoverAfter {
				w.emit("switch", "%s: %s recovered after %d healthy checks; switching back", selTag, desired, w.healthy[desired])
				if err := c.SelectOutbound(ctx, selTag, desired); err != nil {
					w.emit("error", "%s: switch-back failed: %v", selTag, err)
				} else {
					w.lastSwitch[selTag] = time.Now()
				}
				w.healthy[desired] = 0
			} else {
				w.emit("info", "%s: %s recovering (%d/%d)", selTag, desired, w.healthy[desired], w.cfg.RecoverAfter)
			}
		}
	}
	return monitored > 0 && allPrimaryHealthy
}

func (w *Watcher) refreshMaintenanceHeld() bool {
	fn := w.heldFn
	if fn == nil {
		fn = recovery.Held
	}
	held := fn(filepath.Dir(w.cfgPath))
	w.maintenanceHeld.Store(held)
	return held
}

// proxyHealthy requires a recent successful URL test of the selected exit
// group; during a general outage a direct timeout must not poison routing.
func (w *Watcher) experimentEnabled() bool {
	return !w.maintenanceHeld.Load() && experimentEnabled(w.cfg)
}

func experimentEnabled(cfg *config.Config) bool {
	return cfg.Experiment.Mode == "auto" || cfg.Experiment.CFRegionBlock
}

func (w *Watcher) proxyHealthy() bool {
	if w.lastSnap == nil {
		return false
	}
	main := findGroup(w.lastSnap, "MainProxy")
	if main == nil || main.Selected == "" {
		return false
	}
	return aliveFresh(w.lastSnap, main.Selected, time.Now().Add(-2*time.Minute).Unix())
}

func pickFallback(snap *daemon.Groups, chain []string, started int64) (string, int) {
	for i, tag := range chain {
		if aliveFresh(snap, tag, started) {
			return tag, i
		}
	}
	return "", -1
}

// aliveFresh accepts a fresh successful member test, not a group's stale delay.
func aliveFresh(snap *daemon.Groups, tag string, started int64) bool {
	if g := findGroup(snap, tag); g != nil {
		for _, it := range g.Items {
			if it.UrlTestDelay > 0 && it.UrlTestTime >= started {
				return true
			}
		}
		return false
	}
	for _, g := range snap.Group {
		for _, it := range g.Items {
			if it.Tag == tag && it.UrlTestDelay > 0 && it.UrlTestTime >= started {
				return true
			}
		}
	}
	return false
}

func findGroup(snap *daemon.Groups, tag string) *daemon.Group {
	for _, g := range snap.Group {
		if g.Tag == tag {
			return g
		}
	}
	return nil
}

func indexOf(s []string, v string) int {
	for i, x := range s {
		if x == v {
			return i
		}
	}
	return -1
}
