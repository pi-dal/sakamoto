import XCTest
import Libbox
import SakamotoKit
import Darwin
@testable import Sakamoto

/// Native Go core + local command transport + real DataModel consumers;
/// synthetic direct-only configuration, no TUN, accounts or private sources.
@MainActor
final class NativePowerIntegrationTests: XCTestCase {
    func testDetailedStreamsFollowVisibilityAndPreserveTheRunningCore() async throws {
        try AppServiceSetup.apply()
        let shared = try AppPaths.sharedDirectory()
        let setup = LibboxSetupOptions()
        setup.basePath = shared.path
        setup.workingPath = shared.appendingPathComponent("Library/Caches/Working").path
        setup.tempPath = shared.appendingPathComponent("Library/Caches").path
        // Simulator container paths exceed sockaddr_un's 104-byte limit.
        // Use the core's authenticated loopback transport in this fixture.
        setup.commandServerListenPort = try freePort()
        setup.commandServerSecret = UUID().uuidString
        var setupError: NSError?
        LibboxSetup(setup, &setupError)
        if let setupError { throw setupError }
        defer { try? AppServiceSetup.apply() }
        let platform = ObservationTestPlatform()
        var error: NSError?
        var server = try XCTUnwrap(LibboxNewCommandServer(platform, platform, &error))
        if let error { throw error }
        let commanding = LibboxCoreCommanding()
        let data = DataModel(commanding: commanding)
        defer { data.deactivate(); commanding.stop(); try? server.closeService(); server.close() }
        try server.start()
        let config = """
        {"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"MainProxy","outbounds":["direct"]}],"route":{"rules":[{"clash_mode":"global","action":"route","outbound":"MainProxy"},{"clash_mode":"direct","action":"route","outbound":"direct"}],"final":"MainProxy"},"experimental":{"clash_api":{"default_mode":"rule"}}}
        """
        try server.startOrReloadService(config, options: LibboxOverrideOptions())
        let instance = server.runningInstanceID()
        commanding.start()
        try await eventually { commanding.isAvailable }
        var samples = 0
        let stream = commanding.traffic()
        let consumer = Task { for await _ in stream { samples += 1 } }
        defer { consumer.cancel() }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(samples, 0)
        var evidence: [[String: Any]] = [["stage": "hidden", "samples": samples]]
        for _ in 0..<3 {
            commanding.setDataVisible(true); data.activate()
            let before = samples
            try await eventually { samples > before && data.traffic != nil }
            XCTAssertEqual(server.runningInstanceID(), instance)
            evidence.append(["stage": "data", "samples": samples, "same_core": true])
            commanding.setDataVisible(false); data.deactivate()
            let hidden = samples
            try await Task.sleep(nanoseconds: 1_200_000_000)
            XCTAssertEqual(samples, hidden)
        }
        for _ in 0..<10 { commanding.setDataVisible(true); commanding.setDataVisible(false) }
        commanding.setForeground(false)
        XCTAssertFalse(commanding.isAvailable)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let hidden = samples
        commanding.setForeground(true)
        try await eventually { commanding.isAvailable }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(samples, hidden)
        XCTAssertEqual(server.runningInstanceID(), instance)
        try await commanding.setClashMode(.direct)
        try await eventually { commanding.currentClashMode() == .direct }
        evidence.append(["stage": "foreground", "same_core": true, "action": "direct"])
        try server.closeService(); server.close()
        try await eventually { !commanding.isAvailable }
        server = try XCTUnwrap(LibboxNewCommandServer(platform, platform, &error))
        if let error { throw error }
        try server.start()
        try server.startOrReloadService(config, options: LibboxOverrideOptions())
        try await eventually { commanding.isAvailable }
        try await commanding.setClashMode(.global)
        try await eventually { commanding.currentClashMode() == .global }
        evidence.append(["stage": "transport_recovery", "action": "global"])
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "power-observation"; attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMemoryReportKeepsTheNativeCoreRunning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = LibboxSetupOptions()
        setup.basePath = root.path
        setup.workingPath = root.path
        setup.tempPath = root.path
        setup.commandServerListenPort = try freePort()
        setup.commandServerSecret = UUID().uuidString
        setup.crashReportSource = "MemoryReportFixture"
        var error: NSError?
        LibboxSetup(setup, &error)
        if let error { throw error }
        defer { try? AppServiceSetup.apply() }
        let platform = ObservationTestPlatform()
        let server = try XCTUnwrap(LibboxNewCommandServer(platform, platform, &error))
        if let error { throw error }
        defer { try? server.closeService(); server.close() }
        try server.start()
        let config = #"{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}"#
        try server.startOrReloadService(config, options: LibboxOverrideOptions())
        let instance = server.runningInstanceID()
        XCTAssertGreaterThan(instance, 0)
        let client = try XCTUnwrap(LibboxNewStandaloneCommandClient())
        try client.triggerOOMReport()
        XCTAssertTrue(server.isServiceRunning())
        XCTAssertEqual(server.runningInstanceID(), instance)

        let reports = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("oom_reports"), includingPropertiesForKeys: nil)
        let report = try XCTUnwrap(reports.first)
        let files = try FileManager.default.contentsOfDirectory(at: report, includingPropertiesForKeys: [.fileSizeKey])
        let kinds = ["allocs", "block", "goroutine", "heap", "mutex", "threadcreate"]
        for kind in kinds {
            let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix(".\(kind).pb") })
            let data = try Data(contentsOf: file)
            XCTAssertEqual(Array(data.prefix(2)), [0x1f, 0x8b], "Expected a gzip-compressed pprof profile")
        }
        let evidence: [String: Any] = ["passed": true, "profiles": kinds, "core_instance": instance, "native_version": LibboxVersion(), "go_version": LibboxGoVersion()]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "ios-native-memory-report"; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Failure scenarios 19–20 in docs/mobile-stability-recovery.md. OS
    /// pressure cannot be raised without root, so the test feeds the shared
    /// responder/gate the transitions the provider's dispatch source emits.
    func testMemoryWarningReleasesHeapAndPausesOnlyLearningEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = LibboxSetupOptions()
        setup.basePath = root.path
        setup.workingPath = root.path
        setup.tempPath = root.path
        setup.commandServerListenPort = try freePort()
        setup.commandServerSecret = UUID().uuidString
        var error: NSError?
        LibboxSetup(setup, &error)
        if let error { throw error }
        defer { try? AppServiceSetup.apply() }
        let platform = ObservationTestPlatform()
        let server = try XCTUnwrap(LibboxNewCommandServer(platform, platform, &error))
        if let error { throw error }
        defer { try? server.closeService(); server.close() }
        try server.start()
        let config = """
        {"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"},{"type":"direct","tag":"alternate"},{"type":"selector","tag":"MainProxy","outbounds":["direct","alternate"]}],"route":{"final":"MainProxy"},"experimental":{"clash_api":{"default_mode":"rule"}}}
        """
        try server.startOrReloadService(config, options: LibboxOverrideOptions())
        let instance = server.runningInstanceID()
        var settings = ExperimentSettings(); settings.mode = .auto; settings.threshold = 3
        // Learning resolves its proxy from the generated rule shape.
        let learningContent = #"{"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"MainProxy","outbounds":["direct"]}],"route":{"final":"direct","rules":[{"rule_set":["rs-proxy"],"outbound":"MainProxy","action":"route"}]}}"#
        let runner = try ProviderExperimentRunner(profileID: UUID().uuidString, settings: settings, content: learningContent, root: root) { _ in }
        defer { runner.stop() }
        runner.start()
        try await eventually { runner.connected && runner.evidenceAttached && !runner.groups.isEmpty }
        var evidence: [[String: Any]] = [["stage": "running", "evidence_attached": true, "core_instance": instance]]

        let responder = MemoryPressureResponder()
        var gate = MemoryPressureGate()
        let warning = responder.action(for: .warning)
        XCTAssertTrue(warning.releaseMemory)
        let before = TunnelRuntimeEvidence.memoryBytes() ?? 0
        MobilecoreReleaseMemory()
        let after = TunnelRuntimeEvidence.memoryBytes() ?? 0
        XCTAssertTrue(gate.accept(warning))
        runner.setMemoryPressure(gate.elevated)
        try await eventually { runner.connected && !runner.evidenceAttached && !runner.groups.isEmpty }
        XCTAssertEqual(server.runningInstanceID(), instance)
        evidence.append(["stage": "warning", "released": true, "footprint_before": before, "footprint_after": after,
                         "evidence_attached": false, "same_core": true])

        // Fallback still observes selection changes while evidence is paused.
        let control = try XCTUnwrap(LibboxNewStandaloneCommandClient())
        try control.selectOutbound("MainProxy", outboundTag: "alternate")
        try await eventually { runner.groups.first { $0.tag == "MainProxy" }?.selected == "alternate" }
        // The swap leaves the runner attached. (Attachment fencing itself is
        // not provoked here: a client-side disconnect sends no late callback.)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(runner.connected)
        evidence.append(["stage": "paused_fallback", "selection_observed": "alternate", "connected_after_swap": runner.connected])

        let repeated = responder.action(for: .warning)
        let critical = responder.action(for: .critical)
        XCTAssertFalse(repeated.releaseMemory, "Repeated warnings must not release again within 30 seconds")
        XCTAssertFalse(critical.releaseMemory, "Critical release belongs to the native protection")
        let normal = responder.action(for: .normal)
        XCTAssertTrue(gate.accept(normal))
        XCTAssertFalse(gate.accept(critical), "A late critical transition must not re-pause after normal")
        XCTAssertFalse(gate.elevated)
        runner.setMemoryPressure(gate.elevated)
        try await eventually { runner.connected && runner.evidenceAttached }
        XCTAssertEqual(server.runningInstanceID(), instance)
        evidence.append(["stage": "normal", "evidence_attached": true, "same_core": true,
                         "repeat_release": repeated.releaseMemory, "critical_release": critical.releaseMemory, "stale_accepted": false])
        runner.stop()

        let paused = try ProviderExperimentRunner(profileID: UUID().uuidString, settings: settings, content: learningContent, root: root, memoryPressure: true) { _ in }
        paused.start()
        try await eventually { paused.connected && !paused.evidenceAttached && !paused.groups.isEmpty }
        paused.stop()
        paused.setMemoryPressure(false)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(paused.connected, "Stop must win over a later pressure change")
        XCTAssertEqual(server.runningInstanceID(), instance)
        evidence.append(["stage": "created_under_pressure", "evidence_attached": false, "stop_wins": !paused.connected])

        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "ios-memory-pressure-response"; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func freePort() throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(descriptor, socketAddress, size) == 0 else { return Int32(-1) }
                return getsockname(descriptor, socketAddress, &size)
            }
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return Int32(UInt16(bigEndian: address.sin_port))
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !condition() && Date() < end { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertTrue(condition(), "Observation transition did not complete")
    }
}

final class ObservationTestPlatform: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    var testInterface = ""
    private func unsupported() -> NSError { NSError(domain: "SyntheticObservationServer", code: 1) }
    func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws { throw unsupported() }
    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_ fd: Int32) throws {}
    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        listener?.updateDefaultInterface(testInterface, interfaceIndex: testInterface.isEmpty ? -1 : Int32(if_nametoindex(testInterface)), isExpensive: false, isConstrained: false)
    }
    func closeDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {}
    func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        let interfaces = ObservationInterfaces()
        if !testInterface.isEmpty {
            let network = LibboxNetworkInterface()
            network.name = testInterface
            network.index = Int32(if_nametoindex(testInterface))
            network.type = LibboxInterfaceTypeOther
            network.flags = Int32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)
            network.mtu = 16384
            network.addresses = ObservationAddresses()
            interfaces.item = network
        }
        return interfaces
    }
    func underNetworkExtension() -> Bool { false }
    func includeAllNetworks() -> Bool { false }
    func clearDNSCache() {}
    func readWIFIState() -> LibboxWIFIState? { nil }
    func tailscaleHostname() -> String { "observation-test" }
    func useProcFS() -> Bool { false }
    func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32, destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner { throw unsupported() }
    func startNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws {}
    func closeNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws {}
    func registerMyInterface(_ name: String?) {}
    func localDNSTransport() -> LibboxLocalDNSTransportProtocol? { nil }
    func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws { throw unsupported() }
    func usePlatformShell() -> Bool { false }
    func checkPlatformShell() throws { throw unsupported() }
    func openShellSession(_ user: LibboxPlatformUser?, command: String?, environ: LibboxStringIteratorProtocol?, term: String?, rows: Int32, cols: Int32) throws -> any LibboxShellSessionProtocol { throw unsupported() }
    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String { "" }
    func lookupSFTPServer(_ error: NSErrorPointer) -> String { "" }
    func lookupUser(_ username: String?) throws -> LibboxPlatformUser { throw unsupported() }
    func usePlatformBridge() -> Bool { false }
    func createBridge(_ options: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol { throw unsupported() }
    func serviceStop() throws {}
    func serviceReload() throws {}
    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus { LibboxSystemProxyStatus() }
    func setSystemProxyEnabled(_ enabled: Bool) throws {}
    func triggerNativeCrash() throws { throw unsupported() }
    func writeDebugMessage(_ message: String?) {}
    func send(_ notification: LibboxNotification?) throws {}
    func cancelNotification(_ identifier: String?, typeID: Int32) throws {}
}

private final class ObservationInterfaces: NSObject, LibboxNetworkInterfaceIteratorProtocol {
    var item: LibboxNetworkInterface?
    func hasNext() -> Bool { item != nil }
    func next() -> LibboxNetworkInterface? { defer { item = nil }; return item }
}

private final class ObservationAddresses: NSObject, LibboxStringIteratorProtocol {
    var values = ["127.0.0.1/8", "::1/128"].makeIterator()
    var current: String?
    func len() -> Int32 { 2 }
    func hasNext() -> Bool { current = values.next(); return current != nil }
    func next() -> String { current ?? "" }
}
