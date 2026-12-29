import Foundation
import Libbox
import SakamotoKit
import XCTest
@testable import Sakamoto

private final class StubS3KeyStore: TailscaleAuthKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    var hasAuthKey: Bool {
        lock.lock(); defer { lock.unlock() }
        return stored != nil
    }

    func readAuthKey() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func storeAuthKey(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        stored = key
    }

    func deleteAuthKey() throws {
        lock.lock(); defer { lock.unlock() }
        stored = nil
    }
}

@MainActor
private final class NoopS3Tunnel: TunnelControlling {
    func connect(options: TunnelStartOptions) async throws {}
    func disconnect() async throws {}
    func ping() async throws -> TunnelStateSnapshot { TunnelStateSnapshot(serviceState: .stopped) }
    func reload(configContent: String) async throws {}
    nonisolated func observations() -> AsyncStream<TunnelObservation> { AsyncStream { $0.finish() } }
}

private final class FixtureS3URLProtocol: URLProtocol {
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

/// In-memory S3 object bucket that validates settings and bundles through the
/// real Go mobilecore bridge and enforces ETag / include_conf / 3-way merge.
private final class InMemoryS3Bucket: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var remoteBundle: SourceBundle?
    private(set) var etag: String = ""
    private(set) var puts: Int = 0
    private(set) var lastExportedLocal: SourceBundle?

    func seed(bundle: SourceBundle, etag: String) {
        lock.lock(); defer { lock.unlock() }
        self.remoteBundle = bundle
        self.etag = etag
    }

    func makeRequest() -> S3SyncRequesting {
        BucketRequest(bucket: self)
    }

    private final class BucketRequest: S3SyncRequesting, @unchecked Sendable {
        private let bucket: InMemoryS3Bucket
        private let lock = NSLock()
        private var cancelled = false
        private var recordedETag = ""
        private var recordedNames = ""

        init(bucket: InMemoryS3Bucket) { self.bucket = bucket }

        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
        }

        func conflictETag() -> String {
            lock.lock(); defer { lock.unlock() }
            return recordedETag
        }

        func conflictNamesJSON() -> String {
            lock.lock(); defer { lock.unlock() }
            return recordedNames
        }

        func run(_ settings: String, credentials: String, local: String, baseline: String) throws -> String {
            try execute(settings: settings, credentials: credentials, local: local, baseline: baseline, choice: nil, reviewedETag: nil)
        }

        func runWithChoice(_ settings: String, credentials: String, local: String, baseline: String, choice: String, reviewedETag: String) throws -> String {
            guard let parsed = S3ConflictChoice(rawValue: choice), !reviewedETag.isEmpty else {
                throw NSError(domain: "InMemoryS3Bucket", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid S3 conflict resolution choice"])
            }
            return try execute(settings: settings, credentials: credentials, local: local, baseline: baseline, choice: parsed, reviewedETag: reviewedETag)
        }

        private func execute(settings settingsRaw: String, credentials credsRaw: String, local localRaw: String, baseline baselineRaw: String, choice: S3ConflictChoice?, reviewedETag: String?) throws -> String {
            lock.lock()
            let wasCancelled = cancelled
            recordedETag = ""
            recordedNames = ""
            lock.unlock()
            if wasCancelled { throw CancellationError() }

            var err: NSError?
            MobilecoreValidateS3SettingsJSON(settingsRaw, &err)
            if let err { throw err }
            MobilecoreValidateSourceBundleJSON(localRaw, &err)
            if let err { throw err }

            let decodedSettings = try JSONDecoder().decode(S3SyncSettings.self, from: Data(settingsRaw.utf8))
            let creds = try JSONDecoder().decode(S3SyncCredentials.self, from: Data(credsRaw.utf8))
            guard decodedSettings.enabled, !creds.accessKey.isEmpty, !creds.secretKey.isEmpty else {
                throw NSError(domain: "InMemoryS3Bucket", code: 2, userInfo: [NSLocalizedDescriptionKey: "missing S3 settings or credentials"])
            }
            let target = "\(decodedSettings.endpoint)/\(decodedSettings.bucket)/\(decodedSettings.prefix)/sources-v1.json"
            var base: S3Baseline = baselineRaw.isEmpty
                ? S3Baseline(target: target, hashes: [:], mainConf: nil)
                : try JSONDecoder().decode(S3Baseline.self, from: Data(baselineRaw.utf8))
            if !base.target.isEmpty && base.target != target {
                base = S3Baseline(target: target, hashes: [:], mainConf: nil)
            }

            let caller = try JSONDecoder().decode(SourceBundle.self, from: Data(localRaw.utf8))
            return try bucket.process(
                caller: caller,
                confIncluded: decodedSettings.confIncluded,
                base: base,
                target: target,
                choice: choice,
                reviewedETag: reviewedETag,
                recordConflict: { [weak self] etag, names in
                    guard let self else { return }
                    let raw = (try? JSONEncoder().encode(names)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                    self.lock.lock()
                    self.recordedETag = etag
                    self.recordedNames = raw
                    self.lock.unlock()
                }
            )
        }
    }

    private static func sha256Hex(_ text: String) -> String {
        TunnelConfigPreflight.sha256Hex(of: text)
    }

    private static func withConf(_ base: SourceBundle, from source: SourceBundle) -> SourceBundle {
        var out = SourceBundle()
        out.version = base.version
        out.mainConf = source.mainConf
        out.files = base.files.filter { !$0.key.hasPrefix("conf/") }
        for (k, v) in source.files where k.hasPrefix("conf/") { out.files[k] = v }
        return out
    }

    private static func withoutConfBaseline(_ base: S3Baseline) -> S3Baseline {
        S3Baseline(
            target: base.target,
            hashes: base.hashes.filter { !$0.key.hasPrefix("conf/") },
            mainConf: nil
        )
    }

    private func process(
        caller: SourceBundle,
        confIncluded: Bool,
        base initialBase: S3Baseline,
        target: String,
        choice: S3ConflictChoice?,
        reviewedETag: String?,
        recordConflict: (String, [String]) -> Void
    ) throws -> String {
        lock.lock(); defer { lock.unlock() }
        lastExportedLocal = caller
        let exists = remoteBundle != nil
        let remote = remoteBundle ?? SourceBundle()
        let observedETag = exists ? etag : "*"

        var local = caller
        var base = initialBase
        if !confIncluded {
            local = Self.withConf(local, from: remote)
            base = Self.withoutConfBaseline(base)
        }

        func merge(applying activeChoice: S3ConflictChoice?) throws -> (SourceBundle, [String]) {
            var merged = SourceBundle()
            let allNames = Set(local.files.keys).union(remote.files.keys).union(base.hashes.keys).sorted()
            var downloads: [String] = []
            var firstMessage: String?
            var conflicts = Set<String>()
            func fail(_ msg: String, _ items: String...) {
                if firstMessage == nil { firstMessage = msg }
                for item in items where !item.isEmpty { conflicts.insert(item) }
            }

            for name in allNames {
                let l = local.files[name]
                let r = remote.files[name]
                let prev = base.hashes[name]
                let known = prev != nil
                if let l, let r, l == r {
                    merged.files[name] = l
                } else if l == nil && r == nil {
                    if known && activeChoice == nil { fail("sync conflict: source removed: \(name)", name) }
                } else if l == nil, let r {
                    if known {
                        switch activeChoice {
                        case nil: fail("sync conflict: local source removed: \(name)", name)
                        case .useCloud: merged.files[name] = r; downloads.append(name)
                        case .useDevice: break
                        }
                    } else {
                        merged.files[name] = r; downloads.append(name)
                    }
                } else if let l, r == nil {
                    if known {
                        switch activeChoice {
                        case nil: fail("sync conflict: remote source removed: \(name)", name)
                        case .useDevice: merged.files[name] = l
                        case .useCloud: break
                        }
                    } else {
                        merged.files[name] = l
                    }
                } else if let l, let r {
                    if let prev, Self.sha256Hex(l) == prev {
                        merged.files[name] = r; downloads.append(name)
                    } else if let prev, Self.sha256Hex(r) == prev {
                        merged.files[name] = l
                    } else {
                        switch activeChoice {
                        case nil: fail("sync conflict: both copies changed: \(name)", name)
                        case .useCloud: merged.files[name] = r; downloads.append(name)
                        case .useDevice: merged.files[name] = l
                        }
                    }
                }
            }

            let baseMain = base.mainConf ?? ""
            if local.mainConf == remote.mainConf {
                merged.mainConf = local.mainConf
            } else if local.mainConf.isEmpty && baseMain.isEmpty {
                merged.mainConf = remote.mainConf
            } else if remote.mainConf.isEmpty && baseMain.isEmpty {
                merged.mainConf = local.mainConf
            } else if baseMain == local.mainConf {
                merged.mainConf = remote.mainConf
            } else if baseMain == remote.mainConf {
                merged.mainConf = local.mainConf
            } else {
                switch activeChoice {
                case nil:
                    fail("sync conflict: main conf changed on both devices", local.mainConf, remote.mainConf)
                case .useCloud:
                    merged = Self.withConf(merged, from: remote)
                    downloads = downloads.filter { !$0.hasPrefix("conf/") } +
                        remote.files.keys.filter { $0.hasPrefix("conf/") && local.files[$0] != remote.files[$0] }.sorted()
                case .useDevice:
                    merged = Self.withConf(merged, from: local)
                    downloads.removeAll { $0.hasPrefix("conf/") }
                }
            }

            if let firstMessage {
                recordConflict(observedETag, conflicts.sorted())
                throw NSError(domain: "sourcesync", code: 409, userInfo: [NSLocalizedDescriptionKey: firstMessage])
            }
            return (merged, downloads)
        }

        if choice != nil, observedETag != reviewedETag {
            _ = try merge(applying: nil)
            throw NSError(domain: "sourcesync", code: 409, userInfo: [NSLocalizedDescriptionKey: "sync conflict: remote bundle changed during sync; retry"])
        }

        let (merged, downloads) = try merge(applying: choice)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let mergedRaw = String(decoding: try encoder.encode(merged), as: UTF8.self)
        var err: NSError?
        MobilecoreValidateSourceBundleJSON(mergedRaw, &err)
        if let err { throw err }

        let remoteRaw = String(decoding: try encoder.encode(remote), as: UTF8.self)
        var uploaded = false
        if !exists || mergedRaw != remoteRaw {
            puts += 1
            remoteBundle = merged
            etag = "\"v\(puts)\""
            uploaded = true
        }

        var resultBundle = merged
        var resultBaseline = S3Baseline(
            target: target,
            hashes: merged.files.mapValues(Self.sha256Hex),
            mainConf: merged.mainConf.isEmpty ? nil : merged.mainConf
        )
        if !confIncluded {
            resultBundle = Self.withConf(merged, from: caller)
            resultBaseline = Self.withoutConfBaseline(resultBaseline)
        }
        struct Payload: Encodable {
            let bundle: SourceBundle
            let baseline: S3Baseline
            let downloads: [String]
            let uploaded: Bool
        }
        return String(decoding: try encoder.encode(Payload(bundle: resultBundle, baseline: resultBaseline, downloads: downloads, uploaded: uploaded)), as: UTF8.self)
    }
}

@MainActor
final class S3SyncConflictAppTests: XCTestCase {
    private let nodeA = StagedNode(
        rawLink: "trojan://fixture-a@192.0.2.30:443?sni=relay-a.example#Node-A",
        tag: "Node-A",
        type: "trojan",
        server: "192.0.2.30"
    )
    private let nodeB = StagedNode(
        rawLink: "trojan://fixture-b@198.51.100.31:443?sni=relay-b.example#Node-B",
        tag: "Node-B",
        type: "trojan",
        server: "198.51.100.31"
    )

    private func cleanupProfiles(of store: ConfigStore) {
        guard let root = try? AppPaths.sharedDirectory() else { return }
        for profile in store.profiles {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("Profiles/\(profile.id)", isDirectory: true))
            if let rev = profile.ruleRevisionID {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("RuleSnapshots/\(rev)", isDirectory: true))
            }
        }
    }

    private func configureS3(_ model: S3SyncModel, vault: StubS3KeyStore, includeConf: Bool? = nil) throws {
        try vault.storeAuthKey(#"{"access_key":"fixture","secret_key":"fixture","session_token":""}"#)
        model.settings.enabled = true
        model.settings.endpoint = "https://s3.example"
        model.settings.region = "auto"
        model.settings.bucket = "sakamoto-sync"
        model.settings.prefix = "sakamoto"
        model.settings.includeConf = includeConf
        XCTAssertTrue(model.saveSettings(), model.notice)
    }

    private func waitForSync(_ model: S3SyncModel) async throws {
        for _ in 0..<200 {
            if !model.syncing { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for S3SyncModel: \(model.notice)")
    }

    func testMixedConfPrefixesDoNotDoublePrefixOrFabricateRemovalConflict() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-prefix-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        // Step 1: profile starts with an unprefixed local .conf ("macOS.conf") and syncs to S3.
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitImport(ImportedSource(
            displaySource: "macOS.conf",
            content: "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,mac.example,DIRECT\nFINAL,PROXY\n"
        ))
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 0 source files; uploaded changes")
        XCTAssertEqual(bucket.remoteBundle?.mainConf, "conf/macOS.conf")

        // Step 2: user imports a clipboard/staged graph rooted at "conf/imported.conf" with a nested include,
        // while "macOS.conf" remains in sourceBundle.files.
        let importedMain = "[General]\ndns-server = 192.0.2.53\ninclude = nested/leaf.conf\n[Rule]\nFINAL,DIRECT\n"
        let importedLeaf = "[Rule]\nDOMAIN,leaf.example,PROXY\n"
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: [
                "conf/imported.conf": importedMain,
                "conf/nested/leaf.conf": importedLeaf,
            ],
            source: ImportedSource(displaySource: "Clipboard", content: importedMain)
        )
        XCTAssertNotNil(store.sourceBundle.files["macOS.conf"])
        XCTAssertNotNil(store.sourceBundle.files["conf/imported.conf"])

        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 0 source files; uploaded changes")
        XCTAssertTrue(s3.conflictNames.isEmpty)

        let uploaded = try XCTUnwrap(bucket.remoteBundle)
        XCTAssertEqual(uploaded.mainConf, "conf/imported.conf")
        XCTAssertEqual(uploaded.files["conf/imported.conf"], importedMain)
        XCTAssertEqual(uploaded.files["conf/nested/leaf.conf"], importedLeaf)
        XCTAssertNotNil(uploaded.files["conf/macOS.conf"])
        XCTAssertFalse(uploaded.files.keys.contains(where: { $0.hasPrefix("conf/conf/") }), "Found double-prefixed conf keys: \(uploaded.files.keys)")

        // Step 3: immediate follow-up sync must be a clean no-op with 0 extra PUTs.
        let putsAfterSwitch = bucket.puts
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 0 source files")
        XCTAssertEqual(bucket.puts, putsAfterSwitch)
    }

    func testShareRuleConfViaS3DisabledKeepsLocalConfAndPreservesRemoteConf() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-include-conf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()

        let macConf = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,mac-only.example,DIRECT\nFINAL,PROXY\n"
        var remote = SourceBundle()
        remote.mainConf = "conf/macOS.conf"
        remote.files = [
            "conf/macOS.conf": macConf,
            "nodes.txt": nodeA.rawLink + "\n",
        ]
        bucket.seed(bundle: remote, etag: "\"seed-1\"")

        let deviceConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,ios-only.example,PROXY\nFINAL,DIRECT\n"
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitImport(ImportedSource(displaySource: "iOS.conf", content: deviceConf))

        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault, includeConf: false)
        XCTAssertFalse(s3.settings.confIncluded)

        // Reopen S3SyncModel to verify include_conf=false persists cleanly.
        let reopened = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        XCTAssertFalse(reopened.settings.confIncluded)

        // First sync establishes the shared nodes.txt baseline without touching either .conf.
        reopened.syncNow()
        try await waitForSync(reopened)
        XCTAssertEqual(reopened.notice, "Synced 0 source files")
        XCTAssertTrue(reopened.conflictNames.isEmpty)
        XCTAssertEqual(bucket.puts, 0)

        // Adding a node on iPhone uploads nodes.txt while keeping iOS.conf local and conf/macOS.conf in S3.
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA, nodeB]))
        reopened.syncNow()
        try await waitForSync(reopened)
        XCTAssertEqual(reopened.notice, "Synced 0 source files; uploaded changes")
        XCTAssertTrue(reopened.conflictNames.isEmpty)

        // Device keeps iOS.conf; S3 keeps conf/macOS.conf while receiving nodeB.
        XCTAssertEqual(store.sourceBundle.mainConf, "iOS.conf")
        XCTAssertEqual(store.sourceBundle.files["iOS.conf"], deviceConf)
        XCTAssertNil(store.sourceBundle.files["macOS.conf"])
        XCTAssertEqual(bucket.remoteBundle?.mainConf, "conf/macOS.conf")
        XCTAssertEqual(bucket.remoteBundle?.files["conf/macOS.conf"], macConf)
        XCTAssertTrue((bucket.remoteBundle?.files["nodes.txt"] ?? "").contains(nodeB.rawLink))
    }

    func testHTTPSURLImportedConfStaysDeviceLocalInS3AcrossColdRelaunch() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-url-conf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        FixtureS3URLProtocol.responses = [
            "https://rules.example/sr/main.conf": (
                status: 200,
                body: "[General]\ndns-server = 192.0.2.53\ninclude = nested/leaf.conf\n[Rule]\nFINAL,DIRECT\n"
            ),
            "https://rules.example/sr/nested/leaf.conf": (
                status: 200,
                body: "[Rule]\nDOMAIN,url-leaf.example,PROXY\n"
            ),
        ]
        defer { FixtureS3URLProtocol.responses = [:] }

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [FixtureS3URLProtocol.self]

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))

        let configModel = ConfigModel(tunnel: NoopS3Tunnel(), store: store, importConfiguration: urlConfig)
        configModel.beginURLImport("https://rules.example/sr/main.conf")
        let imported = await configModel.importFromURL()
        XCTAssertTrue(imported, configModel.importError ?? "")
        XCTAssertTrue(store.isRemoteConfSource)

        // Simulate cold app relaunch from persisted profile manifest.
        let reloadedStore = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        XCTAssertFalse(reloadedStore.indexNeedsRecovery)
        XCTAssertTrue(reloadedStore.isRemoteConfSource, "HTTPS URL conf provenance must survive cold relaunch")
        XCTAssertEqual(reloadedStore.importedSource?.displaySource, "https://rules.example/…")

        let macConf = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,mac.example,DIRECT\nFINAL,PROXY\n"
        let bucket = InMemoryS3Bucket()
        var remote = SourceBundle()
        remote.mainConf = "conf/macOS.conf"
        remote.files = [
            "conf/macOS.conf": macConf,
            "nodes.txt": nodeA.rawLink + "\n",
            "policy.json": #"[{"match":"*.corp.example","action":"direct"}]"#,
        ]
        bucket.seed(bundle: remote, etag: "\"url-seed-1\"")

        let vault = StubS3KeyStore()
        let s3 = S3SyncModel(store: reloadedStore, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault) // confIncluded defaults to true, yet URL conf must remain importer-managed.

        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 1 source files")
        XCTAssertTrue(s3.conflictNames.isEmpty)
        XCTAssertEqual(bucket.puts, 0, "URL-imported conf must not upload or overwrite remote conf")
        XCTAssertEqual(bucket.remoteBundle?.mainConf, "conf/macOS.conf")
        XCTAssertEqual(reloadedStore.sourceBundle.mainConf, "conf/imported.conf")
        XCTAssertNotNil(reloadedStore.sourceBundle.files["conf/nested/leaf.conf"])
        XCTAssertEqual(reloadedStore.policy.rules.count, 1)

        // Replacing the URL import with a local file import clears remote URL provenance.
        try reloadedStore.commitImport(ImportedSource(
            displaySource: "local.conf",
            content: "[General]\ndns-server = 192.0.2.53\n[Rule]\nFINAL,DIRECT\n"
        ))
        XCTAssertFalse(reloadedStore.isRemoteConfSource)
    }

    func testS3ConflictDetectionStaleGuardsAndResolutionInBothDirections() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-conflict-res-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        let baseConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nFINAL,DIRECT\n"
        let deviceConf1 = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,device-v1.example,PROXY\nFINAL,DIRECT\n"
        let cloudConf1 = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,cloud-v1.example,PROXY\nFINAL,DIRECT\n"
        let cloudConf2 = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,cloud-v2.example,PROXY\nFINAL,DIRECT\n"

        // Establish shared baseline first.
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: ["conf/imported.conf": baseConf],
            source: ImportedSource(displaySource: "Clipboard", content: baseConf)
        )
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(bucket.puts, 1)

        // Both sides edit conf/imported.conf; cloud also adds nodeB (non-conflicting).
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: ["conf/imported.conf": deviceConf1],
            source: ImportedSource(displaySource: "Clipboard", content: deviceConf1)
        )
        var remoteV1 = SourceBundle()
        remoteV1.mainConf = "conf/imported.conf"
        remoteV1.files = [
            "conf/imported.conf": cloudConf1,
            "nodes.txt": nodeA.rawLink + "\n" + nodeB.rawLink + "\n",
        ]
        bucket.seed(bundle: remoteV1, etag: "\"remote-v1\"")

        // Normal pass reports conflict without PUT or local overwrite.
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.conflictNames, ["conf/imported.conf"])
        XCTAssertTrue(s3.notice.contains("sync conflict: both copies changed: conf/imported.conf"), s3.notice)
        XCTAssertEqual(store.sourceBundle.files["conf/imported.conf"], deviceConf1)
        XCTAssertEqual(bucket.remoteBundle?.files["conf/imported.conf"], cloudConf1)

        // Stale local guard: editing local policy after review invalidates the stale choice.
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:local.example", action: "proxy")]))
        let putsBeforeStaleLocal = bucket.puts
        s3.syncNow(conflictChoice: .useDevice)
        try await waitForSync(s3)
        XCTAssertEqual(bucket.puts, putsBeforeStaleLocal, "Stale local choice must not upload")
        XCTAssertEqual(s3.conflictNames, ["conf/imported.conf"])
        XCTAssertTrue(s3.notice.contains("changed since your last review"), s3.notice)

        // Now conflict is freshly reviewed against current local state and "remote-v1".
        // Advance remote ETag to "remote-v2" before applying choice to test stale remote ETag guard.
        var remoteV2 = remoteV1
        remoteV2.files["conf/imported.conf"] = cloudConf2
        bucket.seed(bundle: remoteV2, etag: "\"remote-v2\"")
        s3.syncNow(conflictChoice: .useDevice)
        try await waitForSync(s3)
        XCTAssertEqual(bucket.puts, putsBeforeStaleLocal, "Stale remote ETag must not upload")
        XCTAssertEqual(s3.conflictNames, ["conf/imported.conf"])
        XCTAssertTrue(s3.notice.contains("changed since your last review"), s3.notice)
        XCTAssertEqual(bucket.remoteBundle?.files["conf/imported.conf"], cloudConf2)

        // Fresh review of "remote-v2" is now recorded; resolve with .useDevice.
        s3.syncNow(conflictChoice: .useDevice)
        try await waitForSync(s3)
        XCTAssertTrue(s3.conflictNames.isEmpty)
        XCTAssertEqual(s3.notice, "Synced 1 source files; uploaded changes")
        XCTAssertEqual(bucket.remoteBundle?.files["conf/imported.conf"], deviceConf1)
        XCTAssertEqual(store.nodesSources.nodes.count, 2, "Non-conflicting remote nodes.txt update must be preserved")

        // Second conflict: resolve in the opposite direction (.useCloud).
        let deviceConf2 = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,device-v2.example,PROXY\nFINAL,DIRECT\n"
        let cloudConf3 = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,cloud-v3.example,PROXY\nFINAL,DIRECT\n"
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: ["conf/imported.conf": deviceConf2],
            source: ImportedSource(displaySource: "Clipboard", content: deviceConf2)
        )
        var remoteV3 = try XCTUnwrap(bucket.remoteBundle)
        remoteV3.files["conf/imported.conf"] = cloudConf3
        bucket.seed(bundle: remoteV3, etag: "\"remote-v3\"")

        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.conflictNames, ["conf/imported.conf"])

        let putsBeforeUseCloud = bucket.puts
        s3.syncNow(conflictChoice: .useCloud)
        try await waitForSync(s3)
        XCTAssertTrue(s3.conflictNames.isEmpty)
        XCTAssertEqual(s3.notice, "Synced 1 source files")
        XCTAssertEqual(bucket.puts, putsBeforeUseCloud)
        XCTAssertEqual(store.sourceBundle.files["conf/imported.conf"], cloudConf3)
        XCTAssertEqual(store.selectedProfile?.sourcesChanged, true)

        // Follow-up sync is completely up to date.
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 0 source files")
        XCTAssertTrue(s3.conflictNames.isEmpty)
    }
}
