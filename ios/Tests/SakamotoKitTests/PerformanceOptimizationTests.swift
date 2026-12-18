import Combine
import Foundation
import XCTest
@testable import SakamotoKit

final class PerformanceOptimizationTests: XCTestCase {
    // MARK: - P0-1: Preflight receipt & duplicate LibboxCheckConfig skip

    func testPreflightSkipRequiresLiveReloadAndExactSHA256Match() throws {
        let config = #"{"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}"#
        let digest = TunnelConfigPreflight.sha256Hex(of: config)
        XCTAssertEqual(digest.count, 64)

        let stamped = TunnelStartOptions(
            configContent: config,
            profileID: UUID().uuidString,
            routeSourceVersion: 1,
            validatedConfigSHA256: digest
        )

        // Exact match during live reload skips redundant in-extension check.
        XCTAssertTrue(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: config,
            options: stamped,
            isLiveReload: true
        ))

        // Cold start (no running BoxService) must always validate.
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: config,
            options: stamped,
            isLiveReload: false
        ))

        // Missing or empty digest must always validate.
        let missing = TunnelStartOptions(configContent: config, profileID: stamped.profileID, routeSourceVersion: 1)
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: config,
            options: missing,
            isLiveReload: true
        ))
        let empty = TunnelStartOptions(
            configContent: config,
            profileID: stamped.profileID,
            routeSourceVersion: 1,
            validatedConfigSHA256: ""
        )
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: config,
            options: empty,
            isLiveReload: true
        ))

        // Tampered, recovery-rewritten, or experiment-rewritten bytes fail exact digest match.
        let rewritten = #"{"log":{"level":"info"},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}"#
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: rewritten,
            options: stamped,
            isLiveReload: true
        ))
        let whitespaceTampered = config + " "
        XCTAssertFalse(TunnelConfigPreflight.canSkipInExtensionCheck(
            content: whitespaceTampered,
            options: stamped,
            isLiveReload: true
        ))
    }

    func testTunnelStartOptionsPreservesValidatedConfigSHA256AcrossTransportsAndReceipts() throws {
        let config = #"{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}"#
        let digest = TunnelConfigPreflight.sha256Hex(of: config)
        let options = TunnelStartOptions(
            configContent: config,
            profileID: UUID().uuidString,
            experimentJSON: #"{"mode":"off"}"#,
            forceTailscaleDERP: false,
            routeSourceVersion: 1,
            validatedConfigSHA256: digest
        )

        // Codable (TunnelRequest.reloadProfile / ProviderProfileStore)
        let encoded = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(TunnelStartOptions.self, from: encoded)
        XCTAssertEqual(decoded.validatedConfigSHA256, digest)

        // providerConfiguration dictionary
        let fromProviderConfig = TunnelStartOptions(providerConfiguration: options.providerConfiguration)
        XCTAssertEqual(fromProviderConfig?.validatedConfigSHA256, digest)

        // startTunnelOptions dictionary
        let fromStartOptions = TunnelStartOptions(startTunnelOptions: options.startTunnelOptions)
        XCTAssertEqual(fromStartOptions?.validatedConfigSHA256, digest)

        // TunnelConfigurationReceipt ignores preflight receipt differences for identical config semantics.
        let unstamped = TunnelStartOptions(
            configContent: config,
            profileID: options.profileID,
            experimentJSON: options.experimentJSON,
            forceTailscaleDERP: options.forceTailscaleDERP,
            routeSourceVersion: 1,
            validatedConfigSHA256: nil
        )
        let receipt = try TunnelConfigurationReceipt(options: options)
        XCTAssertTrue(receipt.matches(unstamped))
    }

    // MARK: - P0-4: Narrow HomeModel store observation projection

    func testHomeStoreObservationEmitsOnlyOnHomeRelevantChanges() {
        final class FakeStore: ObservableObject {
            @Published var profiles: [TunnelProfile] = []
            @Published var selectedProfileID: String?
            @Published var applying = false
            @Published var generating = false
            @Published var content = ""
            @Published var configState: ConfigState = .clean
            @Published var profileError: String?
            @Published var lastAction: String?
            @Published var policy = PolicyBook()
            @Published var nodesSources = NodesSourcesBook()
        }

        let store = FakeStore()
        var emissions: [HomeStoreProjection] = []
        let cancellable = HomeStoreObservation.changes(
            profiles: store.$profiles,
            selectedProfileID: store.$selectedProfileID,
            applying: store.$applying,
            generating: store.$generating,
            content: store.$content,
            configState: store.$configState,
            profileError: store.$profileError
        )
        .sink { emissions.append($0) }
        defer { cancellable.cancel() }

        XCTAssertTrue(emissions.isEmpty, "Initial subscription must not emit a spurious change")

        // Irrelevant mutations when no profile/content is active
        store.lastAction = "Saved nodes"
        store.policy = store.policy.adding(StagedPolicyRule(match: "api.example", action: "proxy"))
        store.nodesSources = store.nodesSources.adding(node: StagedNode(
            rawLink: "socks://192.0.2.1:1080#Test",
            tag: "Test",
            type: "socks",
            server: "192.0.2.1"
        ))
        store.generating = true
        store.generating = false
        store.applying = true
        store.applying = false
        XCTAssertTrue(emissions.isEmpty, "Irrelevant mutations must not emit Home changes")

        // Install & select a profile with non-empty content
        let profile = TunnelProfile(id: UUID().uuidString, name: "Primary", config: #"{"route":{"final":"direct"}}"#)
        let secondary = TunnelProfile(id: UUID().uuidString, name: "Secondary", config: #"{"route":{"final":"proxy"}}"#)
        store.profiles = [profile, secondary]
        store.selectedProfileID = profile.id
        store.content = profile.config
        XCTAssertEqual(emissions.count, 1)
        XCTAssertEqual(emissions.last, HomeStoreProjection(
            profileError: nil,
            hasPendingConfigChange: false,
            canConnect: true,
            sourcesChanged: false,
            hasContent: true
        ))

        emissions.removeAll()

        // Non-empty content text edits and unselected profile edits do not alter HomeView state
        store.content = #"{"route":{"final":"MainProxy"}}"#
        store.profiles[1].sourcesChanged = true
        store.profiles[0].pendingApply = false
        store.lastAction = "Edited config"
        XCTAssertTrue(emissions.isEmpty)

        // Generating while connectable flips canConnect -> false -> true (2 emissions)
        store.generating = true
        XCTAssertEqual(emissions.last?.canConnect, false)
        store.generating = false
        XCTAssertEqual(emissions.last?.canConnect, true)
        XCTAssertEqual(emissions.count, 2)

        emissions.removeAll()

        // configState .clean -> .needsRegenerate emits once; .needsRegenerate -> .needsReconnect does not re-emit
        store.configState = .needsRegenerate
        XCTAssertEqual(emissions.count, 1)
        XCTAssertEqual(emissions.last?.hasPendingConfigChange, true)
        store.configState = .needsReconnect
        XCTAssertEqual(emissions.count, 1)

        // Selected profile sourcesChanged flips false -> true
        store.profiles[0].sourcesChanged = true
        XCTAssertEqual(emissions.count, 2)
        XCTAssertEqual(emissions.last?.sourcesChanged, true)

        // profileError flips nil -> error -> nil
        store.profileError = "Configuration error"
        XCTAssertEqual(emissions.count, 3)
        XCTAssertEqual(emissions.last?.profileError, "Configuration error")
        store.profileError = nil
        XCTAssertEqual(emissions.count, 4)
        XCTAssertNil(emissions.last?.profileError)
    }

    // MARK: - P0-5: Connection batch coalescing

    func testConnectionStreamCoalescerFoldsBurstsAndGuardsEpochs() {
        func makeRecord(id: String, createdAt: Int64, closed: Bool = false, closedAt: Int64 = 0, down: Int64 = 0) -> ConnectionRecord {
            ConnectionRecord(
                id: id,
                network: "tcp",
                source: "127.0.0.1:50000",
                destination: "192.0.2.1:443",
                domain: "api.example",
                outbound: "MainProxy",
                chain: ["MainProxy"],
                rule: "domain:api.example",
                createdAt: createdAt,
                closedAt: closedAt,
                uplinkTotal: 100,
                downlinkTotal: down,
                closed: closed
            )
        }

        var coalescer = ConnectionStreamCoalescer()

        // Empty non-reset batch is a no-op
        XCTAssertEqual(coalescer.apply([], reset: false), .none)

        // Reset batch publishes immediately
        let initial = ConnectionEvent(kind: .new, id: "c1", record: makeRecord(id: "c1", createdAt: 10, down: 50), uplinkDelta: 0, downlinkDelta: 0, closedAt: 0)
        guard case .publishNow(let initialRecords) = coalescer.apply([initial], reset: true) else {
            return XCTFail("Expected immediate publish on reset")
        }
        XCTAssertEqual(initialRecords.map(\.id), ["c1"])

        // Burst of incremental batches schedules only one flush
        let addSecond = ConnectionEvent(kind: .new, id: "c2", record: makeRecord(id: "c2", createdAt: 20, down: 10), uplinkDelta: 0, downlinkDelta: 0, closedAt: 0)
        guard case .scheduleFlush(let epoch1) = coalescer.apply([addSecond], reset: false) else {
            return XCTFail("Expected first incremental batch to schedule flush")
        }

        let updateSecond = ConnectionEvent(kind: .update, id: "c2", record: nil, uplinkDelta: 25, downlinkDelta: 90, closedAt: 0)
        let closeFirst = ConnectionEvent(kind: .closed, id: "c1", record: nil, uplinkDelta: 0, downlinkDelta: 40, closedAt: 30)
        XCTAssertEqual(coalescer.apply([updateSecond], reset: false), .coalesced)
        XCTAssertEqual(coalescer.apply([closeFirst], reset: false), .coalesced)

        // Deltas folded into table immediately even before flush
        XCTAssertEqual(coalescer.record(id: "c2")?.downlinkTotal, 100)
        XCTAssertEqual(coalescer.record(id: "c1")?.closed, true)
        XCTAssertEqual(coalescer.record(id: "c1")?.downlinkTotal, 90)

        // Wrong epoch cannot flush
        XCTAssertNil(coalescer.flush(epoch: epoch1 &+ 99))

        // Valid epoch flushes sorted records once
        let flushed = coalescer.flush(epoch: epoch1)
        XCTAssertEqual(flushed?.map(\.id), ["c2", "c1"])
        XCTAssertNil(coalescer.flush(epoch: epoch1), "Second flush for same epoch must be ignored")

        // Next batch after flush starts a new epoch
        let addThird = ConnectionEvent(kind: .new, id: "c3", record: makeRecord(id: "c3", createdAt: 40), uplinkDelta: 0, downlinkDelta: 0, closedAt: 0)
        guard case .scheduleFlush(let epoch2) = coalescer.apply([addThird], reset: false) else {
            return XCTFail("Expected new flush schedule after prior window completed")
        }
        XCTAssertNotEqual(epoch2, epoch1)

        // Explicit removal publishes immediately and invalidates pending epoch2
        let afterRemove = coalescer.remove(id: "c2")
        XCTAssertEqual(afterRemove.map(\.id), ["c3", "c1"])
        XCTAssertNil(coalescer.flush(epoch: epoch2))

        // Schedule again and cancel via reset() (simulating setDataVisible(false))
        let updateThird = ConnectionEvent(kind: .update, id: "c3", record: nil, uplinkDelta: 1, downlinkDelta: 2, closedAt: 0)
        guard case .scheduleFlush(let epoch3) = coalescer.apply([updateThird], reset: false) else {
            return XCTFail("Expected flush schedule before visibility reset")
        }
        XCTAssertEqual(coalescer.reset(), [])
        XCTAssertNil(coalescer.flush(epoch: epoch3))
        XCTAssertEqual(coalescer.count, 0)
    }

    // MARK: - P1-9: Fast pre-iteration gate for extension connection events

    func testExperimentConnectionGateRejectsBusyEditsPendingPressureAndDisabledLearning() throws {
        let suite = "sakamoto-test-gate-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profileID = UUID().uuidString
        let pauseKey = "sakamoto.experiment.pause." + profileID

        // Disabled learning never observes connection events
        let disabledGate = ExperimentConnectionGate(learningEnabled: false, profileID: profileID, defaults: defaults)
        disabledGate.update(attachment: 1, connected: true, busy: false, memoryPressure: false, stopped: false)
        XCTAssertFalse(disabledGate.shouldObserve(attachment: 1))

        let gate = ExperimentConnectionGate(learningEnabled: true, profileID: profileID, defaults: defaults)
        XCTAssertFalse(gate.shouldObserve(attachment: 1), "Disconnected/unattached gate must reject")

        gate.update(attachment: 1, connected: true, busy: false, memoryPressure: false, stopped: false)
        XCTAssertTrue(gate.shouldObserve(attachment: 1))
        XCTAssertFalse(gate.shouldObserve(attachment: 2), "Stale or mismatched attachment must reject")

        // Busy rejects
        gate.update(busy: true)
        XCTAssertFalse(gate.shouldObserve(attachment: 1))
        gate.update(busy: false)
        XCTAssertTrue(gate.shouldObserve(attachment: 1))

        // Edits pending in shared UserDefaults rejects
        defaults.set(true, forKey: pauseKey)
        XCTAssertFalse(gate.shouldObserve(attachment: 1))
        defaults.set(false, forKey: pauseKey)
        XCTAssertTrue(gate.shouldObserve(attachment: 1))

        // Memory pressure rejects
        gate.update(memoryPressure: true)
        XCTAssertFalse(gate.shouldObserve(attachment: 1))
        gate.update(memoryPressure: false)
        XCTAssertTrue(gate.shouldObserve(attachment: 1))

        // Stale handler disconnected() cannot clear current attachment's connected flag
        gate.update(attachment: 2, connected: false)
        gate.setConnected(true, forAttachment: 2)
        XCTAssertTrue(gate.shouldObserve(attachment: 2))
        gate.setConnected(false, forAttachment: 1)
        XCTAssertTrue(gate.shouldObserve(attachment: 2))

        // Stopped rejects
        gate.update(stopped: true)
        XCTAssertFalse(gate.shouldObserve(attachment: 2))
    }

    // MARK: - P2-10: ConfigEditBridge contract & pure-Foundation fallbacks

    func testConfigEditBridgeRegistersOverridesAndAppliesSelectorSelection() throws {
        defer { ConfigEditBridge.reset() }
        ConfigEditBridge.reset()
        XCTAssertFalse(ConfigEditBridge.isRegistered)

        let base = """
        {
          "log": {"level": "warn"},
          "outbounds": [
            {"type": "selector", "tag": "MainProxy", "outbounds": ["Entries", "Landing"], "default": "Landing"},
            {"type": "urltest", "tag": "Entries", "outbounds": ["Entry", "Landing"]},
            {"type": "vless", "tag": "Entry", "server": "192.0.2.1", "server_port": 18001},
            {"type": "vless", "tag": "Landing", "server": "192.0.2.2", "server_port": 18002},
            {"type": "direct", "tag": "direct"}
          ],
          "route": {"final": "MainProxy"}
        }
        """

        // Pure-Foundation fallback handles selector default selection & failures when bridge is unregistered.
        let selected = try ProxyGroupEditing.applyingSelection("Entries", to: "MainProxy", in: base)
        XCTAssertEqual(ProxyGroupEditing.groups(selected).first { $0.tag == "MainProxy" }?.defaultMember, "Entries")
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("Entry", to: "Entries", in: base))
        XCTAssertThrowsError(try ProxyGroupEditing.applyingSelection("Missing", to: "MainProxy", in: base))

        // Registering an override routes chain, node link, and selector persistence through ConfigEditBridge.
        final class CallTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var values = Set<String>()
            func record(_ name: String) {
                lock.lock(); values.insert(name); lock.unlock()
            }
            func reset() {
                lock.lock(); values.removeAll(); lock.unlock()
            }
            func snapshot() -> Set<String> {
                lock.lock(); defer { lock.unlock() }
                return values
            }
        }
        let tracker = CallTracker()

        ConfigEditBridge.register(
            ConfigEditBridge.Handlers(
                importedProxyChain: { _ in
                    tracker.record("importedProxyChain")
                    return ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Landing")
                },
                unchainConfig: { cfg in
                    tracker.record("unchainConfig")
                    return cfg
                },
                applyProxyChain: { cfg, _, _ in
                    tracker.record("applyProxyChain")
                    return cfg
                },
                inspectNodeLink: { _ in
                    tracker.record("inspectNodeLink")
                    return NodeLinkEditing.Endpoint(remark: "BridgeNode", server: "198.51.100.1", port: nil)
                },
                updateNodeLink: { raw, _, _, _ in
                    tracker.record("updateNodeLink")
                    return raw
                },
                applyGroupSelection: { _, groupTag, selectedTag in
                    tracker.record("applyGroupSelection")
                    return #"{"outbounds":[{"type":"selector","tag":"\#(groupTag)","outbounds":["Entry","Landing"],"default":"\#(selectedTag)"}]}"#
                }
            )
        )
        XCTAssertTrue(ConfigEditBridge.isRegistered)

        XCTAssertEqual(ProxyChainSettings.importedChain(in: base), ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Landing"))
        _ = try ProxyChainSettings.unchainedImportedConfig(base)
        _ = try ProxyChainSettings(enabled: true, upstream: "MainProxy", exit: "Landing").applying(to: base)
        XCTAssertEqual(try NodeLinkEditing.endpoint("hy2://pass@198.51.100.1:443?mport=1000-2000#Old"), NodeLinkEditing.Endpoint(remark: "BridgeNode", server: "198.51.100.1", port: nil))
        _ = try NodeLinkEditing.updating("hy2://pass@198.51.100.1:443?mport=1000-2000#Old", remark: "New", server: "198.51.100.2", port: nil)
        let bridgeSelected = try ProxyGroupEditing.applying([
            ProxyGroupEdit(tag: "MainProxy", type: "selector", members: ["Entry", "Landing"], defaultMember: "Landing")
        ], to: base)
        XCTAssertEqual(ProxyGroupEditing.groups(bridgeSelected).first { $0.tag == "MainProxy" }?.defaultMember, "Landing")
        XCTAssertEqual(tracker.snapshot(), [
            "importedProxyChain",
            "unchainConfig",
            "applyProxyChain",
            "inspectNodeLink",
            "updateNodeLink",
            "applyGroupSelection",
        ])

        // Disabled chain must NOT invoke applyProxyChain and keeps base intact.
        tracker.reset()
        XCTAssertEqual(try ProxyChainSettings(enabled: false, exit: "Landing").applying(to: base), base)
        XCTAssertFalse(tracker.snapshot().contains("applyProxyChain"))

        ConfigEditBridge.reset()
        XCTAssertFalse(ConfigEditBridge.isRegistered)
    }
}
