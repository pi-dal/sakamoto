import Foundation
import Libbox
import SakamotoKit
import XCTest
@testable import Sakamoto

private final class StubConfKeyStore: TailscaleAuthKeyStoring, @unchecked Sendable {
    var hasAuthKey: Bool { false }
    func readAuthKey() throws -> String? { nil }
    func storeAuthKey(_ key: String) throws {}
    func deleteAuthKey() throws {}
}

@MainActor
private final class RecordingApplyTunnel: TunnelControlling {
    var appliedConfigs: [String] = []
    func connect(options: TunnelStartOptions) async throws {
        appliedConfigs.append(options.configContent)
    }
    func disconnect() async throws {}
    func ping() async throws -> TunnelStateSnapshot { TunnelStateSnapshot(serviceState: .stopped) }
    func reload(configContent: String) async throws {
        appliedConfigs.append(configContent)
    }
    nonisolated func observations() -> AsyncStream<TunnelObservation> { AsyncStream { $0.finish() } }
}

private final class FixtureHTTPSConfURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let entry = Self.responses[url.absoluteString] ?? (status: 404, body: "not found")
        let response = HTTPURLResponse(
            url: url,
            statusCode: entry.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; charset=utf-8"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(entry.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class ConfIncludeValidationAppTests: XCTestCase {
    private func fixtureNode() -> StagedNode {
        StagedNode(
            rawLink: "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved",
            tag: "Approved",
            type: "trojan",
            server: "192.0.2.30"
        )
    }

    private func cleanupProfiles(of store: ConfigStore) {
        guard let root = try? AppPaths.sharedDirectory() else { return }
        for profile in store.profiles {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("Profiles/\(profile.id)", isDirectory: true))
            if let rev = profile.ruleRevisionID {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("RuleSnapshots/\(rev)", isDirectory: true))
            }
        }
    }

    func testCommitImportRejectsMissingLocalIncludeAndPreservesColdLaunch() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-conf-import-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        defer { cleanupProfiles(of: store) }

        try store.commitNodesSources(NodesSourcesBook(nodes: [fixtureNode()]))
        try store.commitImport(ImportedSource(
            displaySource: "base.conf",
            content: "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,base.example,PROXY\nFINAL,DIRECT\n"
        ))

        XCTAssertThrowsError(
            try store.commitImport(ImportedSource(
                displaySource: "broken.conf",
                content: "[General]\ninclude = missing.conf\n[Rule]\nFINAL,DIRECT\n"
            )),
            "commitImport must reject a local .conf whose relative include is missing from sourceBundle"
        )
        XCTAssertEqual(store.sourceBundle.mainConf, "base.conf")
        XCTAssertNil(store.sourceBundle.files["broken.conf"])

        // Cold-launching ConfigStore from the persisted defaults must stay healthy.
        let reloaded = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        XCTAssertFalse(reloaded.indexNeedsRecovery, "Rejected import must not leave profile manifest in recovery state on cold launch")
        XCTAssertEqual(reloaded.sourceBundle.mainConf, "base.conf")

        // Importing the child include first and then the parent conf must succeed and generate cleanly.
        try store.commitImport(ImportedSource(
            displaySource: "child.conf",
            content: "[Rule]\nDOMAIN,child.example,PROXY\n"
        ))
        try store.commitImport(ImportedSource(
            displaySource: "parent.conf",
            content: "[General]\ndns-server = 192.0.2.53\ninclude = child.conf\n[Rule]\nFINAL,DIRECT\n"
        ))
        XCTAssertEqual(store.sourceBundle.mainConf, "parent.conf")

        let reloadedWithGraph = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        XCTAssertFalse(reloadedWithGraph.indexNeedsRecovery)
        try await store.generateFromSources()
        XCTAssertFalse(store.content.isEmpty)
    }

    func testImportFromURLResolvesRelativeConfIncludesAndAppliesCleanly() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-url-conf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        FixtureHTTPSConfURLProtocol.responses = [
            "https://rules.example/sr/main.conf": (
                status: 200,
                body: "[General]\ndns-server = 192.0.2.53\ninclude = nested/site.conf\n[Rule]\nFINAL,DIRECT\n"
            ),
            "https://rules.example/sr/nested/site.conf": (
                status: 200,
                body: "[General]\ninclude = leaf.conf\n[Rule]\nDOMAIN,site.example,PROXY\n"
            ),
            "https://rules.example/sr/nested/leaf.conf": (
                status: 200,
                body: "[Rule]\nDOMAIN,leaf.example,DIRECT\n"
            ),
            "https://rules.example/sr/broken.conf": (
                status: 200,
                body: "[General]\ninclude = missing-404.conf\n[Rule]\nFINAL,DIRECT\n"
            ),
        ]
        defer { FixtureHTTPSConfURLProtocol.responses = [:] }

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [FixtureHTTPSConfURLProtocol.self]

        let tunnel = RecordingApplyTunnel()
        let store = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        defer { cleanupProfiles(of: store) }
        try store.commitNodesSources(NodesSourcesBook(nodes: [fixtureNode()]))

        let model = ConfigModel(tunnel: tunnel, store: store, importConfiguration: urlConfig)
        model.beginURLImport("https://rules.example/sr/main.conf")
        let imported = await model.importFromURL()
        XCTAssertTrue(imported, "Expected URL import with relative conf includes to succeed, got error: \(model.importError ?? "nil")")
        XCTAssertNil(model.importError)
        XCTAssertEqual(store.sourceBundle.mainConf, "conf/imported.conf")
        XCTAssertNotNil(store.sourceBundle.files["conf/nested/site.conf"])
        XCTAssertNotNil(store.sourceBundle.files["conf/nested/leaf.conf"])

        await model.regenerateAndApply()
        XCTAssertEqual(store.lastAction, "applied to the running provider")
        XCTAssertEqual(tunnel.appliedConfigs.count, 1)

        // Failed relative include fetch must fail at import time and keep the working conf graph intact.
        model.beginURLImport("https://rules.example/sr/broken.conf")
        let brokenImported = await model.importFromURL()
        XCTAssertFalse(brokenImported)
        XCTAssertNotNil(model.importError)
        XCTAssertEqual(store.sourceBundle.mainConf, "conf/imported.conf")
        XCTAssertNotNil(store.sourceBundle.files["conf/nested/site.conf"])

        let reloaded = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        XCTAssertFalse(reloaded.indexNeedsRecovery)
    }

    func testApplyChangesIgnoresUnselectedDraftConfWithMissingInclude() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-draft-conf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let tunnel = RecordingApplyTunnel()
        let store = ConfigStore(persistence: defaults, keyStore: StubConfKeyStore())
        defer { cleanupProfiles(of: store) }

        var bundle = SourceBundle()
        bundle.mainConf = "main.conf"
        bundle.files = [
            "main.conf": "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,active.example,PROXY\nFINAL,DIRECT\n",
            "draft.conf": "[General]\ninclude = absent-draft.conf\n[Rule]\nFINAL,PROXY\n",
            "nodes.txt": fixtureNode().rawLink + "\n",
        ]
        try store.adoptSourceBundle(bundle)
        await store.regenerateAndApply(tunnel: tunnel)
        XCTAssertEqual(store.lastAction, "applied to the running provider")
        XCTAssertEqual(tunnel.appliedConfigs.count, 1)
        XCTAssertEqual(store.sourceBundle.files["draft.conf"], bundle.files["draft.conf"])
    }
}
