import Foundation
import Libbox
import SakamotoKit

/// Runs in the NetworkExtension, not the UI process. One main-actor owner
/// serializes observed evidence, learned-rule transactions and recovery.
@MainActor
final class ProviderExperimentRunner {
    private let root: URL
    let profileID: String
    let settings: ExperimentSettings
    private let apply: (String) async throws -> Void
    private let prober: MobileexperimentLearningProberProtocol?
    private let proxyTag: String
    private var activeCheck: MobileexperimentLearningCheck?
    private var generation: UInt64 = 0
    private var learningCooldown: [String: Date] = [:]
    private var lastVerificationAt = Date.distantPast
    private var client: LibboxCommandClient?
    private var handler: ExperimentCommandHandler?
    /// Fences callbacks: only the newest command-client attachment is heard.
    private var attachment: UInt64 = 0 { didSet { syncConnectionGate() } }
    private var attachmentObservesEvidence = false
    /// OS memory pressure pauses Connections/Log evidence, not fallback.
    private var memoryPressure: Bool { didSet { syncConnectionGate() } }
    /// True while a connected attachment carries Connections/Log evidence.
    private(set) var evidenceAttached = false
    private var monitor: Task<Void, Never>?
    private var monitorSignal: AsyncStream<Void>.Continuation?
    private var probeWake: Task<Void, Never>?
    private var schedule = ExperimentProbeSchedule()
    private var healthSince: Int64 = 0
    private var recovering = false
    private var operation: Task<Void, Never>?
    private var removal: Task<Void, Error>?
    private var tracker: MobileexperimentExperimentTracker?
    private(set) var groups: [ExperimentGroup] = []
    private var mode = ""
    private(set) var connected = false { didSet { syncConnectionGate() } }
    private var stopped = false { didSet { syncConnectionGate() } }
    private var busy = false { didSet { syncConnectionGate() } }
    private(set) var isSleeping = false { didSet { syncConnectionGate() } }
    private var nextWakeDeadline: Date?
    nonisolated let connectionGate: ExperimentConnectionGate
    private var firstLogs = true
    private var roundAt = Date.distantPast
    private var recovery = ExperimentRecovery()
    private let groupDefaults = UserDefaults(suiteName: SystemSurfaceStore.groupIdentifier)
    private func editsPending() -> Bool {
        groupDefaults?.bool(forKey: "sakamoto.experiment.pause." + profileID) == true
    }
    private var state: ExperimentRuntimeState
    struct RecoveryCommands {
        var test: (String) async throws -> Void
        var select: (String, String) async throws -> Void
        var settle: () async throws -> Void
        var settleFor: ((Int) async throws -> Void)? = nil
        var advanceClock: () async throws -> Void = { try await Task.sleep(nanoseconds: 1_000_000_000) }
    }
    private var recoveryCommands: RecoveryCommands?

    init(profileID: String, settings: ExperimentSettings, content: String, root: URL, recoveryCommands: RecoveryCommands? = nil, prober: MobileexperimentLearningProberProtocol? = nil, memoryPressure: Bool = false, apply: @escaping (String) async throws -> Void) throws {
        try settings.validate()
        _ = try ExperimentFiles.directory(profileID: profileID, root: root)
        self.profileID = profileID; self.settings = settings; self.memoryPressure = memoryPressure
        self.root = root; self.apply = apply; self.recoveryCommands = recoveryCommands; self.prober = prober
        self.connectionGate = ExperimentConnectionGate(learningEnabled: settings.learningEnabled, profileID: profileID)
        var proxyError: NSError?
        proxyTag = settings.learningEnabled ? MobileexperimentProxyOutbound(content, &proxyError) : ""
        if let proxyError { throw proxyError }
        state = try ExperimentFiles.read(profileID: profileID, root: root)
        if settings.learningEnabled {
            var error: NSError?
            tracker = MobileexperimentNewExperimentTracker(Int32(settings.threshold), &error)
            if let error { throw error }
        }
        syncConnectionGate()
    }

    static func prepared(_ options: TunnelStartOptions, root: URL) throws -> (String, ExperimentSettings?) {
        var preparationError: NSError?
        let connected = MobilecorePrepareTailscaleConnectivityJSON(options.configContent, &preparationError)
        if let preparationError { throw preparationError }
        guard let id = options.profileID, let raw = options.experimentJSON else { return (connected, nil) }
        let settings = try JSONDecoder().decode(ExperimentSettings.self, from: Data(raw.utf8))
        try settings.validate()
        let state = try ExperimentFiles.read(profileID: id, root: root)
        // Reserve one live slot even when the committed list is empty.
        // Later learning changes matching for new flows without restarting
        // Tailscale or discarding an existing SSH/PTY session.
        var content = connected
        if settings.mode == .auto || settings.cfRegionBlock {
            var error: NSError?
            content = MobileexperimentPrepareLiveRulesJSON(content, "[]", json(state.learned), &error)
            if let error { throw error }
        }
        return (content, settings)
    }
    private static func json(_ values: [String]) -> String { String(decoding: (try? JSONEncoder().encode(values)) ?? Data("[]".utf8), as: UTF8.self) }

    func start() {
        guard monitor == nil, !stopped else { return }
        guard settings.requiresMonitoring else { status("Monitoring disabled"); return }
        healthSince = Int64(Date().timeIntervalSince1970)
        attachClient()
        status(observationStatus)
        let signals = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitorSignal = continuation
            continuation.yield(())
        }
        monitor = Task { [weak self] in
            for await _ in signals {
                guard let self, !Task.isCancelled, !self.stopped else { return }
                guard !self.isSleeping else { continue }
                let fallbackEligible = self.settings.fallbacks.contains { selector, chain in self.groups.first(where: { $0.tag == selector }).map { chain.contains($0.selected) } ?? false }
                if !self.connected, let client = self.client {
                    _ = try? await Task.detached { try client.connect() }.value
                    // A pressure change may replace the attachment while
                    // connect is in flight; never leave the old one open.
                    if client !== self.client { Task.detached { try? client.disconnect() } }
                } else if self.settings.fallbackEnabled && fallbackEligible && !self.busy {
                    try? self.beginRecovery(manual: false)
                } else if !self.busy, !self.editsPending(), self.mode == "rule",
                          self.settings.learningEnabled,
                          let selected = self.groups.first(where: { $0.tag == "MainProxy" })?.selected,
                          let client = self.client {
                    let wait = max(0, Double(self.healthSince) + 0.05 - Date().timeIntervalSince1970)
                    if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    guard !Task.isCancelled, !self.stopped else { return }
                    _ = try? await Task.detached { try client.urlTest(selected) }.value
                }
                guard !Task.isCancelled, !self.stopped else { return }
                self.scheduleWake()
            }
        }
    }

    private var observesEvidence: Bool { settings.learningEnabled && !memoryPressure && !isSleeping }
    private var observationStatus: String {
        settings.learningEnabled && memoryPressure ? "Learning paused under memory pressure; fallback monitoring continues" : "Monitoring while VPN runs"
    }

    func pauseForSleep() {
        guard !isSleeping else { return }
        isSleeping = true
        probeWake?.cancel()
        probeWake = nil
        guard !stopped, monitor != nil, attachmentObservesEvidence, let old = client else { return }
        availability(false)
        attachClient()
        Task.detached { try? old.disconnect() }
    }

    func resumeFromWake() {
        guard isSleeping else { return }
        isSleeping = false
        guard !stopped, monitor != nil else { return }
        if observesEvidence != attachmentObservesEvidence, let old = client {
            availability(false)
            attachClient()
            Task.detached { try? old.disconnect() }
            wakeMonitor()
            return
        }
        guard connected else { wakeMonitor(); return }
        if let deadline = nextWakeDeadline {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0.25 {
                scheduleWake(afterSeconds: remaining)
                return
            }
        }
        wakeMonitor()
    }

    private func attachClient() {
        let options = LibboxCommandClientOptions()
        let evidence = observesEvidence
        if evidence {
            options.addCommand(LibboxCommandConnections); options.addCommand(LibboxCommandLog)
        }
        options.addCommand(LibboxCommandGroup); options.addCommand(LibboxCommandClashMode)
        options.statusInterval = 5_000_000_000
        attachment &+= 1
        attachmentObservesEvidence = evidence
        let handler = ExperimentCommandHandler(owner: self, gate: connectionGate, attachment: attachment)
        self.handler = handler
        client = LibboxNewCommandClient(handler, options)
        if let client {
            recoveryCommands = RecoveryCommands(
                test: { tag in try await Task.detached { try client.urlTest(tag) }.value },
                select: { selector, tag in try await Task.detached { try client.selectOutbound(selector, outboundTag: tag) }.value },
                settle: {},
                settleFor: { seconds in try await Task.sleep(nanoseconds: UInt64(seconds) * NSEC_PER_SEC) }
            )
        }
    }

    private func syncConnectionGate() {
        connectionGate.update(
            attachment: attachment,
            connected: connected,
            busy: busy,
            memoryPressure: memoryPressure,
            stopped: stopped || isSleeping
        )
    }

    fileprivate func isCurrent(_ value: UInt64) -> Bool { value == attachment && !stopped }

    /// Pause or resume in-extension learning evidence. Fallback keeps its
    /// Group/ClashMode channel through a fresh attachment; the running core,
    /// its connections and learned rules are untouched.
    func setMemoryPressure(_ elevated: Bool) {
        guard memoryPressure != elevated else { return }
        memoryPressure = elevated
        guard !stopped, settings.learningEnabled, monitor != nil, let old = client else { return }
        if recovering { operation?.cancel() }
        availability(false)
        attachClient()
        Task.detached { try? old.disconnect() }
        status(observationStatus)
        wakeMonitor()
    }

    private func scheduleWake(afterSeconds overrideSeconds: TimeInterval? = nil) {
        probeWake?.cancel()
        probeWake = nil
        guard !isSleeping, !stopped, monitorSignal != nil else { return }
        if connected {
            guard mode == "rule" else { nextWakeDeadline = nil; return }
            let eligible = settings.fallbacks.contains { selector, chain in groups.first(where: { $0.tag == selector }).map { chain.contains($0.selected) } ?? false }
            guard settings.learningEnabled || (settings.fallbackEnabled && eligible) else { nextWakeDeadline = nil; return }
        }
        let seconds = max(0, overrideSeconds ?? TimeInterval(schedule.delaySeconds(learning: settings.learningEnabled)))
        nextWakeDeadline = Date().addingTimeInterval(seconds)
        let delay = UInt64(seconds * Double(NSEC_PER_SEC))
        probeWake = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !self.isSleeping, !self.stopped else { return }
            self.nextWakeDeadline = nil
            self.monitorSignal?.yield(())
        }
    }

    private func wakeMonitor() {
        probeWake?.cancel()
        probeWake = nil
        guard !isSleeping, !stopped else { return }
        nextWakeDeadline = nil
        monitorSignal?.yield(())
    }

    func networkChanged() {
        guard !stopped, settings.requiresMonitoring else { return }
        generation &+= 1; activeCheck?.cancel()
        healthSince = Int64(Date().timeIntervalSince1970) + 1
        schedule.reset(); recovery.reset(); nextWakeDeadline = nil
        if recovering {
            operation?.cancel()
            let pending = operation
            Task { [weak self] in
                await pending?.value
                guard let self, !self.stopped else { return }
                self.wakeMonitor()
            }
        } else { wakeMonitor() }
    }

    func quiesce() async {
        stopped = true; generation &+= 1; activeCheck?.cancel(); monitorSignal?.finish(); probeWake?.cancel(); monitor?.cancel(); operation?.cancel()
        removal?.cancel()
        await operation?.value
        _ = try? await removal?.value
        stop()
    }
    func stop() {
        stopped = true; generation &+= 1; activeCheck?.cancel(); monitorSignal?.finish(); probeWake?.cancel(); monitor?.cancel(); operation?.cancel(); removal?.cancel()
        let client = client; self.client = nil
        Task.detached { try? client?.disconnect() }
        connected = false; evidenceAttached = false; tracker = nil; groups = []; recovery.reset()
        status("Stopped")
    }
    func availability(_ value: Bool) {
        guard !stopped else { return }
        let changed = connected != value
        connected = value; firstLogs = true
        evidenceAttached = value && attachmentObservesEvidence
        if !value { generation &+= 1; activeCheck?.cancel(); groups = []; mode = ""; recovery.reset(); schedule.reset(); status("Waiting for the core command channel") }
        if changed { wakeMonitor() }
    }
    func clashMode(_ value: String?) {
        let next = value?.lowercased() ?? ""
        if mode != next { generation &+= 1; activeCheck?.cancel(); mode = next; wakeMonitor() }
    }
    func updateGroups(_ values: [ExperimentGroup]) {
        let previous = ExperimentGroup.selectedObservation(groups: groups)
        let current = ExperimentGroup.selectedObservation(groups: values)
        let selectors = Set(settings.fallbacks.keys).union(["MainProxy"])
        let selectionChanged = values.contains(where: { group in selectors.contains(group.tag) && (groups.first(where: { $0.tag == group.tag }).map { $0.selected != group.selected } ?? !group.selected.isEmpty) })
        if selectionChanged { generation &+= 1; activeCheck?.cancel(); recovery.reset() }
        groups = values
        if !busy && (selectionChanged || ((previous?.delay ?? 0) > 0 && (current?.delay ?? 0) <= 0)) {
            schedule.reset(); wakeMonitor()
        } else if !busy, !settings.fallbackEnabled, let current, current.testedAt > (previous?.testedAt ?? 0) {
            schedule.record(healthy: current.delay > 0 && current.testedAt >= healthSince && Int64(Date().timeIntervalSince1970) - current.testedAt <= 120)
        }
    }
    func observeConnection(id: String, domain: String, destination: String, network: String, outbound: String, rule: String, closed: Bool, downlink: Int64) {
        guard connected, !busy, !editsPending(), settings.mode == .auto || settings.cfRegionBlock else { return }
        let candidate = tracker?.observeConnectionJSON(id, domain: domain, destination: destination, network: network, outbound: outbound, rule: rule, closed: closed, downlink: downlink, nowMillis: Int64(Date().timeIntervalSince1970 * 1000)) ?? ""
        if settings.mode == .auto { consider(candidate) }
    }
    func observeLogs(_ lines: [String]) {
        // The first batch after subscription is historical, not evidence for
        // this session. Later errors still need a matching NEW connection.
        if firstLogs { firstLogs = false; return }
        guard connected, !busy, !stopped, !editsPending(), mode == "rule", settings.mode == .auto || settings.cfRegionBlock else { return }
        let now = Date()
        guard ExperimentGroup.selectedProxyHealthy(groups: groups, since: max(healthSince, Int64(now.timeIntervalSince1970) - 120)) else { return }
        for line in lines {
            let candidate = tracker?.observeFailureJSON(line, nowMillis: Int64(now.timeIntervalSince1970 * 1000), proxyHealthy: true, autoMode: settings.mode == .auto, cfRegion: settings.cfRegionBlock) ?? ""
            if consider(candidate) { return }
        }
    }
    @discardableResult private func consider(_ candidate: String) -> Bool {
        let now = Date()
        guard connected, !busy, !stopped, !editsPending(), mode == "rule", prober != nil,
              ExperimentGroup.selectedProxyHealthy(groups: groups, since: max(healthSince, Int64(now.timeIntervalSince1970) - 120)),
              let value = try? JSONSerialization.jsonObject(with: Data(candidate.utf8)) as? [String: Any],
              let domain = value["domain"] as? String, !state.learned.contains(domain), state.learned.count < 1000 else { return false }
        learningCooldown = learningCooldown.filter { $0.value > now }
        guard learningCooldown[domain] == nil, learningCooldown.count < 1024, now.timeIntervalSince(lastVerificationAt) >= 30 else { return false }
        lastVerificationAt = now
        learningCooldown[domain] = now.addingTimeInterval(300)
        busy = true
        let expected = generation
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            await self.learn(candidate, expectedGeneration: expected)
        }
        return true
    }
    private func learn(_ candidate: String, expectedGeneration: UInt64) async {
        var error: NSError?
        guard let check = MobileexperimentNewLearningCheck(candidate, &error), let prober else { return }
        let before = expectedGeneration
        var updateStarted = false
        activeCheck = check
        status("Checking direct and proxy origin")
        defer {
            activeCheck = nil; check.cancel()
            if let report = try? JSONDecoder().decode(ExperimentLearningResult.self, from: Data(check.reportJSON().utf8)) {
                state.history = Array((state.history + [report]).suffix(50))
                status(report.domain + ": " + report.detail, forceWrite: true)
            }
        }
        do {
            try Task.checkCancellation()
            guard generation == before, !stopped else { throw CancellationError() }
            let proxy = proxyTag
            await withTaskCancellationHandler(operation: {
                await Task.detached { check.compare(prober, proxyTag: proxy) }.value
            }, onCancel: { check.cancel() })
            try Task.checkCancellation()
            guard generation == before, !stopped, connected, mode == "rule", !editsPending() else { throw CancellationError() }
            guard check.ready() else { return }
            let value = try JSONSerialization.jsonObject(with: Data(candidate.utf8)) as? [String: Any]
            guard let domain = value?["domain"] as? String else { return }
            updateStarted = true
            try await replaceLearned((state.learned + [domain]).sorted(), validation: check)
        } catch {
            if state.status == "Learning rollback failed; disconnect and reconnect" {
                check.finish("failed", detail: state.status)
            } else {
                check.finish(updateStarted ? "rolled_back" : "skipped", detail: "Learning interrupted or target verification failed; previous rules retained")
            }
        }
    }
    func remove(_ domain: String) async throws {
        guard !busy, connected, !stopped, !editsPending() else { throw TunnelProfile.InvalidProfile("Experiment is busy or the VPN is disconnected") }
        guard state.learned.contains(domain) else { throw TunnelProfile.InvalidProfile("No such learned rule in this running profile") }
        busy = true; defer { busy = false; removal = nil }
        let next = state.learned.filter { $0 != domain }
        let task = Task { try await self.replaceLearned(next) }
        removal = task
        try await task.value
    }
    private func replaceLearned(_ next: [String], validation: MobileexperimentLearningCheck? = nil) async throws {
        let before = generation
        let previous = Self.json(state.learned)
        let candidate = Self.json(next)
        guard connected, !stopped, !editsPending(), mode == "rule" else { throw TunnelProfile.InvalidProfile("Automatic changes require Rule mode and a live tunnel") }
        status("Updating learned routes")
        do {
            try await apply(candidate)
            try Task.checkCancellation()
            guard !stopped, connected, mode == "rule", generation == before else { throw CancellationError() }
            if let validation, let prober {
                let verified = await withTaskCancellationHandler(operation: {
                    await Task.detached { validation.verify(prober) }.value
                }, onCancel: { validation.cancel() })
                guard verified else { throw TunnelProfile.InvalidProfile("Installed route failed target verification") }
            }
            try Task.checkCancellation()
            guard !stopped, connected, mode == "rule", generation == before else { throw CancellationError() }
            guard !editsPending() else { throw TunnelProfile.InvalidProfile("Profile edits arrived during learning; previous runtime restored") }
            var updated = state; updated.learned = next; updated.status = "Learned routes applied"; updated.updatedAt = Date()
            try ExperimentFiles.write(updated, profileID: profileID, root: root)
            state = updated
        } catch {
            // Roll back the actual service as well as its display state. If
            // rollback fails, keep a loud failure, not a false success.
            do { try await apply(previous) }
            catch { status("Learning rollback failed; disconnect and reconnect"); throw error }
            throw error
        }
    }
    func beginRecovery(manual: Bool) throws {
        guard settings.fallbackEnabled, !settings.fallbacks.isEmpty else { throw TunnelProfile.InvalidProfile("Configure fallback priorities and enable recovery first") }
        guard connected, mode == "rule", !busy, !stopped, !editsPending() else { throw TunnelProfile.InvalidProfile("Recovery requires an idle running tunnel in Rule mode") }
        if manual && Date().timeIntervalSince(roundAt) < 90 { throw TunnelProfile.InvalidProfile("Recovery cooldown: wait 90 seconds between manual rounds") }
        guard let commands = recoveryCommands else { throw TunnelProfile.InvalidProfile("Core command channel unavailable") }
        let eligible = settings.fallbacks.filter { selector, chain in groups.first(where: { $0.tag == selector }).map { chain.contains($0.selected) } ?? false }
        guard !eligible.isEmpty else { throw TunnelProfile.InvalidProfile("Manual selection preserved; no priority chain is selected") }
        let selectedBefore = Dictionary(uniqueKeysWithValues: groups.map { ($0.tag, $0.selected) })
        let started = Int64(Date().timeIntervalSince1970) + 1
        let targets = Set(eligible.values.flatMap { $0 })
        let waitSeconds = ExperimentGroup.resultWaitSeconds(tags: Array(targets), groups: groups)
        busy = true; recovering = true; roundAt = Date(); status("Recovery tests running")
        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                self.busy = false; self.recovering = false
                if !self.stopped { self.scheduleWake() }
            }
            do {
                // Libbox timestamps tests in whole seconds. Move into a new
                // second before testing so an earlier result cannot pass the
                // round's freshness boundary, even for very fast tests.
                try await commands.advanceClock()
                guard !self.stopped, self.connected, !self.editsPending() else { return }
                for tag in targets {
                    try Task.checkCancellation()
                    try await commands.test(tag)
                }
                if let settleFor = commands.settleFor { try await settleFor(waitSeconds) }
                else { try await commands.settle() }
                try Task.checkCancellation()
                guard !self.stopped, self.connected, self.mode == "rule", !self.editsPending() else { return }
                var healthyRound = true
                for (selector, chain) in eligible {
                    try Task.checkCancellation()
                    guard !self.stopped, self.connected, self.mode == "rule", !self.editsPending() else { throw CancellationError() }
                    guard let current = self.groups.first(where: { $0.tag == selector })?.selected,
                          current == selectedBefore[selector] else { self.recovery.reset(); healthyRound = false; continue }
                    let healthy = ExperimentGroup.candidate(selector: selector, chain: chain, groups: self.groups, since: started)
                    if healthy != current { healthyRound = false }
                    if let candidate = self.recovery.decision(selector: selector, chain: chain, selected: current, healthy: healthy, required: self.settings.recoverAfter) {
                        try await commands.select(selector, candidate)
                        TunnelRuntimeEvidence.record(stage: "Automatic fallback", message: "selector=\(selector); from=\(current); to=\(candidate); existing connections may restart")
                        self.status("Fallback selection requested")
                    }
                }
                self.schedule.record(healthy: healthyRound)
                self.status("Recovery round completed; fresh results only")
            } catch is CancellationError {
                self.schedule.reset()
                if !self.stopped { self.status("Recovery interrupted; remaining selections skipped") }
            } catch {
                self.schedule.reset()
                if !self.stopped { self.status("Recovery failed; review current selections") }
            }
        }
    }
    private func status(_ message: String, forceWrite: Bool = false) {
        guard forceWrite || state.status != message else { return }
        state.status = message; state.updatedAt = Date()
        do { try ExperimentFiles.write(state, profileID: profileID, root: root) }
        catch { TunnelDiagnostics.record(stage: "Experiment persistence", error: error) }
    }
}

private final class ExperimentCommandHandler: NSObject, LibboxCommandClientHandlerProtocol, @unchecked Sendable {
    private weak var owner: ProviderExperimentRunner?
    private let gate: ExperimentConnectionGate
    private let attachment: UInt64
    init(owner: ProviderExperimentRunner, gate: ExperimentConnectionGate, attachment: UInt64) {
        self.owner = owner
        self.gate = gate
        self.attachment = attachment
    }
    /// Deliver on the main actor only while this attachment is current.
    private func deliver(_ body: @escaping @MainActor (ProviderExperimentRunner) -> Void) {
        let attachment = attachment
        Task { @MainActor [weak self] in
            guard let owner = self?.owner, owner.isCurrent(attachment) else { return }
            body(owner)
        }
    }
    func connected() {
        gate.setConnected(true, forAttachment: attachment)
        deliver { $0.availability(true) }
    }
    func disconnected(_ message: String?) {
        gate.setConnected(false, forAttachment: attachment)
        deliver { $0.availability(false) }
    }
    func setDefaultLogLevel(_ level: Int32) {}
    func clearLogs() {}
    func writeStatus(_ message: LibboxStatusMessage?) {}
    func writeOutbounds(_ message: LibboxOutboundGroupItemIteratorProtocol?) {}
    func initializeClashMode(_ list: LibboxStringIteratorProtocol?, currentMode: String?) { deliver { $0.clashMode(currentMode) } }
    func updateClashMode(_ value: String?) { deliver { $0.clashMode(value) } }
    func writeLogs(_ iterator: LibboxLogIteratorProtocol?) {
        var lines: [String] = []
        while iterator?.hasNext() == true { if let entry = iterator?.next() { lines.append(entry.message) } }
        let batch = lines
        deliver { $0.observeLogs(batch) }
    }
    func writeGroups(_ iterator: LibboxOutboundGroupIteratorProtocol?) {
        var values: [ExperimentGroup] = []
        while iterator?.hasNext() == true {
            guard let group = iterator?.next() else { break }
            var items: [ExperimentGroup.Item] = []
            let entries = group.getItems()
            while entries?.hasNext() == true {
                guard let entry = entries?.next() else { break }
                items.append(.init(tag: entry.tag, delay: entry.urlTestDelay, testedAt: entry.urlTestTime))
            }
            values.append(.init(tag: group.tag, selected: group.selected, items: items))
        }
        let batch = values
        deliver { $0.updateGroups(batch) }
    }
    private struct ConnectionObservation: Sendable {
        let id, domain, destination, network, outbound, rule: String
        let closed: Bool
        let downlink: Int64
    }
    /// One main-actor hop per libbox batch, not per connection: a page load
    /// can open dozens of connections, and each Task costs a heap allocation
    /// and a context switch in the memory-limited extension.
    func write(_ events: LibboxConnectionEvents?) {
        guard events?.reset == false else { return }
        guard gate.shouldObserve(attachment: attachment) else { return }
        let iterator = events?.iterator()
        var batch: [ConnectionObservation] = []
        while iterator?.hasNext() == true {
            guard let event = iterator?.next(), let c = event.connection,
                  event.type == LibboxConnectionEventNew || event.type == LibboxConnectionEventClosed else { continue }
            batch.append(.init(id: event.id_, domain: c.domain, destination: c.destination, network: c.network, outbound: c.outbound,
                               rule: c.rule, closed: event.type == LibboxConnectionEventClosed, downlink: c.downlinkTotal))
        }
        guard !batch.isEmpty else { return }
        let observations = batch
        deliver { owner in
            for o in observations {
                owner.observeConnection(id: o.id, domain: o.domain, destination: o.destination, network: o.network, outbound: o.outbound, rule: o.rule, closed: o.closed, downlink: o.downlink)
            }
        }
    }
}
