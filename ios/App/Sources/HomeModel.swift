import Foundation
import Combine
import Libbox
import SakamotoKit

// Home model: owns the two control planes (NE transport + Libbox command
// channel) and folds the phase through the Go bridge (Mobilecore), exactly
// like the macOS TUI's Home screen semantics (docs/tui.md):
//
//   - Connect/Disconnect are requested-but-unconfirmed until the provider
//     confirms (Starting/Stopping);
//   - TUN running is not network reachable — the probe decides;
//   - one failed probe stays Unverified (retry state, never a verdict);
//   - selected ≠ reachable (the dot is intent, latency is measurement);
//   - mode changes are the Rule -> Global -> Direct cycle via the bridge.
//
// Command-channel lifecycle: the channel (Libbox CommandClient) follows the
// tunnel — observeTunnel() starts it when the provider reports Running and
// stops it otherwise, including the first launch (no tunnel yet: the model
// boots with the channel down and the UI says so) and app relaunches with a
// tunnel that was already up.

import NetworkExtension
import WidgetKit

/// Display carrier for one probe round. The classification itself runs in
/// Go (MobilecoreClassifyProbe); this struct only carries the rendered
/// strings to the view (gomobile does not export Go structs).
struct ProbeDisplay: Equatable {
    var state: String
    var path: String
    var error: String
}

@MainActor
final class HomeModel: ObservableObject {
    @Published private(set) var phase: SessionPhase = .disconnected
    @Published private(set) var serviceState: ServiceState = .stopped
    @Published private(set) var probe = ProbeDisplay(state: ProbeState.idle.rawValue, path: "", error: "")
    @Published private(set) var routingMode: RoutingMode?
    @Published private(set) var groups: [GroupSnapshot] = []
    @Published private(set) var notice: Notice?
    @Published private(set) var testingAll = false
    @Published private(set) var busy = false
    @Published private(set) var hasLoadedStatus = false
    /// Live fact from the command channel; false before the first tunnel
    /// start and while it is down. Drives honest "unavailable" states.
    @Published private(set) var commandChannelActive = false
    @Published private(set) var repairResult: CoreRepairResult?
    @Published private(set) var repairing = false
    @Published private(set) var repairIdentity: String?
    private var controlGeneration: UInt64 = 0

    let tunnel: TunnelControlling
    let commanding: CoreCommanding?
    let store: ConfigStore

    private var probeTask: Task<Void, Never>?
    private var channelTask: Task<Void, Never>?
    private var groupsTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var observationStarted = false
    private var stateReadID: UInt64 = 0
    private var lastSurface: SystemSurfaceSnapshot?
    private var lastWidgetReloadAt = Date.distantPast
    private var trailingWidgetReloadTask: Task<Void, Never>?
    private var measuredNode = ""
    private var measuredLatency: Int32?
    private var measuredAt: Date?
    private var verifiedAt: Date?
    private var verificationPhase: SessionPhase?
    private var storeUpdates: AnyCancellable?
    private var requestedConfig: String?
    private var requestedProfileID: String?
    private var requestedExperiment: String?
    private var statusReadNotice: Notice?

    init(
        tunnel: TunnelControlling,
        commanding: CoreCommanding?,
        store: ConfigStore
    ) {
        self.tunnel = tunnel
        self.commanding = commanding
        self.store = store
        storeUpdates = HomeStoreObservation.changes(
            profiles: store.$profiles,
            selectedProfileID: store.$selectedProfileID,
            applying: store.$applying,
            generating: store.$generating,
            content: store.$content,
            configState: store.$configState,
            profileError: store.$profileError
        )
        .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// One-time activation from the view: provider snapshot, tunnel
    /// observations and command-channel availability. Idempotent.
    func activate() async {
        await refreshProviderState()
        startObservingTunnel()
        startObservingCommandChannel()
        // A tunnel that was already running (app relaunch) needs its
        // command channel started here; the observation stream yields the
        // current state first, so this also covers it.
        syncCommandChannel()
        // Refresh the cached core fact when returning to Home, without
        // installing another availability/group subscription.
        if let commanding, commanding.isAvailable {
            routingMode = commanding.currentClashMode()
            publishSurface()
        }
    }

    // MARK: Connect / Disconnect

    func connect() async {
        guard !busy else { return }
        guard store.canConnect else {
            notice = Notice(kind: .warning, text: "Select a complete, current configuration in Config before connecting.")
            return
        }
        busy = true
        controlGeneration &+= 1
        let request = controlGeneration
        notice = nil
        defer { if request == controlGeneration { busy = false } }
        // Requested-but-unconfirmed: Starting until the provider confirms.
        serviceState = .starting
        refoldPhase()
        do {
            let options = try store.systemConnectionOptions()
            requestedConfig = options.configContent
            requestedProfileID = options.profileID
            requestedExperiment = options.experimentJSON
            try await tunnel.connect(options: options)
            guard request == controlGeneration else { return }
            notice = Notice(kind: .progress, text: "Starting")
            await refreshProviderState()
            syncCommandChannel()
        } catch {
            guard request == controlGeneration else { return }
            requestedConfig = nil
            serviceState = .stopped
            notice = Notice(kind: .error, text: "connect: \(error.localizedDescription)")
            refoldPhase()
        }
    }

    func disconnect() async {
        // Stop supersedes pending connect/repair, even if native startup hangs.
        controlGeneration &+= 1
        let request = controlGeneration
        repairing = false
        repairResult = nil
        busy = true
        defer { if request == controlGeneration { busy = false } }
        // The tunnel is treated as up until the stop is confirmed.
        serviceState = .stopping
        refoldPhase()
        do {
            try await tunnel.disconnect()
        } catch {
            notice = Notice(kind: .error, text: "disconnect: \(error.localizedDescription)")
        }
        // The provider stops asynchronously; poll the snapshot once after a
        // beat instead of claiming success immediately.
        try? await Task.sleep(nanoseconds: 600 * NSEC_PER_MSEC)
        guard request == controlGeneration else { return }
        await refreshProviderState()
        syncCommandChannel()
        if !serviceState.running {
            phase = .disconnected
        }
    }

    /// Go owns repair decisions; this layer controls NetworkExtension and
    /// confirms a fresh provider/native instance before reporting completion.
    func repair(checkOnly: Bool = false, restart: Bool = false) async {
        guard !repairing, !busy else { return }
        controlGeneration &+= 1
        let request = controlGeneration
        repairing = true; busy = true; repairIdentity = nil
        let profile = store.selectedProfile
        func checkProfile() throws {
            try Task.checkCancellation()
            guard store.selectedProfile == profile else { throw TunnelProfile.InvalidProfile("Configuration changed. Reconnect the selected configuration.") }
        }
        repairResult = CoreRepairResult(state: "starting", detail: "Checking the VPN and core…")
        defer { if request == controlGeneration { repairing = false; busy = false } }
        do {
            let observed = try await tunnel.status()
            var native: TunnelStateSnapshot?
            if observed == .running { native = try? await tunnel.ping() }
            guard request == controlGeneration else { return }
            let alive = native?.serviceState == .running && (native?.nativeInstanceID ?? 0) > 0
            if let native, let version = native.nativeVersion, let instance = native.nativeInstanceID {
                repairIdentity = "Core \(version) · instance \(instance) · recovery \(native.recoveryProtocol ?? 0)"
            }
            try checkProfile()
            let options: TunnelStartOptions? = (checkOnly || (alive && !restart)) ? nil : (try? store.systemConnectionOptions())
            let decision = try JSONDecoder().decode(CoreRepairResult.self, from: Data(MobilecoreRepairRuntimeJSON(try AppPaths.sharedDirectory().path, observed.rawValue, alive, checkOnly, restart, options != nil).utf8))
            repairResult = decision
            guard decision.action == "start" || decision.action == "restart", let options else { return }
            if decision.action == "restart" {
                try await tunnel.disconnect()
                let deadline = ProcessInfo.processInfo.systemUptime + 10
                while true {
                    guard request == controlGeneration else { return }
                    let state = try await tunnel.status()
                    if state == .stopped || state == .unavailable { break }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw TunnelProfile.InvalidProfile("VPN teardown was not confirmed. Disconnect in Settings > VPN before trying again.") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            guard request == controlGeneration else { return }
            try checkProfile()
            serviceState = .starting; refoldPhase()
            try await tunnel.connect(options: options)
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard request == controlGeneration else { return }
                if let snapshot = try? await tunnel.ping(), snapshot.serviceState == .running,
                   let instance = snapshot.nativeInstanceID, instance > 0 {
                    guard request == controlGeneration else { return }
                    try checkProfile()
                    repairResult = CoreRepairResult(state: "repaired", action: decision.action == "restart" ? "restarted" : "started", verified: true, detail: snapshot.detail ?? "Core verified. Use Check connection to test DNS and HTTPS.")
                    await refreshProviderState(); syncCommandChannel(); return
                }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            repairResult = CoreRepairResult(state: "degraded", action: decision.action, detail: "VPN startup is unconfirmed. Disconnect to cancel, or check Settings > VPN.")
        } catch {
            guard request == controlGeneration else { return }
            let detail = TunnelDiagnostics.sanitized(error.localizedDescription)
            let context = checkOnly ? "Core check unavailable." : "Repair incomplete."
            repairResult = CoreRepairResult(state: "failed", detail: "\(context) \(detail). Review VPN access in Settings, then retry.")
        }
    }

    func refreshProviderState() async {
        stateReadID &+= 1
        let readID = stateReadID
        do {
            let observed = try await tunnel.status()
            let stopped = observed == .stopped || observed == .unavailable
            let snapshot = stopped ? try await tunnel.ping() : TunnelStateSnapshot(serviceState: observed)
            let state = snapshot.serviceState
            guard readID == stateReadID else { return }
            clearStatusReadNotice()
            serviceState = state
            if let detail = snapshot.detail, !detail.isEmpty { notice = Notice(kind: .warning, text: detail) }
            confirmRequestedConfiguration()
            store.reconcileAppliedConnection(service: state)
            if notice?.kind == .progress && state != .starting && state != .stopping { notice = nil }
        } catch {
            guard readID == stateReadID else { return }
            // A read failure is not evidence that a previously observed VPN
            // stopped. Status notifications remain the authoritative updates.
            if !hasLoadedStatus { serviceState = .unavailable }
            let warning = Notice(kind: .warning, text: "Could not refresh VPN status: \(error.localizedDescription)")
            statusReadNotice = warning
            notice = warning
        }
        hasLoadedStatus = true
        refoldPhase()
    }

    private func clearStatusReadNotice() {
        if let statusReadNotice, notice == statusReadNotice { notice = nil }
        statusReadNotice = nil
    }

    // MARK: Command-channel lifecycle (tunnel-following)

    private func startObservingTunnel() {
        guard !observationStarted else { return }
        observationStarted = true
        lifecycleTask = Task { [weak self] in
            let observations = self?.tunnel.observations()
            for await observation in observations ?? AsyncStream { $0.finish() } {
                guard let self else { return }
                self.stateReadID &+= 1
                self.hasLoadedStatus = true
                self.serviceState = observation.serviceState
                self.clearStatusReadNotice()
                self.confirmRequestedConfiguration()
                self.store.reconcileAppliedConnection(service: observation.serviceState)
                if let detail = observation.detail, !detail.isEmpty {
                    self.notice = Notice(kind: .warning, text: detail)
                } else if self.notice?.kind == .progress && self.serviceState != .starting && self.serviceState != .stopping {
                    self.notice = nil
                }
                self.syncCommandChannel()
                self.refoldPhase(conflict: observation.conflict)
            }
        }
    }

    private func startObservingCommandChannel() {
        guard channelTask == nil, let commanding else { return }
        channelTask = Task { [weak self] in
            let availability = commanding.availability()
            for await active in availability {
                guard let self else { return }
                self.commandChannelActive = active
                if active {
                    // The stream re-reports the core's mode on (re)connect;
                    // pick it up so the Mode row is a fact, not a memory.
                    self.routingMode = commanding.currentClashMode()
                    self.startConsumingGroups()
                } else {
                    self.groups = []
                }
            }
        }
    }

    private func confirmRequestedConfiguration() {
        if serviceState.running, let config = requestedConfig {
            if store.selectedProfileID == requestedProfileID,
               let options = try? store.connectionOptions(), options.experimentJSON == requestedExperiment,
               TunnelConfigurationReceiptStore.read()?.matches(options) == true {
                store.connectionConfirmed(content: config)
            }
            requestedConfig = nil; requestedProfileID = nil; requestedExperiment = nil
        }
    }

    private func syncCommandChannel() {
        guard let commanding else { return }
        switch serviceState {
        case .running: commanding.start()
        case .stopped, .stopping, .unavailable: commanding.stop()
        case .starting:
            // NE reasserting maps to Starting. Preserve an existing command
            // channel during this transition; it handles its own reconnects.
            break
        }
    }

    private func startConsumingGroups() {
        guard let commanding else { return }
        groupsTask?.cancel()
        let stream = commanding.groups()
        groupsTask = Task { [weak self] in
            for await snapshots in stream {
                self?.groups = snapshots
                self?.publishSurface()
            }
        }
    }

    // MARK: Mode cycle ([ Mode ] button / `m` equivalent)

    func setRoutingMode(_ mode: RoutingMode) async {
        guard let commanding, commandChannelActive else {
            notice = Notice(kind: .warning, text: "mode: command channel unavailable — connect the tunnel first")
            return
        }
        do {
            try await commanding.setClashMode(mode)
            routingMode = mode
            publishSurface()
            notice = Notice(kind: .info, text: "Mode: \(mode.rawValue)")
        } catch {
            notice = Notice(kind: .error, text: "mode \(mode.rawValue) unavailable — regenerate the config and reconnect")
        }
    }

    func cycleRoutingMode() async {
        guard let commanding else {
            notice = Notice(kind: .warning, text: "mode: command channel unavailable")
            return
        }
        guard commandChannelActive else {
            notice = Notice(kind: .warning, text: "mode: command channel unavailable — connect the tunnel first")
            return
        }
        let next = MobilecoreNextRoutingMode(routingMode?.rawValue ?? commanding.currentClashMode()?.rawValue ?? "")
        guard let nextMode = RoutingMode(rawValue: next) else { return }
        do {
            // The core validates against available modes; an unavailable
            // mode must surface loudly, never a silent no-op.
            try await commanding.setClashMode(nextMode)
            routingMode = nextMode
            publishSurface()
            notice = Notice(kind: .info, text: "Mode: \(nextMode.rawValue)")
        } catch {
            notice = Notice(
                kind: .error,
                text: "mode \(nextMode.rawValue) unavailable — regenerate the config and reconnect"
            )
        }
    }

    func selectNode(groupTag: String, node: NodeSnapshot) async {
        guard let commanding, commandChannelActive else {
            notice = Notice(kind: .warning, text: "selection: command channel unavailable")
            return
        }
        do {
            try await commanding.selectOutbound(groupTag: groupTag, outboundTag: node.tag)
            notice = Notice(kind: .info, text: "selected \(node.tag) — selected is not reachable; run a test")
        } catch {
            notice = Notice(kind: .error, text: "select: \(error.localizedDescription)")
        }
    }

    func testAllNodes() async {
        guard !testingAll, let commanding, commandChannelActive else { return }
        let targets = NodeTestBatcher.targets(groups)
        guard !targets.isEmpty else { notice = Notice(kind: .info, text: "No proxy nodes available to test."); return }
        testingAll = true
        defer { testingAll = false }
        let report = await NodeTestBatcher.run(targets) { tag in
            try await commanding.urlTest(outboundTag: tag)
        }
        notice = Notice(kind: report.failed == 0 ? .info : .warning,
                        text: "Tested \(report.requested) nodes\(report.failed == 0 ? "" : "; \(report.failed) had no fresh result or could not be tested").")
    }

    func testNode(_ node: NodeSnapshot) async {
        guard let commanding, commandChannelActive else {
            notice = Notice(kind: .warning, text: "test: command channel unavailable")
            return
        }
        do {
            try await commanding.urlTest(outboundTag: node.tag)
        } catch {
            notice = Notice(kind: .error, text: "test: \(error.localizedDescription)")
        }
    }

    // MARK: Probe (single path on iOS: system routing through the TUN)

    func runProbe() async {
        probe = ProbeDisplay(state: ProbeState.checking.rawValue, path: "", error: "")
        refoldPhase()
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            guard let self else { return }
            var request = URLRequest(url: URL(string: "https://www.gstatic.com/generate_204")!)
            request.timeoutInterval = 8
            let routePassed: Bool
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                routePassed = (response as? HTTPURLResponse)?.statusCode == 204
            } catch {
                routePassed = false
            }
            // No separate browser-proxy path on iOS yet: proxyEnabled=false.
            // Classification runs in Go through the bindable flattenings.
            self.probe = ProbeDisplay(
                state: MobilecoreProbeStateOf(routePassed, false, false),
                path: MobilecoreProbePathOf(routePassed, false, false),
                error: MobilecoreProbeErrorOf(routePassed, false, false)
            )
            self.verifiedAt = Date()
            self.refoldPhase()
        }
    }

    // MARK: Phase folding (Go bridge, never re-derived in Swift)

    private func refoldPhase(conflict: Bool = false) {
        phase = SessionPhase(
            raw: MobilecoreSessionPhase(serviceState.rawValue, probe.state, conflict)
        ) ?? (serviceState.running ? .tunRunning : .disconnected)
        publishSurface()
    }

    private func publishSurface() {
        let selection = groups.lazy.compactMap { group -> NodeSnapshot? in
            guard let tag = group.selectedTag else { return nil }
            return group.items.first { $0.tag == tag }
        }.first
        let node = selection?.tag ?? ""
        let latency = selection?.status == .reachable ? selection?.latencyMS : nil
        if node != measuredNode || latency != measuredLatency {
            measuredNode = node; measuredLatency = latency
            measuredAt = latency == nil ? nil : Date()
        }
        // A mode/group repaint must not renew the age of a network probe.
        if verificationPhase != phase || verifiedAt == nil {
            verificationPhase = phase
            verifiedAt = Date()
        }
        let snapshot = SystemSurfaceSnapshot(serviceState: serviceState, phase: phase,
            selectedNode: node, routingMode: routingMode?.rawValue ?? "", latencyMS: latency,
            measuredAt: measuredAt, updatedAt: verifiedAt ?? Date())
        let previous = lastSurface
        if let previous,
           previous.serviceState == snapshot.serviceState && previous.phase == snapshot.phase &&
           previous.selectedNode == snapshot.selectedNode && previous.routingMode == snapshot.routingMode &&
           previous.latencyMS == snapshot.latencyMS && previous.measuredAt == snapshot.measuredAt &&
           previous.updatedAt == snapshot.updatedAt { return }
        let semanticChanged = previous == nil ||
            previous?.serviceState != snapshot.serviceState ||
            previous?.phase != snapshot.phase ||
            previous?.selectedNode != snapshot.selectedNode ||
            previous?.routingMode != snapshot.routingMode
        lastSurface = snapshot
        SystemSurfaceStore.write(snapshot)
        let now = Date()
        let elapsed = now.timeIntervalSince(lastWidgetReloadAt)
        if semanticChanged || elapsed >= 5 {
            trailingWidgetReloadTask?.cancel()
            trailingWidgetReloadTask = nil
            lastWidgetReloadAt = now
            SystemSurfaceReload.reload()
        } else if trailingWidgetReloadTask == nil {
            let remaining = max(0.1, 5.0 - elapsed)
            trailingWidgetReloadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.trailingWidgetReloadTask = nil
                self.lastWidgetReloadAt = Date()
                SystemSurfaceReload.reload()
            }
        }
    }

    deinit {
        trailingWidgetReloadTask?.cancel()
        probeTask?.cancel()
        channelTask?.cancel()
        groupsTask?.cancel()
        lifecycleTask?.cancel()
    }
}
