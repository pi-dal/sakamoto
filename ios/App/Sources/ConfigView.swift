import SwiftUI
import Combine
import UniformTypeIdentifiers
import Libbox
import SakamotoKit

// Config tab, mirroring the macOS TUI sections (docs/tui.md): Import config,
// Policy, Nodes & sources, and Regenerate → Reconnect — plus the raw
// generated-config editor as an advanced section.
//
// What is REAL on device:
//   * Import config: a Shadowrocket `.conf` URL is fetched by the app and the
//     content is parsed through the Go bridge (mobilecore.ParseConfContent —
//     the same parser the host importer runs). Files App documents are read
//     locally and parsed the same way. A failed fetch or parse keeps the
//     last-known-good import untouched.
//   * Policy rules are validated with the host's exact semantics
//     (mobilecore.NormalizePolicyRule) before staging.
//   * Manual share links are validated with mobilecore.ParseShareLink (same
//     errors as the host's nodes.txt line parser) and staged raw-link-first;
//     rows render masked until revealed.
//   * The saved generated config is structurally checked in-process
//     (mobilecore.ValidateConfigJSON) before a provider reload.
//
// Generation reuses the host pipeline on device through Mobilegen, including
// subscription decoding, remote rule fetching and binary rule compilation.
// Libbox performs semantic validation before the store commits a candidate.
// Apply starts or reloads the VPN with Keychain authentication.

@MainActor
final class ConfigModel: ObservableObject {
    @Published var draft: String

    // Import config
    @Published var importURLText: String = ""
    private var urlFormProfileID: String?
    @Published private(set) var importing = false
    private var importSession: URLSession?
    private var downloadTask: URLSessionDataTask?
    private let importConfiguration: URLSessionConfiguration
    @Published private var importFailure: (profileID: String?, message: String)?
    var importError: String? {
        get {
            guard let importFailure, importFailure.profileID == store.selectedProfileID else { return nil }
            return importFailure.message
        }
        set { importFailure = newValue.map { (store.selectedProfileID, $0) } }
    }
    @Published var showFileImporter = false
    @Published var importNodesFile = false
    @Published private var nodeImportResult: (profileID: String?, message: String)?
    var nodeImportNotice: String? {
        guard let result = nodeImportResult, result.profileID == store.selectedProfileID else { return nil }
        return result.message
    }
    /// Structural-check failure from the advanced editor (never contains
    /// config content — bridge messages are generic).
    @Published var editorError: String?

    // Policy add-form
    @Published var showAddPolicy = false
    @Published var newPolicyMatch = ""
    @Published var newPolicyAction = "proxy"
    @Published var newPolicyType = PolicyMatchType.automatic
    @Published var editingPolicyRule: StagedPolicyRule?
    @Published var policyFormError: String?
    private var policyFormBook: PolicyBook?
    private var policyFormProfile: String?

    // Nodes & sources forms + reveal state
    @Published var showAddNode = false
    @Published var newNodeLink = ""
    @Published var nodeFormError: String?
    @Published var showAddSubscription = false
    private var subscriptionProfileID: String?
    @Published var newSubscriptionName = ""
    @Published var newSubscriptionURL = ""
    @Published var newSubscriptionFormat = "auto"
    @Published var subscriptionFormError: String?
    @Published var revealedNodeIDs: Set<String> = []
    @Published var revealedSubscriptionIDs: Set<String> = []

    // Pending deletion (second-click confirmation, like the TUI).
    @Published var pendingPolicyDeletion: StagedPolicyRule?

    /// What the import report shows, decoded from the Go bridge's JSON
    /// (mobilecore.ParseConfContentJSON — the shape is asserted Go-side).
    /// Pending entries are masked references, never treated as generated
    /// rules or nodes.
    struct ImportSummary: Equatable, Codable {
        var totalRules: Int32
        var proxyRules: Int32
        var directRules: Int32
        var rejectRules: Int32
        var finalTarget: String
        var hostCount: Int32
        var dnsResolvers: [String]
        var includesPending: [String]
        var ruleSetsPending: [String]
        var unsupported: [String]
    }

    let store: ConfigStore
    private let tunnel: TunnelControlling
    private var storeUpdates: AnyCancellable?

    init(tunnel: TunnelControlling, store: ConfigStore, importConfiguration: URLSessionConfiguration = .ephemeral) {
        self.importConfiguration = importConfiguration
        self.tunnel = tunnel
        self.store = store
        self.draft = store.content
        storeUpdates = store.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Any saved change marks the config `modified` (NeedsRegenerate).
    func saveDraft() {
        editorError = nil
        do { try store.save(draft) }
        catch { editorError = TunnelDiagnostics.sanitized(error.localizedDescription); return }
        // Keep the editor text and the saved config identical after save.
        draft = store.content
    }

    /// Fold the saved config into what the tunnel uses.
    func regenerateAndApply() async {
        await store.regenerateAndApply(tunnel: tunnel)
    }

    // MARK: Import config

    func beginURLImport(_ text: String = "") {
        cancelURLImport()
        urlFormProfileID = store.selectedProfileID
        importURLText = text
        importError = nil
    }

    func cancelURLImport() {
        urlFormProfileID = nil
        importURLText = ""
        downloadTask?.cancel()
        downloadTask = nil
        importSession = nil
        importing = false
    }

    func importFromURL() async -> Bool {
        let source = importURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !importing, !source.isEmpty, urlFormProfileID == store.selectedProfileID else { return false }
        var bridgeError: NSError?
        _ = MobilecoreValidateSourceURL(source, &bridgeError)
        if let bridgeError {
            importError = bridgeError.localizedDescription
            return false
        }
        let profile = store.selectedProfile
        let policy = RegionalSourceRedirectPolicy(domains: profile?.regionalDNS?["domains"] ?? "")
        let session = URLSession(configuration: importConfiguration, delegate: policy, delegateQueue: nil)
        importSession = session
        importing = true
        defer {
            session.finishTasksAndInvalidate()
            if importSession === session { importSession = nil; downloadTask = nil; importing = false }
        }
        do {
            guard let rootURL = URL(string: source), rootURL.scheme?.lowercased() == "https" else {
                importError = "the source is not a valid URL"
                return false
            }
            func fetchConfData(from targetURL: URL) async throws -> Data {
                guard targetURL.scheme?.lowercased() == "https" else {
                    throw ImportError(reason: "the source is not a valid URL")
                }
                var urlError: NSError?
                _ = MobilecoreValidateSourceURL(targetURL.absoluteString, &urlError)
                if let urlError {
                    throw ImportError(reason: urlError.localizedDescription)
                }
                guard policy.permits(targetURL) else {
                    throw ImportError(reason: "Source overlaps a protected DNS name")
                }
                var request = URLRequest(url: targetURL)
                request.timeoutInterval = 30
                let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
                    let task = session.dataTask(with: request) { data, response, error in
                        if let data, let response, error == nil { continuation.resume(returning: (data, response)) }
                        else { continuation.resume(throwing: error ?? URLError(.badServerResponse)) }
                    }
                    downloadTask = task
                    task.resume()
                }
                try Task.checkCancellation()
                guard importSession === session else { throw CancellationError() }
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw ImportError(reason: "HTTP \(http.statusCode)")
                }
                guard data.count <= Self.maxImportBytes else {
                    throw ImportError(reason: "content exceeds the 16 MiB limit")
                }
                return data
            }

            var collectedFiles: [String: String] = [:]
            var resolvedOriginByLocal: [String: String] = [:]
            var visitingLocal = Set<String>()
            var visitingRemote = Set<String>()
            var totalBytes = 0

            func collectGraph(url targetURL: URL, localName: String, depth: Int) async throws {
                guard depth <= ICloudSyncLimits.maxIncludeDepth else {
                    throw ImportError(reason: "conf include depth limit exceeded")
                }
                guard !visitingLocal.contains(localName), !visitingRemote.contains(targetURL.absoluteString) else {
                    throw ImportError(reason: "conf include cycle")
                }
                if let existingOrigin = resolvedOriginByLocal[localName] {
                    guard existingOrigin == targetURL.absoluteString else {
                        throw ImportError(reason: "conflicting relative conf include paths")
                    }
                    return
                }
                guard collectedFiles.count < ICloudSyncLimits.maxIncludeFiles else {
                    throw ImportError(reason: "too many conf includes")
                }
                let data = try await fetchConfData(from: targetURL)
                totalBytes += data.count
                guard totalBytes <= ICloudSyncLimits.maxSourceBytes else {
                    throw ImportError(reason: "source bundle exceeds 32 MiB")
                }
                let text = String(decoding: data, as: UTF8.self)
                _ = try Self.parseImportSummary(text)
                let localRefs: [String]
                do {
                    localRefs = try ICloudSyncConf.localIncludes(ofConfContent: data)
                } catch {
                    throw ImportError(reason: SecretMasking.maskSource(ICloudSyncStore.describe(error)))
                }
                visitingLocal.insert(localName)
                visitingRemote.insert(targetURL.absoluteString)
                defer {
                    visitingLocal.remove(localName)
                    visitingRemote.remove(targetURL.absoluteString)
                }
                let parentDir = (localName as NSString).deletingLastPathComponent
                for ref in localRefs {
                    let childLocal = parentDir.isEmpty ? ref : parentDir + "/" + ref
                    guard ICloudSyncPaths.isValidSourceName(childLocal), childLocal.lowercased().hasSuffix(".conf"),
                          let childURL = URL(string: ref, relativeTo: targetURL)?.absoluteURL else {
                        throw ImportError(reason: "missing or invalid local conf include")
                    }
                    try await collectGraph(url: childURL, localName: childLocal, depth: depth + 1)
                }
                resolvedOriginByLocal[localName] = targetURL.absoluteString
                collectedFiles[localName] = text
            }

            try await collectGraph(url: rootURL, localName: "conf/imported.conf", depth: 0)
            guard !Task.isCancelled, importSession === session else { return false }
            guard store.selectedProfile == profile else { throw ImportError(reason: "Configuration changed during download. Reopen the import form.") }
            guard let rootContent = collectedFiles["conf/imported.conf"] else {
                throw ImportError(reason: "the content could not be read")
            }
            try store.commitImportedConfFiles(
                main: "conf/imported.conf",
                files: collectedFiles,
                source: ImportedSource(
                    displaySource: SecretMasking.maskSource(source),
                    content: rootContent
                )
            )
            importError = nil
            importURLText = ""
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, importSession === session, store.selectedProfile == profile else { return false }
            importError = Self.failureMessage(Self.reason(of: error), source: source)
            return false
        }
    }

    func importFromFile(at url: URL) {
        let isNodeFile = importNodesFile || url.lastPathComponent.lowercased() == "nodes.txt"
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var coordinationError: NSError?
            var readResult: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { target in
                readResult = Result { try Data(contentsOf: target) }
            }
            if let coordinationError { throw coordinationError }
            guard let readResult else { throw ImportError(reason: "the content could not be read") }
            let data = try readResult.get()
            if isNodeFile {
                let nodes = try NodeFileImport.parse(data, validate: Self.validateNode)
                let previous = store.nodesSources
                let previousByIdentity = previous.nodes.reduce(into: [String: StagedNode]()) { result, node in
                    result[NodeFileImport.identityKey(node)] = node
                }
                let merged = NodeFileImport.merging(nodes, into: previous)
                let added = nodes.filter { previousByIdentity[NodeFileImport.identityKey($0)] == nil }.count
                let updated = nodes.filter {
                    guard let old = previousByIdentity[NodeFileImport.identityKey($0)] else { return false }
                    return old.rawLink != $0.rawLink
                }.count
                try store.commitNodesSources(merged)
                let message = added == 0 && updated == 0
                    ? "All node links are already present. Added 0 nodes."
                    : "Imported \(added) new, updated \(updated) existing node links."
                nodeImportResult = (store.selectedProfileID, message)
                importError = nil
                return
            }
            if url.pathExtension.lowercased() == "sakamoto" {
                try store.installProfile(TunnelProfile.decodePackage(data), fromDesktopPackage: true)
                draft = store.content
                importError = nil
                return
            }
            guard data.count <= Self.maxImportBytes else {
                importError = Self.failureMessage("content exceeds the 16 MiB limit", source: url.lastPathComponent)
                return
            }
            let content = String(decoding: data, as: UTF8.self)
            if content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                var error: NSError?
                _ = MobilecoreValidateConfigJSON(content, &error)
                if let error { throw error }
                try store.installProfile(TunnelProfile(name: url.deletingPathExtension().lastPathComponent, config: content))
                draft = store.content
                importError = nil
                return
            }
            try importContent(content, displaySource: url.lastPathComponent)
            importError = nil
        } catch {
            if isNodeFile {
                let message = (error as? NodeFileImport.Failure)?.message ?? "Node file import failed. No nodes were imported."
                nodeImportResult = (store.selectedProfileID, message)
                importError = message
            } else {
                importError = Self.failureMessage(Self.reason(of: error), source: url.lastPathComponent)
            }
        }
    }

    nonisolated static func validateNode(_ link: String) throws -> StagedNode {
        var error: NSError?
        guard let info = MobilecoreParseShareLink(link, &error), error == nil else {
            throw ImportError(reason: "invalid node link")
        }
        return StagedNode(rawLink: link, tag: info.tag, type: info.type, server: info.server)
    }

    /// Parse → report → commit. Throwing keeps the last-known-good import
    /// untouched on any parse failure (docs/import.md: invalid imports do
    /// not replace the last working config).
    func importContent(_ content: String, displaySource: String) throws {
        _ = try Self.parseImportSummary(content)
        try store.commitImport(ImportedSource(
            displaySource: SecretMasking.maskSource(displaySource),
            content: content
        ))
    }

    static func parseImportSummary(_ content: String) throws -> ImportSummary {
        var bridgeError: NSError?
        let reportJSON = MobilecoreParseConfContentJSON(content, &bridgeError)
        if let bridgeError {
            throw ImportError(reason: bridgeError.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(ImportSummary.self, from: Data(reportJSON.utf8))
        } catch {
            throw ImportError(reason: "the bridge report could not be decoded")
        }
    }

    /// Error text that can never leak the full source URL (query strings may
    /// carry tokens): network errors are mapped to stable phrasing first.
    static func failureMessage(_ reason: String, source: String) -> String {
        "import failed, last working import kept (\(SecretMasking.maskSource(source))): \(reason)"
    }

    /// Stable phrasing for fetch/read errors — never the raw localized
    /// description, which may embed the full URL with query tokens.
    static func reason(of error: any Error) -> String {
        if let profileError = error as? TunnelProfile.InvalidProfile { return profileError.localizedDescription }
        if let importError = error as? ImportError {
            return importError.reason // bridge text already masks URLs
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "the request timed out"
            case .cannotFindHost, .dnsLookupFailed: return "the host could not be resolved"
            case .notConnectedToInternet: return "the network is unreachable"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "the TLS connection failed"
            default: return "the request failed"
            }
        }
        return "the content could not be read"
    }

    static let maxImportBytes = 16 << 20

    struct ImportError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    // MARK: Policy

    func beginPolicyRule(_ rule: StagedPolicyRule? = nil) {
        editingPolicyRule = rule
        policyFormBook = store.policy
        policyFormProfile = store.selectedProfileID
        newPolicyAction = rule?.action ?? "proxy"
        newPolicyMatch = rule?.match ?? ""
        newPolicyType = .automatic
        if let rule {
            var error: NSError?
            if let info = MobilecoreNormalizePolicyRule(rule.match, rule.action, &error),
               let type = ["domain": PolicyMatchType.domain, "domain_suffix": .suffix, "domain_keyword": .keyword, "ip_cidr": .cidr][info.kind] {
                newPolicyType = type; newPolicyMatch = info.value
            }
        }
        policyFormError = nil
        showAddPolicy = true
    }

    func addPolicyRule() {
        policyFormError = nil
        guard !store.generating, !store.applying,
              policyFormBook == nil || (store.policy == policyFormBook && store.selectedProfileID == policyFormProfile) else {
            policyFormError = "Configuration changed. Reopen the policy editor and try again."
            return
        }
        do {
            let input = newPolicyType.inputForValidation(newPolicyMatch)
            var bridgeError: NSError?
            guard let info = MobilecoreNormalizePolicyRule(input, newPolicyAction, &bridgeError) else {
                if let bridgeError { throw bridgeError }
                throw ImportError(reason: "Enter a valid policy match.")
            }
            let match = try newPolicyType.match(raw: input, normalizedKind: info.kind, value: info.value)
            bridgeError = nil
            guard let checked = MobilecoreNormalizePolicyRule(match, newPolicyAction, &bridgeError) else {
                if let bridgeError { throw bridgeError }
                throw ImportError(reason: "Enter a valid policy match.")
            }
            let rule = StagedPolicyRule(id: editingPolicyRule?.id ?? UUID().uuidString, match: checked.match, action: checked.action)
            if let original = editingPolicyRule {
                try store.commitPolicy(store.policy.updating(id: original.id, to: rule))
            } else { try store.commitPolicy(store.policy.adding(rule)) }
            newPolicyMatch = ""; newPolicyAction = "proxy"; newPolicyType = .automatic
            editingPolicyRule = nil; policyFormBook = nil
            showAddPolicy = false
        } catch { policyFormError = error.localizedDescription }
    }

    func removePolicyRule(_ rule: StagedPolicyRule) {
        do { try store.commitPolicy(store.policy.removing(id: rule.id)) }
        catch { store.reportProfileError(error) }
    }

    // MARK: Nodes & sources

    func addNode() {
        nodeFormError = nil
        let raw = newNodeLink.trimmingCharacters(in: .whitespacesAndNewlines)
        if MobilecoreIsSubLink(raw) {
            nodeFormError = "sub:// links are subscription sources — add the subscription URL under Sources instead"
            return
        }
        var bridgeError: NSError?
        guard let info = MobilecoreParseShareLink(raw, &bridgeError) else {
            nodeFormError = bridgeError?.localizedDescription ?? "unsupported or invalid node share link"
            return
        }
        if store.nodesSources.nodes.contains(where: { $0.rawLink == raw }) {
            nodeFormError = "this share link is already staged"
            return
        }
        do { try store.commitNodesSources(store.nodesSources.adding(node: StagedNode(
            rawLink: raw, tag: info.tag, type: info.type, server: info.server
        ))) } catch { nodeFormError = error.localizedDescription; return }
        newNodeLink = ""
        showAddNode = false
    }

    func saveSourceNode(_ rawLink: String, original: StagedNode?, profileID: String?) throws {
        guard store.selectedProfileID == profileID, !store.applying, !store.generating else { throw ImportError(reason: "Configuration changed. Reopen the node editor.") }
        if let original, !store.nodesSources.nodes.contains(original) { throw ImportError(reason: "This node changed or was removed. Reopen the editor.") }
        let raw = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !MobilecoreIsSubLink(raw) else { throw ImportError(reason: "Add subscription links under Sources instead.") }
        var node = try Self.validateNode(raw)
        guard !store.nodesSources.nodes.contains(where: { $0.rawLink == raw && $0.id != original?.id }) else { throw ImportError(reason: "This share link already exists.") }
        if let original {
            if node.tag != original.tag, store.selectedProfile?.proxyGroups?.contains(where: { $0.members.contains(original.tag) }) == true {
                throw ImportError(reason: "Saved groups use this node name. Choose another member in Proxy groups before renaming it.")
            }
            node.id = original.id; node.addedAt = original.addedAt
            try store.commitNodesSources(store.nodesSources.updating(node: node), clearingOverride: node.rawLink != original.rawLink ? original.tag : nil)
        } else { try store.commitNodesSources(store.nodesSources.adding(node: node)) }
    }

    func saveSourceSubscription(name: String, url: String, format: String, original: StagedSubscription?, profileID: String?) throws {
        guard store.selectedProfileID == profileID, !store.applying, !store.generating else { throw ImportError(reason: "Configuration changed. Reopen the source editor.") }
        if let original, !store.nodesSources.subscriptions.contains(original) { throw ImportError(reason: "This source changed or was removed. Reopen the editor.") }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme ?? ""), StagedSubscription.formats.contains(format) else { throw ImportError(reason: "Enter a source name, an HTTP(S) URL and a supported format.") }
        var error: NSError?
        _ = MobilecoreValidateSourceURL(url, &error)
        if let error { throw error }
        guard !store.nodesSources.subscriptions.contains(where: { $0.name == name && $0.id != original?.id }) else { throw ImportError(reason: "A source with this name already exists.") }
        let source = StagedSubscription(id: original?.id ?? UUID().uuidString, name: name, url: url, format: format)
        try store.commitNodesSources(original == nil ? store.nodesSources.adding(subscription: source) : store.nodesSources.updating(subscription: source))
    }

    func removeNode(_ node: StagedNode) throws {
        try store.removeSourceNode(node)
        revealedNodeIDs.remove(node.id)
    }

    func beginSubscription(_ url: String = "") {
        clearSubscriptionDraft()
        subscriptionProfileID = store.selectedProfileID
        newSubscriptionURL = url
        showAddSubscription = true
    }

    func clearSubscriptionDraft() {
        subscriptionProfileID = nil
        newSubscriptionName = ""
        newSubscriptionURL = ""
        newSubscriptionFormat = "auto"
        subscriptionFormError = nil
    }

    func addSubscription() {
        guard subscriptionProfileID == store.selectedProfileID, !store.applying, !store.generating else { return }
        subscriptionFormError = nil
        let name = newSubscriptionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = newSubscriptionURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            subscriptionFormError = "give the source a name"
            return
        }
        var bridgeError: NSError?
        _ = MobilecoreValidateSourceURL(url, &bridgeError)
        if let bridgeError {
            subscriptionFormError = bridgeError.localizedDescription
            return
        }
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            subscriptionFormError = "subscriptions need an HTTP(S) URL"
            return
        }
        guard StagedSubscription.formats.contains(newSubscriptionFormat) else {
            subscriptionFormError = "unknown format"
            return
        }
        do { try store.commitNodesSources(store.nodesSources.adding(
            subscription: StagedSubscription(name: name, url: url, format: newSubscriptionFormat)
        )) } catch { subscriptionFormError = error.localizedDescription; return }
        clearSubscriptionDraft()
        showAddSubscription = false
    }

    func removeSubscription(_ subscription: StagedSubscription) {
        guard store.nodesSources.subscriptions.contains(subscription), !store.applying, !store.generating else { return }
        do { try store.commitNodesSources(store.nodesSources.removingSubscription(id: subscription.id)) }
        catch { store.reportProfileError(error); return }
        revealedSubscriptionIDs.remove(subscription.id)
    }
}

private struct RegionalDNSView: View {
    @ObservedObject var store: ConfigStore
    @State private var original: TunnelProfile?
    @State private var domains = ""
    @State private var resolver = ""
    @State private var tlsName = ""
    @State private var relay = ""
    @State private var notice = ""
    var body: some View {
        Form {
            Section { TextField("Exact domains, separated by commas", text: $domains) } header: { Text("Domains") } footer: { Text("Clear the domain list to use your usual DNS policy. Application connections follow their existing routing rules.") }
            Section("Encrypted DNS path") {
                TextField("Resolver IP", text: $resolver)
                TextField("Resolver TLS name", text: $tlsName)
                TextField("Approved relay node", text: $relay)
            }
            Section {
                Button("Approve relay and save") {
                    do {
                        try store.saveRegionalDNS(["domains":domains, "resolver_ip":resolver, "tls_name":tlsName, "relay":relay], expected: original)
                        original = store.selectedProfile
                        notice = "Saved. Apply changes to use this DNS path."
                    } catch { notice = TunnelDiagnostics.sanitized(error.localizedDescription) }
                }.disabled(original == nil)
                if !notice.isEmpty { Text(notice).font(.footnote) }
            } footer: { Text("If the relay is unavailable, matching lookups fail.") }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle("Regional DNS")
        .onAppear {
            original = store.selectedProfile
            let dns = original?.regionalDNS ?? [:]
            domains = dns["domains"] ?? ""; resolver = dns["resolver_ip"] ?? ""
            tlsName = dns["tls_name"] ?? ""; relay = dns["relay"] ?? ""
        }
    }
}

struct ConfigView: View {
    @ObservedObject var model: ConfigModel
    @ObservedObject var sync: ICloudSyncModel
    @ObservedObject var s3: S3SyncModel
    @ObservedObject var settings: SettingsModel
    @State private var showImportOptions = false
    @State private var showURLImport = false
    @State private var showEditor = false
    @State private var showScanner = false
    @State private var showURLKind = false
    @State private var pendingImport: ImportPayload?
    @State private var confirmTextImport = false
    @State private var payloadError: String?
    @State private var showClipboardImport = false
    @State private var clipboardDraft = ""

    var body: some View {
        List {
            Section {
                if model.store.indexNeedsRecovery && !model.store.needsRecoveryChoice {
                    Text(model.store.recoveryNotice ?? "The saved configuration list could not be read.")
                    if model.store.offersRecoveryImport {
                        Button("Import desktop package…") {
                            model.importNodesFile = false
                            model.showFileImporter = true
                        }
                    }
                    Button("Recover configuration list") {
                        do {
                            try model.store.recoverProfileIndex()
                            model.draft = model.store.content
                            model.importError = nil
                        } catch { model.importError = error.localizedDescription }
                    }
                } else if model.store.needsRecoveryChoice || model.store.profiles.count > 1 {
                    if let notice = model.store.recoveryNotice { Text(notice).font(.footnote) }
                    Picker("Configuration", selection: Binding(
                        get: { model.store.selectedProfileID ?? "" },
                        set: { id in
                            do { try model.store.selectProfile(id); model.draft = model.store.content; model.importError = nil }
                            catch { model.importError = error.localizedDescription }
                        }
                    )) {
                        if model.store.selectedProfileID == nil { Text("Choose configuration").tag("") }
                        ForEach(model.store.profiles) { profile in Text(profile.name).tag(profile.id) }
                    }
                    .pickerStyle(.menu)
                    .sakamotoInspectTag("ConfigurationPicker")
                } else {
                    LabeledRow("Configuration", model.store.selectedProfile?.name ?? "No sources yet")
                }
                if model.store.selectedProfile?.sourcesChanged == true {
                    Text("Changes are ready to apply.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink {
                    ConfSourceView(store: model.store)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rule source (.conf)")
                        Text(model.store.sourceBundle.mainConf.isEmpty ? "Choose .conf" : URL(fileURLWithPath: model.store.sourceBundle.mainConf).lastPathComponent)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            Section {
                Button { showImportOptions = true } label: { Label("Add sources", systemImage: "plus") }
                    .sakamotoInspectTag("ConfigurationImport")
                    .disabled(model.importing)
                if let payloadError { Text(payloadError).font(.footnote).foregroundStyle(.primary) }
                if let error = model.importError {
                    Text(error).font(.footnote).foregroundStyle(.primary)
                }
            }
            Section("Manage") {
                NavigationLink {
                    RoutingRulesView(store: model.store) {
                        List { policySection }
                            .listStyle(.insetGrouped)
                            .navigationTitle("Custom overrides")
                    }
                } label: { Label("Routing rules", systemImage: "arrow.triangle.branch") }
                NavigationLink { RegionalDNSView(store: model.store) } label: { Label("Regional DNS", systemImage: "network") }
                NavigationLink { ProxyGroupsView(store: model.store) } label: { Label("Proxy groups", systemImage: "square.stack.3d.up") }
                NavigationLink { ProxyChainView(store: model.store) } label: { Label("Proxy chain", systemImage: "point.3.connected.trianglepath.dotted") }
                NavigationLink { ExperimentView(model: settings) } label: {
                    HStack {
                        Label("Automatic learning", systemImage: "wand.and.stars")
                        Spacer()
                        Text(learningSummary).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    NodesSourcesView(model: model)
                } label: {
                    HStack {
                        Label("Nodes & sources", systemImage: "network")
                        Spacer()
                        Text("\(model.store.nodesSources.nodes.count) nodes").foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                NavigationLink {
                    SettingsView(model: settings, sync: sync, s3: s3, commanding: nil, sourcesOnly: true)
                } label: {
                    Label("Sync sources", systemImage: "arrow.triangle.2.circlepath")
                }
            } footer: { Text("Keep sources aligned with your Mac or cloud storage.") }
            Section {
                Button {
                    Task { await model.regenerateAndApply() }
                } label: {
                    HStack {
                        Text(model.store.applying ? "Applying…" : "Apply changes")
                        if model.store.applying { Spacer(); ProgressView() }
                    }
                }
                .sakamotoInspectTag("ConfigurationApply")
                .disabled(model.store.applying || model.store.generating || model.store.configState == .clean || (!model.store.canConnect && !model.store.canGenerate))
                if let lastAction = model.store.lastAction {
                    Text(lastAction).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } footer: { Text("Builds the configuration and starts or reloads the VPN. Active connections may be interrupted.") }
            Section {
                NavigationLink("Advanced") { advancedConfiguration }
            }
        }
        .navigationTitle("Config")
        .sakamotoRootPage()
        .sheet(isPresented: $showClipboardImport, onDismiss: {
            clipboardDraft = ""
            routePendingImport()
        }) {
            NavigationStack {
                Form {
                    PasteButton(payloadType: String.self) { strings in
                        clipboardDraft = strings.first ?? ""
                        payloadError = nil
                    }
                    .accessibilityLabel("Paste source text")
                    TextEditor(text: $clipboardDraft)
                        .frame(minHeight: 160)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Source text")
                    if let payloadError { Text(payloadError).font(.footnote) }
                }
                .navigationTitle("Import text")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { pendingImport = nil; showClipboardImport = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") {
                            do {
                                pendingImport = try ImportPayload.detect(clipboardDraft)
                                payloadError = nil
                                showClipboardImport = false
                            } catch {
                                pendingImport = nil
                                payloadError = "No supported configuration or link found"
                            }
                        }.disabled(clipboardDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: $showScanner, onDismiss: processScannedImport) {
            QRScannerView { code in
                do { pendingImport = try ImportPayload.detect(code); payloadError = nil }
                catch { pendingImport = nil; payloadError = "No supported configuration or link found" }
                showScanner = false
            }
        }
        .confirmationDialog("Import link as", isPresented: $showURLKind, titleVisibility: .visible) {
            Button("Configuration") {
                model.beginURLImport(pendingImport?.text ?? "")
                pendingImport = nil
                showURLImport = true
            }
            Button("Subscription") {
                model.beginSubscription(pendingImport?.text ?? "")
                pendingImport = nil
            }
            Button("Cancel", role: .cancel) { pendingImport = nil }
        }
        .confirmationDialog("Import configuration?", isPresented: $confirmTextImport, titleVisibility: .visible) {
            Button("Import") { commitTextImport() }
            Button("Cancel", role: .cancel) { pendingImport = nil }
        } message: {
            Text("Save locally. The running tunnel keeps its current configuration until you apply the change.")
        }
        .fileImporter(
            isPresented: $model.showFileImporter,
            allowedContentTypes: [.data, .plainText, .json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.importFromFile(at: url)
            }
        }
        .sheet(isPresented: $showURLImport, onDismiss: model.cancelURLImport) {
            NavigationStack {
                Form {
                    TextField("Shadowrocket .conf URL", text: $model.importURLText)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let error = model.importError { Text(error).font(.footnote).foregroundStyle(.primary) }
                }
                .navigationTitle("Import from URL")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancelURLImport(); showURLImport = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(model.importing ? "Importing…" : "Import") {
                            Task { if await model.importFromURL() { showURLImport = false } }
                        }.disabled(model.importing || model.importURLText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showEditor) {
            NavigationStack {
                Form {
                    TextEditor(text: $model.draft).font(.footnote.monospaced()).frame(minHeight: 300)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let error = model.editorError { Text(error).foregroundStyle(.primary) }
                }
                .navigationTitle("Generated config")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showEditor = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { model.saveDraft(); if model.editorError == nil { showEditor = false } }
                    }
                }
            }
        }
        .confirmationDialog("Add sources", isPresented: $showImportOptions, titleVisibility: .visible) {
            Button("From Files…") { model.importNodesFile = false; model.showFileImporter = true }
            Button("From URL…") { model.beginURLImport(); showURLImport = true }
            Button("From clipboard…") {
                pendingImport = nil; payloadError = nil; clipboardDraft = ""; showClipboardImport = true
            }
            Button("Scan QR code") { pendingImport = nil; showScanner = true }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $model.showAddPolicy) { addPolicySheet }
        .sheet(isPresented: $model.showAddNode) { addNodeSheet }
        .sheet(isPresented: $model.showAddSubscription, onDismiss: model.clearSubscriptionDraft) { addSubscriptionSheet }
        .onChange(of: model.store.selectedProfileID) { _ in
            model.importError = nil
            model.cancelURLImport()
            model.clearSubscriptionDraft()
            model.showAddSubscription = false
            showURLImport = false
            pendingImport = nil
        }
        // Second-click confirmations (TUI: deletion requires confirmation).
        .confirmationDialog(
            "Remove policy rule?", isPresented: Binding(
                get: { model.pendingPolicyDeletion != nil },
                set: { if !$0 { model.pendingPolicyDeletion = nil } }
            ), titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let rule = model.pendingPolicyDeletion { model.removePolicyRule(rule) }
                model.pendingPolicyDeletion = nil
            }
        } message: {
            Text(model.pendingPolicyDeletion.map { "\($0.match) → \($0.action)" } ?? "")
        }
    }

    private func processScannedImport() {
        guard pendingImport != nil else { return }
        routePendingImport()
    }

    private func routePendingImport() {
        guard let candidate = pendingImport else { return }
        switch candidate.kind {
        case .node:
            var error: NSError?
            _ = MobilecoreParseShareLink(candidate.text, &error)
            guard error == nil else { payloadError = "Invalid node link"; pendingImport = nil; return }
            model.newNodeLink = candidate.text
            model.nodeFormError = nil
            pendingImport = nil
            model.showAddNode = true
        case .url: showURLKind = true
        case .generatedConfig, .conf: confirmTextImport = true
        }
    }

    private func commitTextImport() {
        guard let candidate = pendingImport else { return }
        defer { pendingImport = nil }
        do {
            if candidate.kind == .generatedConfig {
                var error: NSError?
                _ = MobilecoreValidateConfigJSON(candidate.text, &error)
                if let error { throw error }
                try model.store.installProfile(TunnelProfile(name: "Clipboard configuration", config: candidate.text))
                model.draft = model.store.content
            } else {
                try model.importContent(candidate.text, displaySource: "Clipboard or QR code")
                model.importError = nil
            }
            payloadError = nil
        } catch { payloadError = TunnelDiagnostics.sanitized(error.localizedDescription) + " The saved configuration was kept." }
    }

    // MARK: State

    private var stateSection: some View {
        Section {
            HStack {
                Text("Config state")
                Spacer()
                Text(model.store.configState.rawValue)
                    .foregroundStyle(model.store.configState == .clean ? Color.primary : Color.secondary)
            }
            if let lastAction = model.store.lastAction {
                Text(lastAction)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("State")
        } footer: {
            Text("Modified configs need Regenerate, then the provider reload to apply. TUN running is not network reachable — Home shows the probed phase.")
        }
    }

    // MARK: Import config

    private var importSection: some View {
        Section {
            if let imported = model.store.importedSource {
                HStack {
                    Text("Last working import")
                    Spacer()
                    Text(imported.displaySource)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let report = try? ConfigModel.parseImportSummary(imported.content) {
                    importReportRows(report)
                }
            }
            if let error = model.importError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.primary)
            }
            Button("Import configuration…") { showImportOptions = true }.disabled(model.importing)
        } header: {
            Text("Import config")
        } footer: {
            Text("Rules use the shared parser. Generate combines local includes, fetches remote rule lists and compiles the runtime on this device. Missing local includes keep the previous configuration.")
        }
    }

    private func importReportRows(_ report: ConfigModel.ImportSummary) -> some View {
        Group {
            LabeledRow("Rules", "\(report.totalRules) (proxy \(report.proxyRules) · direct \(report.directRules) · reject \(report.rejectRules))")
            if !report.finalTarget.isEmpty {
                LabeledRow("Final", report.finalTarget)
            }
            if report.hostCount > 0 {
                LabeledRow("[Host] overrides", "\(report.hostCount)")
            }
            if !report.dnsResolvers.isEmpty {
                LabeledRow("DNS resolvers", report.dnsResolvers.joined(separator: ", "))
            }
            ForEach(report.includesPending, id: \.self) { Text("Include pending: \(SecretMasking.maskSource($0))").font(.footnote) }
            ForEach(report.ruleSetsPending, id: \.self) { Text("RULE-SET pending: \(SecretMasking.maskSource($0))").font(.footnote) }
            ForEach(report.unsupported, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    // MARK: Policy

    private var policySection: some View {
        Section {
            ForEach(model.store.policy.rules) { rule in
                HStack {
                    Button { model.beginPolicyRule(rule) } label: {
                        HStack {
                            Text(rule.match).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(rule.action).font(.caption.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(actionColor(rule.action).opacity(0.15), in: Capsule())
                                .foregroundStyle(actionColor(rule.action))
                        }
                    }.buttonStyle(.borderless).accessibilityIdentifier("PolicyRule-" + rule.id)
                    Button(role: .destructive) { model.pendingPolicyDeletion = rule } label: {
                        Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                    }.buttonStyle(.borderless).accessibilityLabel("Delete policy rule")
                }
            }
            .onDelete { offsets in
                for index in offsets where index < model.store.policy.rules.count {
                    model.pendingPolicyDeletion = model.store.policy.rules[index]
                }
            }
            Button("Add rule…") { model.beginPolicyRule() }
        } header: {
            Text("Policy")
        } footer: {
            Text("Choose an exact domain or include all subdomains. URLs use the host only. Generate includes these rules; Apply activates them.")
        }
    }

    private var addPolicySheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Match type", selection: $model.newPolicyType) {
                        ForEach(PolicyMatchType.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.menu).accessibilityIdentifier("PolicyMatchType")
                    LabeledContent("Match value") {
                        TextField("aihubmix.com", text: $model.newPolicyMatch, axis: .vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("PolicyMatchValue")
                    }
                } footer: { Text(model.newPolicyType.help) }
                Picker("Action", selection: $model.newPolicyAction) {
                    ForEach(["proxy", "direct", "reject"], id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.segmented)
                if let error = model.policyFormError {
                    Text(error).font(.footnote).foregroundStyle(.primary)
                }
            }
            .navigationTitle(model.editingPolicyRule == nil ? "Add policy rule" : "Edit policy rule")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.showAddPolicy = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.editingPolicyRule == nil ? "Add" : "Save") { model.addPolicyRule() }
                        .disabled(model.newPolicyMatch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.store.generating || model.store.applying)
                        .accessibilityIdentifier("PolicySave")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Nodes & sources

    private var addNodeSheet: some View {
        NavigationStack {
            Form {
                TextField("vless://… / vmess://… / hy2://… / tuic://…", text: $model.newNodeLink, axis: .vertical)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let error = model.nodeFormError {
                    Text(error).font(.footnote).foregroundStyle(.primary)
                }
            }
            .navigationTitle("Add manual node")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.showAddNode = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { model.addNode() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var addSubscriptionSheet: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $model.newSubscriptionName)
                TextField("https://subscription URL", text: $model.newSubscriptionURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Format", selection: $model.newSubscriptionFormat) {
                    ForEach(StagedSubscription.formats, id: \.self) { Text($0).tag($0) }
                }
                if let error = model.subscriptionFormError {
                    Text(error).font(.footnote).foregroundStyle(.primary)
                }
            }
            .navigationTitle("Add subscription source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.showAddSubscription = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { model.addSubscription() }
                        .disabled(model.newSubscriptionName.isEmpty || model.newSubscriptionURL.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var advancedConfiguration: some View {
        List {
            if !model.store.confSources.isEmpty {
                Section("Rules") {
                    Picker("Rule source", selection: Binding(get: { model.store.sourceBundle.mainConf }, set: { name in
                        do { try model.store.selectConfSource(name); model.importError = nil }
                        catch { model.importError = TunnelDiagnostics.sanitized(error.localizedDescription) }
                    })) {
                        Text("Choose rule source").tag("")
                        ForEach(model.store.confSources, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.menu)
                }
            }
            Section {
                if let message = model.store.generationUpgradeMessage { Text(message).font(.footnote) }
                Button("Generate without connecting") {
                    let profileID = model.store.selectedProfileID
                    Task {
                        do {
                            try await model.store.generateFromSources()
                            guard model.store.selectedProfileID == profileID else { return }
                            model.draft = model.store.content
                            model.importError = nil
                        } catch {
                            guard model.store.selectedProfileID == profileID else { return }
                            model.importError = TunnelDiagnostics.sanitized(error.localizedDescription)
                        }
                    }
                }.disabled(!model.store.canGenerate || model.store.applying)
                Button("Edit configuration JSON…") { model.draft = model.store.content; showEditor = true }
                NavigationLink("Import details") { List { importSection }.navigationTitle("Import details") }
            }
            Section("Diagnostics") {
                LabeledRow("Config state", model.store.configState.rawValue)
                if let failure = TunnelDiagnostics.latest() { Text("\(failure.stage): \(failure.message)").font(.footnote) }
                if let failure = TunnelDiagnostics.latestControlFailure() {
                    Text("Last control error (\(failure.stage)): \(failure.message)").font(.footnote)
                }
                if let observation = TunnelDiagnostics.latestControlExecution() {
                    Text("Last control: \(observation.detail) · \(observation.stage)").font(.footnote)
                    Text("\(observation.host) (PID \(observation.processID)) · \(observation.date.formatted())").font(.footnote)
                }
                if let observation = TunnelDiagnostics.latestControlProfileRead() {
                    Text("\(observation.detail) · \(observation.host) · \(observation.date.formatted())").font(.footnote)
                }
                if let error = model.importError { Text(error).font(.footnote) }
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Generate / Apply

    // MARK: Advanced (raw generated config)

    private var advancedSection: some View {
        Section {
            if let error = model.editorError {
                Text(error).font(.footnote).foregroundStyle(.primary)
            }
            Button("Edit generated configuration…") { model.draft = model.store.content; showEditor = true }
        } header: {
            Text("sing-box config (advanced)")
        } footer: {
            Text("Endpoints/outbounds JSON produced by the host generator. The Tailscale auth key is injected from the Keychain at start time and is never stored in this text. Saving runs a structural check; Apply also validates with Libbox.")
        }
    }

    private var learningSummary: String {
        switch settings.store.experimentSettings.mode {
        case .auto: return "Auto"
        case .on: return "On"
        case .off: return "Off"
        }
    }

    private func actionColor(_ action: String) -> Color {
        switch action {
        case "proxy": return .blue
        case "direct": return .primary
        case "reject": return .primary
        default: return .secondary
        }
    }
}

struct LabeledRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
