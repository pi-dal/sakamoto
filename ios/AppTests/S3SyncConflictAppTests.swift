import Foundation
import Libbox
import SakamotoKit
import SwiftUI
import UIKit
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
        private var recordedSnapshot = ""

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

        func conflictSnapshotJSON() -> String {
            lock.lock(); defer { lock.unlock() }
            return recordedSnapshot
        }

        func run(_ settings: String, credentials: String, local: String, baseline: String) throws -> String {
            try execute(settings: settings, credentials: credentials, local: local, baseline: baseline, resolution: nil, reviewedETag: nil)
        }

        func runWithChoice(_ settings: String, credentials: String, local: String, baseline: String, choice: String, reviewedETag: String) throws -> String {
            guard let parsed = S3ConflictChoice(rawValue: choice), !reviewedETag.isEmpty else {
                throw NSError(domain: "InMemoryS3Bucket", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid S3 conflict resolution choice"])
            }
            return try execute(settings: settings, credentials: credentials, local: local, baseline: baseline, resolution: S3ResolutionPayload(choice: parsed), reviewedETag: reviewedETag)
        }

        func runWithResolution(_ settings: String, credentials: String, local: String, baseline: String, resolutionJSON: String, reviewedETag: String) throws -> String {
            guard !reviewedETag.isEmpty,
                  let payload = try? JSONDecoder().decode(S3ResolutionPayload.self, from: Data(resolutionJSON.utf8)),
                  (payload.choice != nil || !payload.files.isEmpty || !(payload.mainConf ?? "").isEmpty) else {
                throw NSError(domain: "InMemoryS3Bucket", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid S3 conflict resolution request"])
            }
            return try execute(settings: settings, credentials: credentials, local: local, baseline: baseline, resolution: payload, reviewedETag: reviewedETag)
        }

        private func execute(settings settingsRaw: String, credentials credsRaw: String, local localRaw: String, baseline baselineRaw: String, resolution: S3ResolutionPayload?, reviewedETag: String?) throws -> String {
            lock.lock()
            let wasCancelled = cancelled
            recordedETag = ""
            recordedNames = ""
            recordedSnapshot = ""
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
                resolution: resolution,
                reviewedETag: reviewedETag,
                recordConflict: { [weak self] etag, names, snapshot in
                    guard let self else { return }
                    let raw = (try? JSONEncoder().encode(names)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                    let snapRaw = (try? JSONEncoder().encode(snapshot)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    self.lock.lock()
                    self.recordedETag = etag
                    self.recordedNames = raw
                    self.recordedSnapshot = snapRaw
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
        resolution: S3ResolutionPayload?,
        reviewedETag: String?,
        recordConflict: (String, [String], S3ConflictSnapshotPayload) -> Void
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

        func merge(applying activeRes: S3ResolutionPayload?) throws -> (SourceBundle, [String]) {
            var merged = SourceBundle()
            let allNames = Set(local.files.keys)
                .union(remote.files.keys)
                .union(base.hashes.keys)
                .union(activeRes?.files.keys.map { $0 } ?? [])
                .sorted()
            var downloadSet = Set<String>()
            var customResolved = Set<String>()
            var firstMessage: String?
            var conflicts = Set<String>()
            var mainConflictEntry: S3ConflictSnapshotPayload.MainEntry?
            func fail(_ msg: String, _ items: String...) {
                if firstMessage == nil { firstMessage = msg }
                for item in items where !item.isEmpty { conflicts.insert(item) }
            }
            func resolveFor(_ name: String) -> S3FileResolution? {
                if let explicit = activeRes?.files[name] { return explicit }
                switch activeRes?.choice {
                case .useDevice: return S3FileResolution(action: .useDevice)
                case .useCloud: return S3FileResolution(action: .useCloud)
                case nil: return nil
                }
            }
            func applyDecision(_ name: String, _ l: String?, _ r: String?, _ fr: S3FileResolution) {
                switch fr.action {
                case .useDevice:
                    if let l { merged.files[name] = l }
                case .useCloud:
                    if let r {
                        merged.files[name] = r
                        if l != r { downloadSet.insert(name) }
                    } else if l != nil, !(activeRes?.files.isEmpty ?? true) {
                        downloadSet.insert(name)
                    }
                case .custom:
                    merged.files[name] = fr.content ?? ""
                    customResolved.insert(name)
                case .delete:
                    if l != nil { downloadSet.insert(name) }
                }
            }

            for name in allNames {
                let l = local.files[name]
                let r = remote.files[name]
                let prev = base.hashes[name]
                let known = prev != nil
                if let explicit = activeRes?.files[name] {
                    applyDecision(name, l, r, explicit)
                    continue
                }
                if let l, let r, l == r {
                    merged.files[name] = l
                } else if l == nil && r == nil {
                    if known {
                        if let fr = resolveFor(name) { applyDecision(name, l, r, fr) }
                        else { fail("sync conflict: source removed: \(name)", name) }
                    }
                } else if l == nil, let r {
                    if known {
                        if let fr = resolveFor(name) { applyDecision(name, l, r, fr) }
                        else { fail("sync conflict: local source removed: \(name)", name) }
                    } else {
                        merged.files[name] = r; downloadSet.insert(name)
                    }
                } else if let l, r == nil {
                    if known {
                        if let fr = resolveFor(name) { applyDecision(name, l, r, fr) }
                        else { fail("sync conflict: remote source removed: \(name)", name) }
                    } else {
                        merged.files[name] = l
                    }
                } else if let l, let r {
                    if let prev, Self.sha256Hex(l) == prev {
                        merged.files[name] = r; downloadSet.insert(name)
                    } else if let prev, Self.sha256Hex(r) == prev {
                        merged.files[name] = l
                    } else {
                        if let fr = resolveFor(name) { applyDecision(name, l, r, fr) }
                        else { fail("sync conflict: both copies changed: \(name)", name) }
                    }
                }
            }

            var downloads = downloadSet.sorted()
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
            } else if let selectedMain = activeRes?.mainConf, !selectedMain.isEmpty {
                merged.mainConf = selectedMain
            } else if activeRes?.choice == .useCloud && (activeRes?.files.isEmpty ?? true) {
                merged = Self.withConf(merged, from: remote)
                downloads = downloads.filter { !$0.hasPrefix("conf/") } +
                    remote.files.keys.filter { $0.hasPrefix("conf/") && local.files[$0] != remote.files[$0] }.sorted()
            } else if activeRes?.choice == .useDevice && (activeRes?.files.isEmpty ?? true) {
                merged = Self.withConf(merged, from: local)
                downloads.removeAll { $0.hasPrefix("conf/") }
            } else if activeRes?.choice == .useCloud {
                merged.mainConf = remote.mainConf
            } else if activeRes?.choice == .useDevice {
                merged.mainConf = local.mainConf
            } else {
                mainConflictEntry = S3ConflictSnapshotPayload.MainEntry(local: local.mainConf, remote: remote.mainConf)
                fail("sync conflict: main conf changed on both devices", local.mainConf, remote.mainConf)
            }

            if let firstMessage {
                let sortedConflicts = conflicts.sorted()
                let entries = sortedConflicts.map { item in
                    S3ConflictSnapshotPayload.FileEntry(
                        name: item,
                        local: local.files[item],
                        hasLocal: local.files[item] != nil,
                        remote: remote.files[item],
                        hasRemote: remote.files[item] != nil
                    )
                }
                let snap = S3ConflictSnapshotPayload(etag: observedETag, files: entries, mainConf: mainConflictEntry)
                recordConflict(observedETag, sortedConflicts, snap)
                throw NSError(domain: "sourcesync", code: 409, userInfo: [NSLocalizedDescriptionKey: firstMessage])
            }
            for customName in customResolved where merged.files[customName] != local.files[customName] {
                if !downloads.contains(customName) { downloads.append(customName) }
            }
            downloads.sort()
            return (merged, downloads)
        }

        if resolution != nil, observedETag != reviewedETag {
            _ = try merge(applying: nil)
            throw NSError(domain: "sourcesync", code: 409, userInfo: [NSLocalizedDescriptionKey: "sync conflict: remote bundle changed during sync; retry"])
        }

        let (merged, downloads) = try merge(applying: resolution)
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

    func testS3CustomConflictEditingValidatesInlineAndAdoptsMergedConfAndPolicy() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-custom-edit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        let baseConf = "[General]\ninclude = nested/leaf.conf\n[Rule]\nFINAL,DIRECT\n"
        let leafConf = "[Rule]\nDOMAIN,leaf.example,DIRECT\n"
        let deviceConf = "[General]\ninclude = nested/leaf.conf\n[Rule]\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n"
        let cloudConf = "[General]\ninclude = nested/leaf.conf\n[Rule]\nDOMAIN,mac.example,PROXY\nFINAL,DIRECT\n"

        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:base.example", action: "direct")]))
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: [
                "conf/imported.conf": baseConf,
                "conf/nested/leaf.conf": leafConf,
            ],
            source: ImportedSource(displaySource: "Clipboard", content: baseConf)
        )
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(bucket.puts, 1)

        // Both sides diverge on conf/imported.conf AND policy.json.
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: [
                "conf/imported.conf": deviceConf,
                "conf/nested/leaf.conf": leafConf,
            ],
            source: ImportedSource(displaySource: "Clipboard", content: deviceConf)
        )
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:iphone-policy.example", action: "direct")]))

        var remoteDiverged = try XCTUnwrap(bucket.remoteBundle)
        remoteDiverged.files["conf/imported.conf"] = cloudConf
        remoteDiverged.files["policy.json"] = #"[{"match":"domain:mac-policy.example","action":"proxy"}]"#
        bucket.seed(bundle: remoteDiverged, etag: "\"edit-v1\"")

        s3.syncNow()
        try await waitForSync(s3)
        let snapshot = try XCTUnwrap(s3.conflictSnapshot)
        XCTAssertEqual(snapshot.remoteLabel, "S3")
        XCTAssertEqual(snapshot.files.map(\.name), ["conf/imported.conf", "policy.json"])
        XCTAssertEqual(snapshot.files[0].localContent, deviceConf)
        XCTAssertEqual(snapshot.files[0].remoteContent, cloudConf)

        // Inline single-file validation catches broken share link / broken policy JSON.
        XCTAssertNotNil(s3.validateEditedFile(name: "nodes.txt", content: "invalid-link\n"))
        XCTAssertNotNil(s3.validateEditedFile(name: "policy.json", content: #"[{"match":"*.bad","action":"bogus"}]"#))
        XCTAssertNil(s3.validateEditedFile(name: "conf/imported.conf", content: deviceConf))

        // Whole-plan validation catches missing relative include before starting a network sync.
        var badIncludePlan = SyncConflictResolutionPlan(files: [
            "conf/imported.conf": .custom("[General]\ninclude = nested/missing.conf\n[Rule]\nFINAL,DIRECT\n"),
            "policy.json": .useDevice,
        ])
        XCTAssertNotNil(s3.validateResolutionPlan(badIncludePlan))

        // Assemble merged .conf via SyncConflictDiff + custom merged policy.json (with pretty whitespace to verify canonical adoption!).
        let diff = SyncConflictDiff.analyze(device: deviceConf, cloud: cloudConf)
        let hunkIDs = diff.segments.compactMap { seg -> Int? in
            if case .conflict = seg.kind { return seg.id }
            return nil
        }
        let mergedConf = diff.assemble(choices: Dictionary(uniqueKeysWithValues: hunkIDs.map { ($0, DiffHunkChoice.bothDeviceFirst) }))
        XCTAssertTrue(mergedConf.contains("DOMAIN,iphone.example,PROXY"))
        XCTAssertTrue(mergedConf.contains("DOMAIN,mac.example,PROXY"))

        badIncludePlan.files["conf/imported.conf"] = .custom(mergedConf)
        badIncludePlan.files["policy.json"] = .custom("""
        [
          {"action": "direct", "match": "domain:iphone-policy.example"},
          {"action": "proxy", "match": "domain:mac-policy.example"}
        ]
        """)
        XCTAssertNil(s3.validateResolutionPlan(badIncludePlan))

        let putsBefore = bucket.puts
        s3.resolveConflict(badIncludePlan)
        try await waitForSync(s3)

        XCTAssertNil(s3.conflictSnapshot)
        XCTAssertTrue(s3.conflictNames.isEmpty)
        XCTAssertEqual(bucket.puts, putsBefore + 1)
        XCTAssertEqual(store.sourceBundle.files["conf/imported.conf"], mergedConf)
        XCTAssertEqual(bucket.remoteBundle?.files["conf/imported.conf"], mergedConf)
        XCTAssertEqual(store.policy.rules.map(\.match), ["domain:iphone-policy.example", "domain:mac-policy.example"])

        // Follow-up sync is clean with 0 extra PUTs.
        s3.syncNow()
        try await waitForSync(s3)
        XCTAssertEqual(s3.notice, "Synced 0 source files")
        XCTAssertEqual(bucket.puts, putsBefore + 1)
    }

    func testICloudCustomConflictEditingValidatesAndAdoptsMergedConfIntoConfigStore() async throws {
        try AppServiceSetup.apply()
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("sakamoto-icloud-edit-\(UUID().uuidString)", isDirectory: true)
        let localSyncDir = tempRoot.appendingPathComponent("local-state", isDirectory: true)
        let cloudFolder = tempRoot.appendingPathComponent("cloud-folder", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let suite = "sakamoto-icloud-custom-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(localSyncDir.path, forKey: "sakamoto.icloud.sync.localdir")

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }

        let deviceConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,iphone-icloud.example,PROXY\nFINAL,DIRECT\n"
        let cloudConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,mac-icloud.example,PROXY\nFINAL,DIRECT\n"
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitImport(ImportedSource(displaySource: "shared.conf", content: deviceConf))

        try Data(cloudConf.utf8).write(to: cloudFolder.appendingPathComponent("shared.conf"))
        try Data((nodeA.rawLink + "\n" + nodeB.rawLink + "\n").utf8).write(to: cloudFolder.appendingPathComponent("nodes.txt"))

        let icloud = ICloudSyncModel(
            store: store,
            defaults: defaults,
            cloudFilesystem: LocalFilesystem(),
            accessDirectory: { _ in true },
            releaseDirectory: { _ in }
        )
        icloud.selectDirectory(.success(cloudFolder))
        icloud.confirmEnable()

        icloud.syncNow()
        for _ in 0..<200 where icloud.syncing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(icloud.syncing)
        XCTAssertTrue(icloud.status.isConflict, icloud.status.summary)

        let snapshot = try XCTUnwrap(icloud.conflictSnapshot)
        XCTAssertEqual(snapshot.remoteLabel, "iCloud")
        XCTAssertEqual(snapshot.files.map(\.name), ["nodes.txt", "shared.conf"])
        icloud.openConflictResolver()
        XCTAssertEqual(icloud.activeConflictSheet?.snapshot, snapshot)

        // Inline validator rejects .conf lacking [General]/[Rule] and broken node share links.
        XCTAssertNotNil(icloud.validateEditedFile(name: "shared.conf", content: "DOMAIN,no-header.example,PROXY\n"))
        XCTAssertNotNil(icloud.validateEditedFile(name: "nodes.txt", content: "not-a-node\n"))

        let mergedConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,iphone-icloud.example,PROXY\nDOMAIN,mac-icloud.example,PROXY\nFINAL,DIRECT\n"
        let plan = SyncConflictResolutionPlan(files: [
            "shared.conf": .custom(mergedConf),
            "nodes.txt": .useCloud,
        ])
        XCTAssertNil(icloud.validateResolutionPlan(plan))

        icloud.resolveConflict(plan)
        for _ in 0..<200 where icloud.syncing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(icloud.syncing)
        XCTAssertNil(icloud.activeConflictSheet, "iCloud conflict sheet item must clear atomically on successful Apply")

        guard case .synced = icloud.status else {
            return XCTFail("Expected iCloud synced status, got \(icloud.status.summary)")
        }
        XCTAssertNil(icloud.conflictSnapshot)
        XCTAssertEqual(store.sourceBundle.files["shared.conf"], mergedConf)
        XCTAssertEqual(try String(contentsOf: cloudFolder.appendingPathComponent("shared.conf"), encoding: .utf8), mergedConf)
        XCTAssertEqual(store.nodesSources.nodes.count, 2)

        // Follow-up sync is upToDate.
        icloud.syncNow()
        for _ in 0..<200 where icloud.syncing { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .upToDate = icloud.status else {
            return XCTFail("Expected iCloud upToDate on follow-up sync, got \(icloud.status.summary)")
        }
    }

    func testS3DifferentlyNamedConfsSupportUseSpecificSourceAndSemanticCombineAll() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-combine-use-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        // Build >600-line .conf files with different filenames on iPhone vs S3, plus minified policy.json and nodes.txt.
        let sharedBulk = (0..<620).map { "DOMAIN-SUFFIX,bulk-\($0).example,PROXY" }.joined(separator: "\n")
        let iphoneImportedConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,iphone-unique.example,PROXY\n\(sharedBulk)\nFINAL,DIRECT\n"
        let s3MacConf = "[General]\ndns-server = 1.1.1.1\n[Rule]\nDOMAIN,mac-unique.example,PROXY\n\(sharedBulk)\nFINAL,PROXY\n"

        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:iphone-p.example", action: "direct")]))
        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: ["conf/imported.conf": iphoneImportedConf],
            source: ImportedSource(displaySource: "Clipboard", content: iphoneImportedConf)
        )

        var remote1 = SourceBundle()
        remote1.mainConf = "conf/macOS.conf"
        remote1.files = [
            "conf/macOS.conf": s3MacConf,
            "nodes.txt": nodeB.rawLink + "\n",
            "policy.json": #"[{"match":"domain:mac-p.example","action":"proxy"}]"#,
        ]
        bucket.seed(bundle: remote1, etag: "\"diff-names-1\"")

        s3.syncNow()
        try await waitForSync(s3)
        let snap1 = try XCTUnwrap(s3.conflictSnapshot)
        XCTAssertNotNil(snap1.mainConfConflict)

        // 1. Use specific file `conf/macOS.conf` from S3, while semantically combining nodes.txt & minified policy.json.
        var useAndCombinePlan = SyncConflictResolutionPlan()
        useAndCombinePlan.useSpecificConf(name: "conf/macOS.conf", source: .cloud, in: snap1, allowDeletion: true)
        for nonConf in snap1.nonConfFiles {
            try useAndCombinePlan.combineSingleFile(nonConf)
        }
        XCTAssertNil(s3.validateResolutionPlan(useAndCombinePlan))

        s3.resolveConflict(useAndCombinePlan)
        try await waitForSync(s3)
        XCTAssertNil(s3.conflictSnapshot)
        XCTAssertEqual(store.sourceBundle.mainConf, "conf/macOS.conf")
        XCTAssertNil(store.sourceBundle.files["conf/imported.conf"])
        XCTAssertEqual(store.nodesSources.nodes.count, 2)
        XCTAssertEqual(store.policy.rules.map(\.match), ["domain:iphone-p.example", "domain:mac-p.example"])

        // 2. Now iPhone switches main_conf to `conf/iOS.conf` while S3 switches main_conf to `conf/macOS-v2.conf`, then Combine All!
        let iosOnlyConf = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,ios-combined.example,DIRECT\nFINAL,DIRECT\n"
        let macUpdatedConf = "[General]\ndns-server = 1.1.1.1\n[Rule]\nDOMAIN,mac-combined.example,PROXY\nFINAL,PROXY\n"
        try store.commitImportedConfFiles(
            main: "conf/iOS.conf",
            files: ["conf/iOS.conf": iosOnlyConf],
            source: ImportedSource(displaySource: "iOS.conf", content: iosOnlyConf)
        )
        var remote2 = try XCTUnwrap(bucket.remoteBundle)
        remote2.mainConf = "conf/macOS-v2.conf"
        remote2.files["conf/macOS-v2.conf"] = macUpdatedConf
        bucket.seed(bundle: remote2, etag: "\"diff-names-2\"")

        s3.syncNow()
        try await waitForSync(s3)
        let snap2 = try XCTUnwrap(s3.conflictSnapshot)
        XCTAssertEqual(snap2.mainConfConflict?.localMainConf, "conf/iOS.conf")
        XCTAssertEqual(snap2.mainConfConflict?.remoteMainConf, "conf/macOS-v2.conf")

        var combineAllPlan = SyncConflictResolutionPlan()
        try combineAllPlan.combineAll(in: snap2, allowDeletion: true)
        XCTAssertNil(s3.validateResolutionPlan(combineAllPlan))

        s3.resolveConflict(combineAllPlan)
        try await waitForSync(s3)
        XCTAssertNil(s3.conflictSnapshot)
        XCTAssertEqual(store.sourceBundle.mainConf, "conf/macOS-v2.conf")
        XCTAssertNil(store.sourceBundle.files["conf/iOS.conf"])
        let mergedConf = try XCTUnwrap(store.sourceBundle.files["conf/macOS-v2.conf"])
        XCTAssertTrue(mergedConf.contains("DOMAIN,ios-combined.example,DIRECT"))
        XCTAssertTrue(mergedConf.contains("DOMAIN,mac-combined.example,PROXY"))
    }

    func testLocalConfSourceStructuredEditingInConfigStore() throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-local-conf-edit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }

        let initial = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,old.example,DIRECT\nFINAL,DIRECT\n"
        try store.commitImport(ImportedSource(displaySource: "local-rules.conf", content: initial))
        XCTAssertEqual(store.sourceBundle.mainConf, "local-rules.conf")

        var doc = SyncConfDocument.parse(single: try XCTUnwrap(store.sourceBundle.files["local-rules.conf"]))
        doc.rules[0].isEnabled = false
        doc.addRule(type: "DOMAIN-SUFFIX", matchValue: "edited.example", target: "PROXY", noResolve: false)
        doc.finalRule.selectedTarget = "PROXY"

        try store.updateConfSource(name: "local-rules.conf", content: doc.render())
        let saved = try XCTUnwrap(store.sourceBundle.files["local-rules.conf"])
        XCTAssertFalse(saved.contains("old.example"))
        XCTAssertTrue(saved.contains("DOMAIN-SUFFIX,edited.example,PROXY"))
        XCTAssertTrue(saved.contains("FINAL,PROXY"))
        XCTAssertEqual(store.importedSource?.content, saved)
        XCTAssertEqual(store.selectedProfile?.sourcesChanged, true)

        // Malformed .conf must be rejected without mutating saved state.
        XCTAssertThrowsError(try store.updateConfSource(name: "local-rules.conf", content: "[Rule]\nFINAL,PROXY\nDOMAIN,after-final.example,DIRECT\n"))
        XCTAssertEqual(store.sourceBundle.files["local-rules.conf"], saved)
    }

    func testS3ValidateAndResolveIndividualThreeItemSelectionsIncludingRemovedLocalMainConf() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-three-items-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        let baseConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,base.example,DIRECT\nFINAL,DIRECT\n"
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA]))
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:base-p.example", action: "direct")]))
        try store.commitImportedConfFiles(
            main: "conf/old.conf",
            files: ["conf/old.conf": baseConf],
            source: ImportedSource(displaySource: "old.conf", content: baseConf)
        )
        s3.syncNow()
        try await waitForSync(s3)

        // Locally edit conf/old.conf, nodes.txt, and policy.json while keeping local mainConf == conf/old.conf.
        let editedOldConf = "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,iphone-old.example,PROXY\nFINAL,DIRECT\n"
        try store.commitImportedConfFiles(
            main: "conf/old.conf",
            files: ["conf/old.conf": editedOldConf],
            source: ImportedSource(displaySource: "old.conf", content: editedOldConf)
        )
        let localExtraNode = StagedNode(
            rawLink: "trojan://fixture-c@192.0.2.99:443?sni=relay-c.example#Node-C",
            tag: "Node-C",
            type: "trojan",
            server: "192.0.2.99"
        )
        try store.commitNodesSources(NodesSourcesBook(nodes: [nodeA, localExtraNode]))
        try store.commitPolicy(PolicyBook(rules: [StagedPolicyRule(match: "domain:iphone-p.example", action: "direct")]))

        // Remotely delete conf/old.conf, switch remote mainConf to conf/new.conf (so base.mainConf == local.mainConf -> mainConfConflict == nil!), and diverge nodes.txt + policy.json.
        var remote = try XCTUnwrap(bucket.remoteBundle)
        remote.files.removeValue(forKey: "conf/old.conf")
        remote.files["conf/new.conf"] = "[General]\ndns-server = 1.1.1.1\n[Rule]\nDOMAIN,mac-new.example,PROXY\nFINAL,PROXY\n"
        remote.mainConf = "conf/new.conf"
        remote.files["nodes.txt"] = nodeB.rawLink + "\n"
        remote.files["policy.json"] = #"[{"action":"proxy","match":"domain:mac-p.example"}]"#
        bucket.seed(bundle: remote, etag: "\"three-items-v2\"")

        s3.syncNow()
        try await waitForSync(s3)

        let snap = try XCTUnwrap(s3.conflictSnapshot)
        XCTAssertNil(snap.mainConfConflict)
        let units = snap.conflictUnits(allowDeletion: true)
        XCTAssertEqual(units.count, 3)

        // Select each of the 3 visible units individually: delete conf/old.conf (accepting S3 removal), use iPhone on nodes.txt, combine policy.json.
        var plan = SyncConflictResolutionPlan()
        plan.applyUnitChoice(.delete, for: units[0], in: snap, allowDeletion: true)
        plan.applyUnitChoice(.device, for: units[1], in: snap, allowDeletion: true)
        plan.applyUnitChoice(.combine, for: units[2], in: snap, allowDeletion: true)

        XCTAssertTrue(plan.isComplete(for: snap))
        XCTAssertNil(s3.validateResolutionPlan(plan), "Deleting old local mainConf when remote switched to a new non-conflicting mainConf must not block Apply")

        s3.resolveConflict(plan)
        try await waitForSync(s3)
        XCTAssertNil(s3.conflictSnapshot)
        XCTAssertEqual(store.sourceBundle.mainConf, "conf/new.conf")
        XCTAssertNil(store.sourceBundle.files["conf/old.conf"])
        XCTAssertEqual(store.policy.rules.map(\.match), ["domain:iphone-p.example", "domain:mac-p.example"])
    }

    func testS3ConflictSheetDismissesAutomaticallyWithoutBlankWhiteViewAfterApplySucceeds() async throws {
        try AppServiceSetup.apply()
        let suite = "sakamoto-s3-sheet-dismiss-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(persistence: defaults, keyStore: StubS3KeyStore())
        defer { cleanupProfiles(of: store) }
        let vault = StubS3KeyStore()
        let bucket = InMemoryS3Bucket()
        let s3 = S3SyncModel(store: store, defaults: defaults, vault: vault, makeRequest: bucket.makeRequest)
        try configureS3(s3, vault: vault)

        try store.commitImportedConfFiles(
            main: "conf/imported.conf",
            files: ["conf/imported.conf": "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n"],
            source: ImportedSource(displaySource: "imported.conf", content: "[General]\n")
        )

        var remote = SourceBundle()
        remote.mainConf = "conf/imported.conf"
        remote.files = ["conf/imported.conf": "[General]\ndns-server = 1.1.1.1\n[Rule]\nDOMAIN,s3.example,DIRECT\nFINAL,PROXY\n"]
        bucket.seed(bundle: remote, etag: "\"sheet-v1\"")

        s3.syncNow()
        try await waitForSync(s3)
        let snap = try XCTUnwrap(s3.conflictSnapshot)

        let windowScene: UIWindowScene? = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let scene = try XCTUnwrap(windowScene)
        let activeWindow = try XCTUnwrap(scene.windows.first)
        let previousRoot = activeWindow.rootViewController
        let host = UIHostingController(rootView: NavigationStack { S3SettingsView(model: s3) })
        activeWindow.rootViewController = host
        activeWindow.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            activeWindow.rootViewController = previousRoot
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)

        // Scroll Form to bottom so the Actions section cell ("Resolve conflicting files…") materializes, then trigger primary action.
        let collectionView = try XCTUnwrap(Self.findSubview(ofType: UICollectionView.self, in: host.view))
        let actionsSection = collectionView.numberOfSections - 1
        XCTAssertGreaterThanOrEqual(actionsSection, 2)
        let resolveIndexPath = IndexPath(item: 2, section: actionsSection)
        collectionView.scrollToItem(at: resolveIndexPath, at: .centeredVertically, animated: false)
        collectionView.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 150_000_000)

        if !(Self.activateButtonInViewHierarchy(root: collectionView.cellForItem(at: resolveIndexPath) ?? host.view) { id, label in
            id == "S3ResolveConflictsButton" || label.contains("Resolve conflicting files")
        }) {
            _ = collectionView.delegate?.collectionView?(collectionView, shouldSelectItemAt: resolveIndexPath)
            collectionView.selectItem(at: resolveIndexPath, animated: false, scrollPosition: [])
            collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: resolveIndexPath)
            collectionView.delegate?.collectionView?(collectionView, performPrimaryActionForItemAt: resolveIndexPath)
        }

        // Wait for UIKit sheet presentation to complete.
        let presentDeadline = Date().addingTimeInterval(3.0)
        while host.presentedViewController == nil && Date() < presentDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(host.presentedViewController, "Conflict resolution sheet must be presented")
        let initialSheetID = try XCTUnwrap(s3.activeConflictSheet?.id)

        // If remote advances mid-review ("sheet-v2"), Apply refreshes the conflict snapshot in place without closing or blanking the sheet.
        var remoteV2 = remote
        remoteV2.files["conf/imported.conf"] = "[General]\ndns-server = 1.1.1.1\n[Rule]\nDOMAIN,s3-v2.example,DIRECT\nFINAL,PROXY\n"
        bucket.seed(bundle: remoteV2, etag: "\"sheet-v2\"")

        let units = snap.conflictUnits(allowDeletion: true)
        var plan = SyncConflictResolutionPlan()
        for unit in units {
            plan.applyUnitChoice(.combine, for: unit, in: snap, allowDeletion: true)
        }
        s3.resolveConflict(plan)
        try await waitForSync(s3)
        XCTAssertEqual(s3.activeConflictSheet?.id, initialSheetID, "Mid-review conflict update must preserve sheet identity without tearing down")
        XCTAssertNotNil(host.presentedViewController, "Sheet must stay open when refreshed conflict requires re-confirmation")

        // Now resolve the refreshed conflict ("sheet-v2") -> sheet must auto-dismiss cleanly with zero blank white leftover.
        let refreshedSnap = try XCTUnwrap(s3.conflictSnapshot)
        var planV2 = SyncConflictResolutionPlan()
        for unit in refreshedSnap.conflictUnits(allowDeletion: true) {
            planV2.applyUnitChoice(.combine, for: unit, in: refreshedSnap, allowDeletion: true)
        }
        s3.resolveConflict(planV2)
        try await waitForSync(s3)
        XCTAssertNil(s3.conflictSnapshot)
        XCTAssertNil(s3.activeConflictSheet)
        XCTAssertFalse(s3.hasConflict)

        // Wait up to 1.5s for the sheet dismissal transition to finish.
        let dismissDeadline = Date().addingTimeInterval(1.5)
        while host.presentedViewController != nil && Date() < dismissDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(host.presentedViewController, "Conflict sheet must automatically dismiss instead of staying stuck as a blank white sheet after Apply succeeds")
    }

    private static func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }

    private static func activateButtonInViewHierarchy(root: NSObject, matching predicate: (String, String) -> Bool) -> Bool {
        let id = (root as? UIAccessibilityIdentification)?.accessibilityIdentifier ?? ""
        let label = root.accessibilityLabel ?? ""
        if predicate(id, label) {
            if root.accessibilityActivate() { return true }
            if let control = root as? UIControl {
                control.sendActions(for: .touchUpInside)
                return true
            }
        }
        if let view = root as? UIView {
            for sub in view.subviews {
                if activateButtonInViewHierarchy(root: sub, matching: predicate) { return true }
            }
        }
        if let elements = root.accessibilityElements {
            for case let elem as NSObject in elements {
                if activateButtonInViewHierarchy(root: elem, matching: predicate) { return true }
            }
        }
        return false
    }
}
