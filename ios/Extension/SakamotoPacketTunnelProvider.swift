import Foundation
import Libbox
import NetworkExtension
import SakamotoKit
import WidgetKit

// Sakamoto PacketTunnelProvider — the iOS tunnel-side integration point.
//
// NOT part of the SwiftPM package and NOT compiled by ios/scripts/verify.sh.
// This file is compiled by the Xcode app project (ios/project.yml, target
// "SakamotoPacketTunnel") together with Libbox.xcframework
// (ios/scripts/build-libbox.sh).
//
// Lifecycle ported from SagerNet/sing-box-for-apple, dev branch:
//   Library/Network/ExtensionProvider.swift
// Source commit: d1224bb5081b3df5d0ecc55b1bd3d72ea6c60628 (2026-10-02).
// Copyright (C) 2022 by nekohasekai <contact-sagernet@sekai.icu>, GPLv3.
// See ExtensionPlatformInterface.swift for the full license header and
// NOTICE.md for the attribution record.
//
// Flow: Setup -> CommandServer -> startOrReloadService(configContent), with
// the sakamoto App <-> provider IPC (SakamotoKit.TunnelRequest/TunnelResponse)
// as the reload/keepalive transport instead of the upstream raw-options
// handleAppMessage.

open class SakamotoPacketTunnelProvider: NEPacketTunnelProvider {
    /// Implements both LibboxPlatformInterfaceProtocol (tun fd, interface
    /// monitor, notifications, TailscaleHostname) and LibboxCommandServer-
    /// HandlerProtocol (serviceStop/ServiceReload/proxy/crash/debug), which
    /// is why the same object is passed as both CommandServer arguments,
    /// exactly like the upstream ExtensionProvider.
    private lazy var platformInterface = ExtensionPlatformInterface(self)

    private var commandServer: LibboxCommandServer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let memorySourceLock = NSLock()
    private let memoryResetLock = NSLock()
    private var lastMemoryReset: String?
    private let memoryResponder = MemoryPressureResponder()
    @MainActor private var memoryPressure = MemoryPressureGate()
    private let locationRuntime = ProviderLocationRuntime()
    var locationProxyPort: Int? { locationRuntime.snapshot().enabled ? locationRuntime.port : nil }
    func setLocationFallback(_ address: String) { locationRuntime.setFallback(address) }
    private var tunnelStartOptions: TunnelStartOptions?
    @MainActor private var appliedReceipt: TunnelConfigurationReceipt?
    @MainActor private var experimentRunner: ProviderExperimentRunner?
    private let operationGate = TunnelOperationGate()
    @MainActor private var appliedFingerprint: String?
    private var recoverySession: MobilecoreRecoverySession?
    private var recoveryTicket: String?
    @MainActor private var recoveryReady = false
    @MainActor private var reloadCompletions = TunnelReloadCompletions()
    @MainActor private var provisionalOwner: UUID?
    @MainActor private var provisionalWatch: Task<Void, Never>?
    @MainActor private var stableVerification: Task<Void, Never>?

    /// Preferences carried through start options (upstream Override-
    /// Preferences). Read by ExtensionPlatformInterface when the core opens
    /// the tun and by includeAllNetworks reporting.
    struct OverridePreferences {
        var includeAllNetworks = false
        var systemProxyEnabled = true
        var excludeDefaultRoute = false
        var autoRouteUseSubRangesByDefault = false
        var excludeAPNsRoute = false
    }

    var overridePreferences: OverridePreferences?

    private enum Paths {
        /// All writable state lives in the app-group container shared with
        /// the containing app. The identifier is read from the target's
        /// Info.plist (key "SakamotoAppGroupIdentifier"); this repository
        /// deliberately does not hardcode one.
        static func sharedDirectory() throws -> String {
            guard let identifier = Bundle.main.object(
                forInfoDictionaryKey: "SakamotoAppGroupIdentifier"
            ) as? String else {
                throw ProviderStartupError(
                    "missing Info.plist key SakamotoAppGroupIdentifier"
                )
            }
            guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: identifier
            ) else {
                throw ProviderStartupError(
                    "app group \(identifier) is not provisioned for this target"
                )
            }
            return container.path
        }
    }

    struct ProviderStartupError: LocalizedError, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
        var errorDescription: String? { description }
    }

    // MARK: Lifecycle (mirrors sing-box-for-apple ExtensionProvider)

    override open func startTunnel(options startOptions: [String: NSObject]?) async throws {
        MobilecoreConfigEditBridge.register()
        operationGate.start()
        TunnelDiagnostics.clear()
        TunnelRuntimeEvidence.record(stage: "VPN startup", message: "Provider launched")
        startMemoryObservation()
        do {
            try await startTunnelService(options: startOptions)
        } catch {
            let canceled = operationGate.state == .stopping
            operationGate.stop()
            stopMemoryObservation()
            if let recoveryTicket { try? recoverySession?.failed(recoveryTicket) }
            await cancelStableVerification()
            if !canceled { TunnelDiagnostics.record(stage: "VPN startup", error: error) }
            await stopExperiments()
            locationRuntime.close()
            try? commandServer?.closeService()
            commandServer?.close(); commandServer = nil
            recoverySession?.releaseSnapshots()
            platformInterface.reset()
            if !canceled {
                SystemSurfaceStore.write(SystemSurfaceSnapshot(serviceState: .unavailable, phase: .unavailable))
                reloadSystemSurfaces()
            }
            throw error
        }
    }

    private func startTunnelService(options startOptions: [String: NSObject]?) async throws {
        let sharedDirectory = try Paths.sharedDirectory()
        captureNativeMemoryReset()
        var recoveryError: NSError?
        recoverySession = MobilecoreNewRecoverySession(sharedDirectory, &recoveryError)
        if let recoveryError { throw recoveryError }
        var recoveryDirectory = URL(fileURLWithPath: sharedDirectory).appendingPathComponent("recovery", isDirectory: true)
        var recoveryResources = URLResourceValues(); recoveryResources.isExcludedFromBackup = true
        try recoveryDirectory.setResourceValues(recoveryResources)
        guard let recoverySession else { throw ProviderStartupError("Recovery journal unavailable") }
        guard operationGate.state != .stopping else { try recoverySession.stop(); throw CancellationError() }
        // Explicit payloads originate in an app/system control action. Cold
        // on-demand starts must respect the persisted budget and stop hold.
        if let previous = try? checkedNativeValue({ recoverySession.statusJSON($0) }) {
            TunnelRuntimeEvidence.recordPreviousExit(previous)
        }
        recoveryTicket = try await TunnelRecoveryAdmission.begin(
            manual: startOptions?["configContent"] != nil,
            isActive: { self.operationGate.state != .stopping },
            begin: { manual in try checkedNativeValue { recoverySession.begin(manual, error: $0) } },
            status: { try checkedNativeValue { recoverySession.statusJSON($0) } })
        guard operationGate.state != .stopping else { try recoverySession.stop(); throw CancellationError() }
        let workingDirectory = sharedDirectory + "/Working"
        let cacheDirectory = sharedDirectory + "/Library/Caches"
        try FileManager.default.createDirectory(atPath: workingDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: cacheDirectory, withIntermediateDirectories: true)
        // Crash, OOM and power reports hold connection metadata and, in builds
        // before the libbox snapshot patch, the injected configuration. They are
        // device diagnostics: keep them out of device and iCloud backups.
        var reportsDirectory = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        var reportResources = URLResourceValues(); reportResources.isExcludedFromBackup = true
        try reportsDirectory.setResourceValues(reportResources)

        // Per-start options win; providerConfiguration is the cold-launch
        // fallback persisted by SakamotoNE.NETunnelController.
        let saved = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration ?? [:]
        if startOptions?["configContent"] == nil && saved["configContent"] != nil { throw TunnelStartOptions.ResolutionError.needsApply }
        let options = try TunnelStartOptions.resolveForProvider(startOptions: startOptions,
            providerConfiguration: saved,
            requiresApply: UserDefaults(suiteName: SystemSurfaceStore.groupIdentifier)?.bool(forKey: "sakamoto.profile.requiresApply") == true)
        overridePreferences = OverridePreferences(
            includeAllNetworks: (startOptions?["includeAllNetworks"] as? NSNumber)?.boolValue ?? false,
            systemProxyEnabled: (startOptions?["systemProxyEnabled"] as? NSNumber)?.boolValue ?? true,
            excludeDefaultRoute: (startOptions?["excludeDefaultRoute"] as? NSNumber)?.boolValue ?? false,
            autoRouteUseSubRangesByDefault: (startOptions?["autoRouteUseSubRangesByDefault"] as? NSNumber)?.boolValue ?? false,
            excludeAPNsRoute: (startOptions?["excludeAPNsRoute"] as? NSNumber)?.boolValue ?? false
        )

        let setup = LibboxSetupOptions()
        setup.basePath = sharedDirectory
        setup.workingPath = workingDirectory
        setup.tempPath = cacheDirectory
        setup.logMaxLines = 3000
        setup.debug = false
        setup.crashReportSource = "SakamotoNetworkExtension"
        setup.appVersion = appVersion()
        // Apple NetworkExtension memory ceilings (libbox applies the iOS
        // defaults itself when oomKillerEnabled and no explicit limit is set).
        setup.oomKillerEnabled = true
        var setupError: NSError?
        LibboxSetup(setup, &setupError)
        if let setupError {
            throw ProviderStartupError("(sakamoto) libbox setup: \(setupError.localizedDescription)")
        }

        commandServer = LibboxNewCommandServer(platformInterface, platformInterface, &setupError)
        if let setupError {
            throw ProviderStartupError(
                "(sakamoto) create command server: \(setupError.localizedDescription)"
            )
        }
        try commandServer!.start()
        locationRuntime.restore(server: commandServer!)

        do {
            try await options.startResolvedProfile(startOptions: startOptions, saved: saved) { transaction in
                if let transaction { try await self.applyWithOwner(options, transaction: transaction) }
                else { try await self.applyProfile(options) }
            }
        } catch {
            guard startOptions?["applyTransaction"] == nil, operationGate.state != .stopping, let failedTicket = recoveryTicket else { throw error }
            try recoverySession.failed(failedTicket)
            // Retained assets and metadata are checksum verified in Go. Current
            // signed libbox validates them again; recovery pauses learning.
            let retainedContent = try checkedNativeValue { recoverySession.retainedConfig($0) }
            let retainedMetadata = try checkedNativeValue { recoverySession.retainedMetadata($0) }
            var retained = try JSONDecoder().decode(TunnelStartOptions.self, from: Data(retainedMetadata.utf8))
            retained.configContent = retainedContent; retained.experimentJSON = nil; retained.validatedConfigSHA256 = nil
            try checkRecoveryProfile(options, retained)
            let (requested, _) = try await ProviderExperimentRunner.prepared(options, root: URL(fileURLWithPath: sharedDirectory))
            try checkRecoveryDNS(current: requested, retained: retainedContent)
            recoveryTicket = try checkedNativeValue { recoverySession.beginFallback($0) }
            try await applyProfile(retained)
            TunnelDiagnostics.record(stage: "Configuration recovered", error: ProviderStartupError("Using the verified saved configuration; learning paused. Review Config before applying changes."))
        }
        guard operationGate.state != .stopping, commandServer?.isServiceRunning() == true else { throw CancellationError() }
        guard operationGate.publishIfActive({
            SystemSurfaceStore.write(SystemSurfaceSnapshot(serviceState: .running, phase: .tunRunning))
            reloadSystemSurfaces()
        }) else { throw CancellationError() }
        writeTunnelMessage("(packet-tunnel): Here I stand")
        TunnelRuntimeEvidence.record(stage: "VPN running", message: "Core instance \(commandServer?.runningInstanceID() ?? 0); \(LibboxVersion())")
    }

    private func checkRecoveryProfile(_ current: TunnelStartOptions, _ retained: TunnelStartOptions) throws {
        guard let id = current.profileID, id == retained.profileID,
              (current.forceTailscaleDERP == true) == (retained.forceTailscaleDERP == true) else {
            throw ProviderStartupError("Saved VPN profile differs from the requested profile. Review and apply Config.")
        }
    }

    private func checkRecoveryDNS(current: String, retained: String) throws {
        var error: NSError?
        _ = MobilecoreCheckRegionalDNSRecovery(current, retained, &error)
        if let error { throw error }
    }

    private func reloadSystemSurfaces() {
        WidgetCenter.shared.reloadTimelines(ofKind: "com.pidal.sakamoto.vpn-widget")
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: "com.pidal.sakamoto.vpn-control")
        }
    }

    override open func stopTunnel(with reason: NEProviderStopReason) async {
        operationGate.stop()
        stopMemoryObservation()
        captureNativeMemoryReset()
        let footprint = TunnelRuntimeEvidence.memoryBytes().map(String.init) ?? "unavailable"
        let detail = "\(Self.stopReasonDescription(reason)); reason=\(reason.rawValue); core_instance=\(commandServer?.runningInstanceID() ?? 0); footprint_bytes=\(footprint)"
        let stopAction = TunnelStopPolicy.action(reason: reason.rawValue)
        if stopAction == .failure {
            TunnelDiagnostics.record(stage: "VPN stopped", error: NSError(domain: "NEProviderStopReason", code: reason.rawValue,
                userInfo: [NSLocalizedDescriptionKey: detail]))
        } else {
            TunnelDiagnostics.recordEvent(stage: "VPN stopped", message: detail)
        }
        do {
            switch stopAction {
            case .hold: try recoverySession?.stop()
            case .suspend:
                if let recoveryTicket { try recoverySession?.suspend(recoveryTicket) }
            case .failure:
                if let recoveryTicket { try recoverySession?.failed(recoveryTicket) }
            }
        } catch {
            TunnelDiagnostics.recordEvent(stage: "Recovery stop journal", message: error.localizedDescription)
        }
        await cancelStableVerification()
        SystemSurfaceStore.write(SystemSurfaceSnapshot(serviceState: .stopping, phase: .stopping))
        defer {
            SystemSurfaceStore.write(SystemSurfaceSnapshot(serviceState: .stopped, phase: .disconnected))
            reloadSystemSurfaces()
        }
        await stopExperiments()
        locationRuntime.close()
        writeTunnelMessage("(packet-tunnel) stopping, reason: \(reason.rawValue)")
        do {
            try commandServer?.closeService()
        } catch {
            // 2 = error log level (LibboxCommandClient log levels).
            commandServer?.writeMessage(2, message: "\(error)")
        }
        platformInterface.reset()
        if let commandServer {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            commandServer.close()
            self.commandServer = nil
        }
        recoverySession?.releaseSnapshots()
    }

    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        let request: TunnelRequest
        do {
            request = try TunnelRequest(data: messageData)
        } catch {
            return try? TunnelResponse.failure("bad request: \(error)").encode()
        }

        switch request {
        case .location(let settings):
            do {
                let snapshot = try await configureLocation(settings)
                return try? TunnelResponse(ok: true, location: snapshot).encode()
            } catch { return try? TunnelResponse.failure(TunnelDiagnostics.sanitized(error.localizedDescription)).encode() }
        case .ping:
            captureNativeMemoryReset()
            let snapshot = await runningSnapshot()
            return try? TunnelResponse(ok: true, state: snapshot).encode()
        case .recoverExperiment:
            do { try await recoverExperiment(); return try? TunnelResponse(ok: true).encode() }
            catch { return try? TunnelResponse.failure(TunnelDiagnostics.sanitized(error.localizedDescription)).encode() }
        case .removeLearnedDomain(let domain):
            do { try await removeLearned(domain); return try? TunnelResponse(ok: true).encode() }
            catch { return try? TunnelResponse.failure(TunnelDiagnostics.sanitized(error.localizedDescription)).encode() }
        case .reloadProfile(let options, let transaction, let replacing, let requestID):
            do {
                try await applyWithOwner(options, transaction: transaction, replacing: replacing, requestID: requestID ?? transaction)
                TunnelDiagnostics.clear()
                return try? TunnelResponse(ok: true, state: await runningSnapshot()).encode()
            } catch {
                TunnelDiagnostics.record(stage: "VPN reload", error: error)
                return try? TunnelResponse.failure(TunnelDiagnostics.sanitized(error.localizedDescription)).encode()
            }
        case .reloadConfig(let content):
            do {
                var options = tunnelStartOptions ?? TunnelStartOptions(configContent: content)
                options.configContent = content
                options.validatedConfigSHA256 = nil
                try await applyProfile(options)
                TunnelDiagnostics.clear()
                return try? TunnelResponse(ok: true).encode()
            } catch {
                TunnelDiagnostics.record(stage: "VPN reload", error: error)
                return try? TunnelResponse.failure(TunnelDiagnostics.sanitized(error.localizedDescription)).encode()
            }
        }
    }

    @MainActor private func runningSnapshot() -> TunnelStateSnapshot {
        let running = commandServer?.isServiceRunning() == true
        var snapshot = TunnelStateSnapshot(
            serviceState: operationGate.state ?? (running ? .running : .unavailable),
            detail: TunnelDiagnostics.latest().map { "\($0.stage): \($0.message)" },
            nativeInstanceID: running ? commandServer?.runningInstanceID() : nil,
            nativeVersion: LibboxVersion(), recoveryProtocol: MobilecoreRecoveryProtocol(),
            appliedReceipt: running ? appliedReceipt : nil
        )
        let completed = reloadCompletions.recentIDs
        snapshot.completedReloadID = completed.last
        snapshot.recentCompletedReloadIDs = completed
        return snapshot
    }

    override open func sleep() async {
        writeTunnelMessage("(packet-tunnel) ne-sleep; core_running=\(commandServer?.isServiceRunning() == true)")
        TunnelRuntimeEvidence.record(stage: "VPN sleep", message: "Core running=\(commandServer?.isServiceRunning() == true)")
        await MainActor.run { experimentRunner?.pauseForSleep() }
        commandServer?.pause()
    }

    override open func wake() {
        writeTunnelMessage("(packet-tunnel) ne-wake; core_running=\(commandServer?.isServiceRunning() == true)")
        commandServer?.wake()
        TunnelRuntimeEvidence.record(stage: "VPN wake", message: "Core running=\(commandServer?.isServiceRunning() == true)")
        Task { @MainActor [weak self] in self?.experimentRunner?.resumeFromWake() }
        experimentNetworkChanged()
    }

    func experimentNetworkChanged() {
        Task { @MainActor [weak self] in self?.experimentRunner?.networkChanged() }
    }

    func canConfigureNetwork() -> Bool { operationGate.state != .stopping }

    // MARK: Service control

    /// startOrReloadService with the generated sing-box config. Used by both
    /// startTunnel and the reloadConfig provider message — a regenerated
    /// config is applied without tearing down the tunnel, exactly like the
    /// official reload path (ConfigState: NeedsReconnect -> applied).
    @MainActor private func stopExperiments() async {
        await experimentRunner?.quiesce(); experimentRunner = nil
    }

    @MainActor private func recoverExperiment() throws {
        guard let runner = experimentRunner else { throw ProviderStartupError("Experiment is unavailable; apply a profile first") }
        try runner.beginRecovery(manual: true)
    }
    @MainActor private func removeLearned(_ domain: String) async throws {
        guard let runner = experimentRunner else { throw ProviderStartupError("No running Experiment profile") }
        try await runner.remove(domain)
    }
    @MainActor private func configureLocation(_ settings: VirtualLocationSettings?) async throws -> VirtualLocationSnapshot {
        guard operationGate.state == nil, let server = commandServer, server.isServiceRunning() else { throw ProviderStartupError("Wait for the VPN to finish starting or applying") }
        if let settings {
            let previous = VirtualLocationStore.load()
            let oldPort = locationProxyPort
            do {
                try locationRuntime.configure(settings, server: server)
                if oldPort != locationProxyPort { try await platformInterface.updateLocationProxy() }
                var saved = settings
                let position = locationRuntime.snapshot()
                if let latitude = position.latitude, let longitude = position.longitude { saved.latitude = latitude; saved.longitude = longitude }
                try VirtualLocationStore.save(saved)
            } catch {
                try? locationRuntime.configure(previous, server: server)
                try? await platformInterface.updateLocationProxy()
                throw error
            }
        }
        return locationRuntime.snapshot()
    }

    @MainActor private func applyWithOwner(_ options: TunnelStartOptions, transaction: UUID?, replacing: TunnelConfigurationReceipt? = nil, requestID: UUID? = nil) async throws {
        defer { reloadCompletions.record(requestID) }
        let root = URL(fileURLWithPath: try Paths.sharedDirectory())
        guard let id = options.profileID, UUID(uuidString: id) != nil else { throw ProviderStartupError("Missing profile ID") }
        let lease = try transaction.map { try ApplyLease(root: root, transaction: $0, owner: false) }
        let previous: TunnelStartOptions?
        if let rollback = lease?.rollback {
            previous = try rollback.reference.map { reference in
                guard let options = TunnelStartOptions(providerConfiguration: reference) else { throw TunnelStartOptions.ResolutionError.unverifiedInstalledProfile }
                try options.validateRouteSource()
                return options
            }
        } else {
            guard lease == nil || provisionalOwner == nil else { throw TunnelStartOptions.ResolutionError.unverifiedInstalledProfile }
            previous = tunnelStartOptions
        }
        try await applyProfile(options, replacing: replacing) {
            self.observeOwner(lease, manifest: root.appendingPathComponent("Profiles/\(id)/profile.json"), previous: previous)
        }
    }

    @MainActor private func observeOwner(_ lease: ApplyLease?, manifest: URL, previous: TunnelStartOptions?) {
        provisionalWatch?.cancel()
        provisionalOwner = lease?.transaction
        guard let lease else { return }
        provisionalWatch = Task { @MainActor [weak self] in
            await lease.observe(manifest: manifest, finalized: {
                (try? TunnelStartOptions.finalized(lease.transaction, for: manifest.deletingLastPathComponent().lastPathComponent)) == true
            }) {
                guard let self, let ticket = await lease.claimRollback(whileOwned: {
                    self.provisionalOwner == lease.transaction && self.operationGate.state != .stopping
                }, acquire: { self.operationGate.beginApply() }) else { return }
                defer { self.operationGate.finishApply(ticket) }
                do {
                    guard self.operationGate.isCurrent(ticket) else { return }
                    guard let previous else { throw ProviderStartupError("Initial Apply interrupted") }
                    try await self.applyProfileUnderGate(previous, replacing: nil, ticket: ticket)
                    self.provisionalOwner = nil
                } catch {
                    guard self.operationGate.isCurrent(ticket) else { return }
                    try? self.commandServer?.closeService()
                    self.cancelTunnelWithError(error)
                }
            }
        }
    }

    @MainActor private func applyProfile(_ input: TunnelStartOptions, replacing: TunnelConfigurationReceipt? = nil, didApply: () -> Void = {}) async throws {
        guard let ticket = operationGate.beginApply() else {
            throw ProviderStartupError("Configuration application is already running or the VPN is stopping")
        }
        defer { operationGate.finishApply(ticket) }
        try await applyProfileUnderGate(input, replacing: replacing, ticket: ticket)
        didApply()
    }

    @MainActor private func applyProfileUnderGate(_ input: TunnelStartOptions, replacing: TunnelConfigurationReceipt?, ticket: UInt64) async throws {
        MobilecoreConfigEditBridge.register()
        try input.validateRouteSource()
        var options = input
        options.configContent = try TailscaleConfigInjection.withoutAuthKey(input.configContent)
        if options.configContent != input.configContent {
            options.validatedConfigSHA256 = nil
        }
        if let replacing, appliedReceipt != replacing { throw ProviderStartupError("VPN configuration changed before rollback") }
        let root = URL(fileURLWithPath: try Paths.sharedDirectory())
        let fingerprint = try? TunnelRuntimeFingerprint.make(options: options, baseDirectory: root)
        if let fingerprint, fingerprint == appliedFingerprint, commandServer?.isServiceRunning() == true {
            writeTunnelMessage("(packet-tunnel) unchanged runtime retained; existing sessions preserved")
            return
        }
        let (content, settings) = try ProviderExperimentRunner.prepared(options, root: root)
        // Preflight before closing the previous monitor or service. The check
        // builds a second box next to the running one; skip it during live
        // reload when the app already preflight-validated these exact bytes.
        let preflightBefore = TunnelRuntimeEvidence.memoryBytes()
        let isLiveReload = commandServer?.isServiceRunning() == true
        if TunnelConfigPreflight.canSkipInExtensionCheck(
            content: content,
            options: options,
            isLiveReload: isLiveReload
        ) {
            TunnelRuntimeEvidence.record(
                stage: "Apply preflight",
                message: "before_bytes=\(preflightBefore.map(String.init) ?? "unavailable"); skipped=app_preflight; valid=true"
            )
        } else {
            var error: NSError?
            _ = LibboxCheckConfig(content, &error)
            TunnelRuntimeEvidence.record(
                stage: "Apply preflight",
                message: "before_bytes=\(preflightBefore.map(String.init) ?? "unavailable"); valid=\(error == nil)"
            )
            if let error { throw error }
        }
        let rollback = TunnelLiveReplacement(previous: tunnelStartOptions, receipt: appliedReceipt)
        let previousFingerprint = appliedFingerprint
        var capturedContent = content
        if let recoverySession, let recoveryTicket {
            let metadata = String(decoding: try JSONEncoder().encode(options), as: UTF8.self)
            capturedContent = try await Task.detached(priority: .utility) {
                try recoverySession.prepare(recoveryTicket, content: content, metadata: metadata, workingDirectory: root.appendingPathComponent("Working").path)
                return try checkedNativeValue { recoverySession.preparedConfig($0) }
            }.value
        }
        cancelStableVerification()
        await stopExperiments()
        guard operationGate.isCurrent(ticket) else { throw CancellationError() }
        // Once the native service is touched, only a completed start or rollback
        // can attest to the running rules again.
        appliedReceipt = nil
        appliedFingerprint = nil
        TunnelConfigurationReceiptStore.clear()
        try await rollback.perform(isCurrent: { operationGate.isCurrent(ticket) }) {
            try await startService(content: capturedContent, forceDERP: options.forceTailscaleDERP == true, ticket: ticket)
            guard operationGate.isCurrent(ticket) else { throw CancellationError() }
            try startExperiments(options: options, settings: settings, content: content, root: root)
            let instance = commandServer?.runningInstanceID() ?? 0
            guard instance > 0, let recoverySession, let recoveryTicket else { throw ProviderStartupError("Core recovery identity unavailable") }
            if recoveryReady { try recoverySession.replaced(recoveryTicket, instance: String(instance), version: LibboxVersion()) }
            else { try recoverySession.ready(recoveryTicket, instance: String(instance), version: LibboxVersion()); recoveryReady = true }
            scheduleStableVerification(ticket: recoveryTicket, instance: instance)
            appliedReceipt = try TunnelConfigurationReceipt(options: options)
            tunnelStartOptions = options
            appliedFingerprint = fingerprint
            TunnelConfigurationReceiptStore.record(options)
        } restore: { previous in
                do {
                    await stopExperiments()
                    let (oldContent, oldSettings) = try ProviderExperimentRunner.prepared(previous, root: root)
                    if let previousFingerprint, try TunnelRuntimeFingerprint.make(options: previous, baseDirectory: root) != previousFingerprint {
                        throw ProviderStartupError("The previous VPN rules changed during Apply")
                    }
                    var capturedPrevious = oldContent
                    if let recoverySession, let recoveryTicket {
                        let metadata = String(decoding: try JSONEncoder().encode(previous), as: UTF8.self)
                        capturedPrevious = try await Task.detached(priority: .utility) {
                            try recoverySession.prepare(recoveryTicket, content: oldContent, metadata: metadata, workingDirectory: root.appendingPathComponent("Working").path)
                            return try checkedNativeValue { recoverySession.preparedConfig($0) }
                        }.value
                    }
                    try await startService(content: capturedPrevious, forceDERP: previous.forceTailscaleDERP == true, ticket: ticket)
                    guard operationGate.isCurrent(ticket) else { throw CancellationError() }
                    try startExperiments(options: previous, settings: oldSettings, content: oldContent, root: root)
                    if let recoverySession, let recoveryTicket, let instance = commandServer?.runningInstanceID(), instance > 0 {
                        try recoverySession.replaced(recoveryTicket, instance: String(instance), version: LibboxVersion())
                        scheduleStableVerification(ticket: recoveryTicket, instance: instance)
                    }
                    appliedReceipt = try TunnelConfigurationReceipt(options: previous)
                    appliedFingerprint = previousFingerprint
                    TunnelConfigurationReceiptStore.record(previous)
                } catch {
                    TunnelDiagnostics.record(stage: "VPN reload rollback", error: error)
                    throw ProviderStartupError("VPN reload rollback failed; disconnect and reconnect")
                }
        }
    }

    @MainActor private func startExperiments(options: TunnelStartOptions, settings: ExperimentSettings?, content: String, root: URL) throws {
        guard let id = options.profileID, let settings else { return }
        guard let server = commandServer else { throw ProviderStartupError("Core command server unavailable") }
        let instanceID = server.runningInstanceID()
        let runner = try ProviderExperimentRunner(profileID: id, settings: settings, content: content, root: root, prober: ProviderLearningProber(server: server, instanceID: instanceID), memoryPressure: memoryPressure.elevated) { [weak self] candidate in
            guard let self, let server = self.commandServer, self.operationGate.state == nil else {
                throw ProviderStartupError("Provider stopped or configuration is being applied")
            }
            let started = Date()
            try await Task.detached(priority: .userInitiated) {
                try server.updateAutomaticDomains(candidate, expectedInstanceID: instanceID)
            }.value
            self.writeTunnelMessage("(packet-tunnel) automatic rules updated without core reload; elapsed_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        }
        experimentRunner = runner; runner.start()
    }

    @MainActor private func startService(content: String, forceDERP: Bool, ticket: UInt64) async throws {
        guard let commandServer else {
            throw ProviderStartupError("(sakamoto) command server not started")
        }
        // Libbox's synchronous start calls openTun, which blocks while its
        // async network-settings callback runs. Never hold the main actor
        // across that native call (or starve lifecycle/IPC callbacks).
        let gate = operationGate
        let started = Date()
        writeTunnelMessage("(packet-tunnel) core apply started")
        TunnelRuntimeEvidence.record(stage: "Core apply", message: "Started")
        try await Task.detached(priority: .userInitiated) {
            guard gate.isCurrent(ticket) else { throw CancellationError() }
            if MobilegenTailscaleForceDERPEnabled() != forceDERP {
                // Rebuild peer sockets only after closing the previous service.
                // An atomic policy alone cannot close an already-direct socket.
                try commandServer.closeService()
                MobilegenSetTailscaleForceDERP(forceDERP)
            }
            guard gate.isCurrent(ticket) else { throw CancellationError() }
            let runtime = try TailscaleConfigInjection.forTunnel(content) { try SharedTailscaleKey.load() }
            try commandServer.startOrReloadService(runtime, options: LibboxOverrideOptions())
            guard gate.isCurrent(ticket), commandServer.isServiceRunning() else {
                // Stop may win between the check above and the native call.
                // Close this captured server's late result, never publish it.
                try? commandServer.closeService()
                throw CancellationError()
            }
        }.value
        writeTunnelMessage("(packet-tunnel) core apply completed; elapsed_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        TunnelRuntimeEvidence.record(stage: "Core apply", message: "Completed; core_instance=\(commandServer.runningInstanceID()); elapsed_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    @MainActor private func cancelStableVerification() { stableVerification?.cancel(); stableVerification = nil }

    @MainActor private func scheduleStableVerification(ticket: String, instance: Int64) {
        stableVerification?.cancel()
        stableVerification = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(MobilecoreRecoveryStableSeconds()) * NSEC_PER_SEC)
                guard let self, !Task.isCancelled, self.operationGate.state == nil,
                      let server = self.commandServer, server.isServiceRunning(), server.runningInstanceID() == instance,
                      let session = self.recoverySession else { return }
                try await Task.detached(priority: .utility) { try session.stable(ticket, instance: String(instance)) }.value
            } catch is CancellationError { }
            catch { self?.writeTunnelMessage("(packet-tunnel) stable recovery receipt was not promoted") }
        }
    }

    /// CommandServerHandler.serviceStop entry point (ExtensionPlatformInterface).
    func stopTunnelService() {
        operationGate.stop()
        stopMemoryObservation()
        TunnelRuntimeEvidence.record(stage: "Core control stop", message: "Native service stop requested")
        try? recoverySession?.stop()
        Task { @MainActor [weak self] in self?.cancelStableVerification() }
        locationRuntime.close()
        do {
            try commandServer?.closeService()
        } catch {
            writeTunnelMessage("(packet-tunnel) stop service: \(error.localizedDescription)")
        }
        recoverySession?.releaseSnapshots()
        platformInterface.reset()
    }

    /// CommandServerHandler.serviceReload entry point (ExtensionPlatformInterface).
    func reloadTunnelService() async throws {
        writeTunnelMessage("(packet-tunnel) reloading service")
        reasserting = true
        defer { reasserting = false }
        guard let content = tunnelStartOptions?.configContent else {
            throw ProviderStartupError("(sakamoto) no config content to reload")
        }
        var options = tunnelStartOptions ?? TunnelStartOptions(configContent: content)
        options.configContent = content
        options.validatedConfigSHA256 = nil
        try await applyProfile(options)
    }

    /// Error-level message into the libbox log ring (upstream writeMessage).
    func writeTunnelMessage(_ message: String) {
        commandServer?.writeMessage(2, message: message)
    }

    private func captureNativeMemoryReset() {
        guard let root = try? Paths.sharedDirectory(),
              let reset = TunnelRuntimeEvidence.latestNativeMemoryReset(workingDirectory: URL(fileURLWithPath: root).appendingPathComponent("Working")) else { return }
        memoryResetLock.lock()
        let changed = lastMemoryReset != reset
        lastMemoryReset = reset
        memoryResetLock.unlock()
        if changed { TunnelDiagnostics.recordEvent(stage: "Native memory reset", message: reset) }
    }

    private func startMemoryObservation() {
        memorySourceLock.lock(); defer { memorySourceLock.unlock() }
        guard memoryPressureSource == nil, operationGate.state != .stopping else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: DispatchQueue(label: "com.pidal.sakamoto.memory-pressure"))
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, self.operationGate.state != .stopping else { return }
            let event = source.data
            self.respondToMemoryPressure(MemoryPressureResponder.level(warning: event.contains(.warning), critical: event.contains(.critical)))
        }
        memoryPressureSource = source
        source.resume()
    }

    /// Runs on the serial memory-pressure queue, never the main actor: the
    /// native release blocks for one Go collection.
    private func respondToMemoryPressure(_ level: MemoryPressureResponder.Level) {
        let action = memoryResponder.action(for: level)
        if action.releaseMemory {
            let before = TunnelRuntimeEvidence.memoryBytes().map(String.init) ?? "unavailable"
            MobilecoreReleaseMemory()
            TunnelRuntimeEvidence.record(stage: "Memory pressure", message: "System signal=warning; Go heap released; before_bytes=\(before)")
        } else if action.elevated {
            TunnelRuntimeEvidence.record(stage: "Memory pressure", message: "System signal=\(level.rawValue)")
        }
        Task { @MainActor [weak self] in
            guard let self, self.memoryPressure.accept(action), self.operationGate.state != .stopping else { return }
            self.experimentRunner?.setMemoryPressure(action.elevated)
        }
    }

    private func stopMemoryObservation() {
        memorySourceLock.lock()
        let source = memoryPressureSource
        memoryPressureSource = nil
        memorySourceLock.unlock()
        source?.cancel()
    }

    private static func stopReasonDescription(_ reason: NEProviderStopReason) -> String {
        let names = ["No specific reason", "User disconnected", "Provider failed", "No network available",
            "Unrecoverable network change", "Provider disabled", "Authentication canceled", "Configuration failed",
            "Idle timeout", "Configuration disabled", "Configuration removed", "Another VPN took priority",
            "User logged out", "User switched", "Connection failed", "System sleep", "App update", "NetworkExtension internal error"]
        return reason.rawValue >= 0 && reason.rawValue < names.count ? names[reason.rawValue] : "Unknown system stop reason"
    }

    private func appVersion() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return [version, build].compactMap { $0 }.joined(separator: " (")
            + (build != nil ? ")" : "")
    }
}
