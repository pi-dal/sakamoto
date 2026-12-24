import Combine
import Foundation
import Libbox
import SakamotoKit
import XCTest
@testable import Sakamoto

private final class SynchronizeTrackingDefaults: UserDefaults, @unchecked Sendable {
    var synchronizeCount = 0
    override func synchronize() -> Bool {
        synchronizeCount += 1
        return super.synchronize()
    }
}

private final class StubTailscaleKeyStore: TailscaleAuthKeyStoring, @unchecked Sendable {
    var hasAuthKey: Bool { false }
    func readAuthKey() throws -> String? { nil }
    func storeAuthKey(_ key: String) throws {}
    func deleteAuthKey() throws {}
}

@MainActor
private final class StubHomeTunnel: TunnelControlling {
    func connect(options: TunnelStartOptions) async throws {}
    func disconnect() async throws {}
    func ping() async throws -> TunnelStateSnapshot { TunnelStateSnapshot(serviceState: .stopped) }
    func reload(configContent: String) async throws {}
    nonisolated func observations() -> AsyncStream<TunnelObservation> { AsyncStream { $0.finish() } }
}

@MainActor
final class PerformanceOptimizationAppTests: XCTestCase {
    private func validTunConfig(final outbound: String = "direct", address: String = "172.19.0.1/30") -> String {
        """
        {"log":{"level":"warn"},"dns":{"servers":[{"type":"udp","tag":"direct-dns","server":"192.0.2.53"}],"final":"direct-dns"},"inbounds":[{"type":"tun","tag":"tun-in","address":["\(address)"]}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[],"final":"\(outbound)"}}
        """
    }

    func testConfigStorePreflightReceiptAndNoMainActorSynchronize() throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-app-perf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(SynchronizeTrackingDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubTailscaleKeyStore())
        let profile = TunnelProfile(name: "PerfFixture", config: validTunConfig())
        let profileDir = try AppPaths.sharedDirectory().appendingPathComponent("Profiles/\(profile.id)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: profileDir) }

        try store.installProfile(profile)
        XCTAssertEqual(defaults.synchronizeCount, 0, "ConfigStore.persistProfilesChecked must not block @MainActor with UserDefaults.synchronize()")

        let options = try store.connectionOptions()
        XCTAssertEqual(options.validatedConfigSHA256, TunnelConfigPreflight.sha256Hex(of: options.configContent))
        XCTAssertTrue(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: options.configContent,
            options: options,
            isLiveReload: true
        ))
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: options.configContent,
            options: options,
            isLiveReload: false
        ))
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: options.configContent + "\n",
            options: options,
            isLiveReload: true
        ))
    }

    func testHomeModelIgnoresIrrelevantConfigStoreMutations() throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-home-narrow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubTailscaleKeyStore())
        let profile = TunnelProfile(name: "Primary", config: validTunConfig())
        let profileDir = try AppPaths.sharedDirectory().appendingPathComponent("Profiles/\(profile.id)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: profileDir) }
        try store.installProfile(profile)

        let home = HomeModel(tunnel: StubHomeTunnel(), commanding: nil, store: store)
        var changes = 0
        let subscription = home.objectWillChange.sink { _ in changes += 1 }
        defer { subscription.cancel() }

        // First policy commit changes configState (.needsReconnect -> .needsRegenerate) and sourcesChanged (false -> true).
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "api.example", action: "proxy")]))
        XCTAssertGreaterThan(changes, 0)
        changes = 0

        // Subsequent irrelevant policy/node/non-empty config mutations must NOT invalidate HomeModel.
        try store.commitPolicy(PolicyBook(rules: [
            StagedPolicyRule(match: "api.example", action: "proxy"),
            StagedPolicyRule(match: "cdn.example", action: "direct"),
        ]))
        XCTAssertEqual(changes, 0, "Policy edits when Home projection is unchanged must not invalidate HomeModel")

        try store.commitNodesSources(NodesSourcesBook(nodes: [
            StagedNode(rawLink: "socks://192.0.2.1:1080#Fixture", tag: "Fixture", type: "socks", server: "192.0.2.1")
        ]))
        XCTAssertEqual(changes, 0, "Node source edits when Home projection is unchanged must not invalidate HomeModel")

        try store.save(validTunConfig(address: "172.19.0.5/30"))
        XCTAssertEqual(changes, 0, "Non-empty config text updates must not invalidate HomeModel when Home state is unchanged")

        // Relevant profileError update MUST invalidate HomeModel.
        store.reportProfileError(TunnelProfile.InvalidProfile("Fixture error"))
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(home.store.profileError, "Fixture error")
    }

    func testProviderExperimentRunnerStatusDeduplicatesAndConnectionGateFollowsState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let profileID = UUID().uuidString
        var settings = ExperimentSettings()
        settings.mode = .auto
        let content = #"{"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"MainProxy","outbounds":["direct"]}],"route":{"final":"direct","rules":[{"rule_set":["rs-proxy"],"outbound":"MainProxy","action":"route"}]}}"#
        let runner = try ProviderExperimentRunner(profileID: profileID, settings: settings, content: content, root: root) { _ in }
        defer { runner.stop() }

        XCTAssertFalse(runner.connectionGate.shouldObserve(attachment: 0))

        runner.availability(true)
        let statusFile = try ExperimentFiles.directory(profileID: profileID, root: root).appendingPathComponent("experiment-runtime.json")

        // First transition writes "Waiting for the core command channel".
        runner.availability(false)
        let firstState = try ExperimentFiles.read(profileID: profileID, root: root)
        XCTAssertEqual(firstState.status, "Waiting for the core command channel")

        // Pause briefly so any duplicate Date() write would differ.
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.availability(false)
        let secondState = try ExperimentFiles.read(profileID: profileID, root: root)
        XCTAssertEqual(secondState.updatedAt, firstState.updatedAt, "Identical status message must not rewrite experiment-runtime.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: statusFile.path))
    }

    func testDataModelPersistedLogsAndCommandChannelCoalescedVisibility() async throws {
        try AppServiceSetup.apply()
        let shared = try AppPaths.sharedDirectory()
        let setup = LibboxSetupOptions()
        setup.basePath = shared.path
        setup.workingPath = shared.appendingPathComponent("Library/Caches/Working").path
        setup.tempPath = shared.appendingPathComponent("Library/Caches").path
        setup.commandServerListenPort = try freePort()
        setup.commandServerSecret = UUID().uuidString
        var setupError: NSError?
        LibboxSetup(setup, &setupError)
        if let setupError { throw setupError }
        defer { try? AppServiceSetup.apply() }

        TunnelDiagnostics.recordEvent(stage: "PerfTest", message: "coalesced check")

        let platform = ObservationTestPlatform()
        var error: NSError?
        let server = try XCTUnwrap(LibboxNewCommandServer(platform, platform, &error))
        if let error { throw error }
        let commanding = LibboxCoreCommanding()
        let data = DataModel(commanding: commanding)
        defer { data.deactivate(); commanding.stop(); try? server.closeService(); server.close() }

        data.activate()
        XCTAssertFalse(data.logs.isEmpty)
        let timestamp = try XCTUnwrap(data.logs.last?.split(separator: " ").first.map(String.init))
        XCTAssertNotNil(ISO8601DateFormatter().date(from: timestamp))

        try server.start()
        let config = #"{"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}"#
        try server.startOrReloadService(config, options: LibboxOverrideOptions())
        commanding.start()
        try await eventually { commanding.isAvailable }

        commanding.setDataVisible(true)
        try await eventually { data.traffic != nil }
        commanding.setDataVisible(false)
        try await eventually { data.connections.isEmpty }
    }

    // MARK: - P2-10: Shared Go Mobilecore* config editing bridge

    func testMobilecoreConfigEditBridgeProxyChainParityAndErrors() throws {
        try AppServiceSetup.apply()
        XCTAssertTrue(ConfigEditBridge.isRegistered, "AppServiceSetup must register the Mobilecore config edit bridge")

        let uuid = "00000000-0000-4000-8000-000000000001"
        let base = """
        {
          "log": {"level": "warn"},
          "outbounds": [
            {"type": "selector", "tag": "MainProxy", "outbounds": ["Entries", "ExitOnly"], "default": "ExitOnly"},
            {"type": "urltest", "tag": "Entries", "outbounds": ["Entry", "Landing"]},
            {"type": "selector", "tag": "ExitOnly", "outbounds": ["Landing"]},
            {"type": "vless", "tag": "Entry", "server": "192.0.2.1", "server_port": 18001, "uuid": "\(uuid)"},
            {"type": "vless", "tag": "Landing", "server": "192.0.2.2", "server_port": 18002, "uuid": "\(uuid)"},
            {"type": "vmess", "tag": "Other", "server": "198.51.100.1", "server_port": 18003, "uuid": "\(uuid)", "security": "auto"},
            {"type": "direct", "tag": "direct"},
            {"type": "block", "tag": "block"},
            {"type": "dns", "tag": "dns-out"}
          ],
          "route": {
            "final": "MainProxy",
            "rules": [
              {"clash_mode": "Global", "action": "route", "outbound": "MainProxy"},
              {"rule_set": ["rs-proxy"], "action": "route", "outbound": "MainProxy"},
              {"type": "logical", "mode": "or", "rules": [{"domain": ["example.com"]}], "outbound": "MainProxy", "action": "route"},
              {"domain": ["direct.example"], "outbound": "direct", "action": "route"}
            ]
          },
          "dns": {
            "servers": [
              {"type": "https", "tag": "remote", "server": "dns.example", "detour": "MainProxy"},
              {"type": "udp", "tag": "local", "server": "127.0.0.1", "detour": "direct"}
            ]
          }
        }
        """

        XCTAssertNil(ProxyChainSettings.importedChain(in: base))
        XCTAssertEqual(try ProxyChainSettings.unchainedImportedConfig(base), base)
        XCTAssertEqual(try ProxyChainSettings(enabled: false, exit: "Landing").applying(to: base), base)

        let chain = ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Landing")
        let applied = try chain.applying(to: base)
        var directError: NSError?
        let directApplied = MobilecoreApplyProxyChainJSON(base, "MainProxy", "Landing", &directError)
        XCTAssertNil(directError)
        XCTAssertEqual(applied, directApplied, "ProxyChainSettings.applying must execute MobilecoreApplyProxyChainJSON identically")

        let detected = ProxyChainSettings.importedChain(in: applied)
        XCTAssertEqual(detected, chain)

        let unchained = try ProxyChainSettings.unchainedImportedConfig(applied)
        var unchainError: NSError?
        let directUnchained = MobilecoreUnchainConfigJSON(applied, &unchainError)
        XCTAssertNil(unchainError)
        XCTAssertEqual(unchained, directUnchained)
        XCTAssertNil(ProxyChainSettings.importedChain(in: unchained))

        // Failure modes & routing cycle errors must match Go bridge behavior.
        let detourCycleConfig = """
        {"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443,"detour":"Exit"},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}
        """
        XCTAssertThrowsError(try ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Exit").applying(to: detourCycleConfig)) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("routing cycle"), "Unexpected cycle error: \(error)")
        }

        let groupCycleConfig = """
        {"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["GroupA"]},{"type":"selector","tag":"GroupA","outbounds":["GroupB"]},{"type":"selector","tag":"GroupB","outbounds":["GroupA"]},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}
        """
        XCTAssertThrowsError(try ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Exit").applying(to: groupCycleConfig)) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("routing cycle"), "Unexpected group cycle error: \(error)")
        }

        for invalid in [
            ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Missing"),
            ProxyChainSettings(enabled: true, upstream: "Landing", exit: "Landing"),
            ProxyChainSettings(enabled: true, upstream: "ExitOnly", exit: "Landing"),
            ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "direct"),
        ] {
            XCTAssertThrowsError(try invalid.applying(to: base))
        }
        XCTAssertThrowsError(try ProxyChainSettings.unchainedImportedConfig("{invalid"))
    }

    func testMobilecoreConfigEditBridgeNodeLinkInspectionAndUpdating() throws {
        try AppServiceSetup.apply()
        XCTAssertTrue(ConfigEditBridge.isRegistered)

        // 1. vmess:// JSON payload preserves extra fields and port <= 0 (port: nil)
        let vmessJSON = #"{"add":"192.0.2.10","aid":"0","id":"00000000-0000-4000-8000-000000000001","net":"ws","port":"8443","ps":"Tokyo Node","tls":"tls"}"#
        let vmessLink = "vmess://" + Data(vmessJSON.utf8).base64EncodedString()
        let vmessEndpoint = try NodeLinkEditing.endpoint(vmessLink)
        XCTAssertEqual(vmessEndpoint, NodeLinkEditing.Endpoint(remark: "Tokyo Node", server: "192.0.2.10", port: 8443))

        let updatedVMess = try NodeLinkEditing.updating(vmessLink, remark: "  New Tokyo  ", server: " 198.51.100.5 ", port: nil)
        var directVMessErr: NSError?
        let directUpdatedVMess = MobilecoreUpdateNodeLink(vmessLink, "  New Tokyo  ", " 198.51.100.5 ", 0, &directVMessErr)
        XCTAssertNil(directVMessErr)
        XCTAssertEqual(updatedVMess, directUpdatedVMess)
        XCTAssertEqual(try NodeLinkEditing.endpoint(updatedVMess), NodeLinkEditing.Endpoint(remark: "New Tokyo", server: "198.51.100.5", port: 8443))

        let vmessPayloadData = try XCTUnwrap(Data(base64Encoded: String(updatedVMess.dropFirst("vmess://".count))))
        let vmessObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: vmessPayloadData) as? [String: Any])
        XCTAssertEqual(vmessObj["net"] as? String, "ws")
        XCTAssertEqual(vmessObj["tls"] as? String, "tls")

        // 2. URL links + IPv6 + Shadowrocket base64 authority + mport=
        let vless = "vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?security=reality&pbk=ABC#Old"
        let updatedVLess = try NodeLinkEditing.updating(vless, remark: "V6 Node", server: "2001:db8::2", port: 2443)
        XCTAssertTrue(updatedVLess.contains("@[2001:db8::2]:2443?"))
        XCTAssertTrue(updatedVLess.contains("pbk=ABC"))
        XCTAssertEqual(try NodeLinkEditing.endpoint(updatedVLess), NodeLinkEditing.Endpoint(remark: "V6 Node", server: "2001:db8::2", port: 2443))

        let hy2 = "hy2://secret@192.0.2.1:443?mport=1000-2000#OldHop"
        XCTAssertEqual(try NodeLinkEditing.endpoint(hy2), NodeLinkEditing.Endpoint(remark: "OldHop", server: "192.0.2.1", port: nil))
        let updatedHy2 = try NodeLinkEditing.updating(hy2, remark: "NewHop", server: "198.51.100.1", port: nil)
        XCTAssertEqual(try NodeLinkEditing.endpoint(updatedHy2), NodeLinkEditing.Endpoint(remark: "NewHop", server: "198.51.100.1", port: nil))
        XCTAssertTrue(updatedHy2.contains("mport=1000-2000"))

        // 3. Go-specific validation failures prove Go MobilecoreInspectNodeLinkJSON/UpdateNodeLink are active (Swift fallback historically accepted https:// and colon-port server)
        XCTAssertThrowsError(try NodeLinkEditing.endpoint("https://example.com/sub"))
        XCTAssertThrowsError(try NodeLinkEditing.endpoint("sub://example.com/sub"))
        XCTAssertThrowsError(try NodeLinkEditing.updating(vless, remark: "Good", server: "192.0.2.2:443", port: 443))
        XCTAssertThrowsError(try NodeLinkEditing.updating(vless, remark: "Good", server: "[2001:db8::1", port: 443))
        XCTAssertThrowsError(try NodeLinkEditing.updating(vless, remark: "Good", server: "192.0.2.2", port: 0))
        XCTAssertThrowsError(try NodeLinkEditing.updating(vless, remark: "Good", server: "192.0.2.2", port: 65536))
    }

    func testMobilecoreConfigEditBridgeSelectorGroupDefaultPersistence() throws {
        try AppServiceSetup.apply()
        XCTAssertTrue(ConfigEditBridge.isRegistered)

        let uuid = "00000000-0000-4000-8000-000000000001"
        let config = """
        {
          "log": {"level": "warn"},
          "dns": {"servers": [{"type": "udp", "tag": "direct-dns", "server": "192.0.2.53"}], "final": "direct-dns"},
          "inbounds": [{"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"]}],
          "outbounds": [
            {"type": "selector", "tag": "MainProxy", "outbounds": ["Entries", "Landing"], "default": "Landing"},
            {"type": "urltest", "tag": "Entries", "outbounds": ["Entry", "Landing"]},
            {"type": "vless", "tag": "Entry", "server": "192.0.2.1", "server_port": 18001, "uuid": "\(uuid)"},
            {"type": "vless", "tag": "Landing", "server": "192.0.2.2", "server_port": 18002, "uuid": "\(uuid)"},
            {"type": "direct", "tag": "direct"}
          ],
          "route": {"rules": [], "final": "MainProxy"}
        }
        """

        // Direct selector persistence matches MobilecoreApplyGroupSelectionJSON identically.
        let selected = try ProxyGroupEditing.applyingSelection("Entries", to: "MainProxy", in: config)
        var directErr: NSError?
        let directSelected = MobilecoreApplyGroupSelectionJSON(config, "MainProxy", "Entries", &directErr)
        XCTAssertNil(directErr)
        XCTAssertEqual(selected, directSelected)

        // Go error contract checks (urltest group rejection, non-member, missing group, empty selection).
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("Entry", to: "Entries", in: config)) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("latency"), "Unexpected urltest error: \(error)")
        }
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("direct", to: "MainProxy", in: config))
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("Entries", to: "Missing", in: config))
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("", to: "MainProxy", in: config))

        // Persistence through ConfigStore.saveProxyGroup persists selector default in store.content, profile manifest, and connectionContent.
        let suite = "sakamoto-group-default-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubTailscaleKeyStore())
        let profile = TunnelProfile(name: "SelectorFixture", config: config)
        let profileDir = try AppPaths.sharedDirectory().appendingPathComponent("Profiles/\(profile.id)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: profileDir) }

        try store.installProfile(profile)
        try store.saveProxyGroup(
            ProxyGroupEdit(tag: "MainProxy", type: "selector", members: ["Entries", "Landing"], defaultMember: "Entries"),
            expectedProfile: profile.id,
            expectedContent: store.content
        )
        XCTAssertEqual(ProxyGroupEditing.groups(store.content).first { $0.tag == "MainProxy" }?.defaultMember, "Entries")
        XCTAssertEqual(ProxyGroupEditing.groups(try store.connectionContent()).first { $0.tag == "MainProxy" }?.defaultMember, "Entries")

        let persistedData = try Data(contentsOf: profileDir.appendingPathComponent("profile.json"))
        let persistedProfile = try JSONDecoder().decode(TunnelProfile.self, from: persistedData)
        XCTAssertEqual(ProxyGroupEditing.groups(persistedProfile.config).first { $0.tag == "MainProxy" }?.defaultMember, "Entries")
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
        XCTAssertTrue(condition(), "Condition did not succeed before timeout")
    }

    @MainActor
    func testProviderExperimentRunnerSleepFenceBlocksSleepProbes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sakamoto-sleep-fence-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var settings = ExperimentSettings()
        settings.fallbackEnabled = true
        settings.recoverAfter = 1
        settings.fallbacks = ["MainProxy": ["RealityAuto", "OthersAuto"]]
        settings.mode = .auto

        var testedTags: [String] = []
        let commands = ProviderExperimentRunner.RecoveryCommands(
            test: { tag in testedTags.append(tag) },
            select: { _, _ in },
            settle: {},
            advanceClock: {}
        )
        let runner = try ProviderExperimentRunner(
            profileID: UUID().uuidString,
            settings: settings,
            content: #"{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["RealityAuto"]},{"type":"urltest","tag":"RealityAuto","outbounds":["leaf"]},{"type":"direct","tag":"leaf"},{"type":"direct","tag":"direct"}],"route":{"final":"direct","rules":[{"rule_set":["rs-proxy"],"outbound":"MainProxy","action":"route"}]}}"#,
            root: root,
            recoveryCommands: commands
        ) { _ in }

        runner.pauseForSleep()
        XCTAssertTrue(runner.isSleeping)
        XCTAssertFalse(runner.connectionGate.shouldObserve(attachment: 0), "Sleep fence must gate out background connection events")

        runner.availability(true)
        runner.clashMode("rule")
        let fresh = Int64(Date().timeIntervalSince1970) + 10
        runner.updateGroups([
            .init(tag: "MainProxy", selected: "RealityAuto", items: [.init(tag: "RealityAuto", delay: 25, testedAt: fresh)]),
            .init(tag: "RealityAuto", selected: "leaf", items: [.init(tag: "leaf", delay: 25, testedAt: fresh)])
        ])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(testedTags.isEmpty, "Sleeping runner must not dispatch background URLTest probes")

        runner.resumeFromWake()
        XCTAssertFalse(runner.isSleeping)
        XCTAssertTrue(runner.connectionGate.shouldObserve(attachment: 0), "Wake must restore connection gate observation")
        await runner.quiesce()
    }
}
