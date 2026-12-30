import Foundation
import SwiftUI
import Libbox
import SakamotoKit

protocol S3SyncRequesting: Sendable {
    func cancel()
    func conflictETag() -> String
    func conflictNamesJSON() -> String
    func conflictSnapshotJSON() -> String
    func run(_ settings: String, credentials: String, local: String, baseline: String) throws -> String
    func runWithChoice(_ settings: String, credentials: String, local: String, baseline: String, choice: String, reviewedETag: String) throws -> String
    func runWithResolution(_ settings: String, credentials: String, local: String, baseline: String, resolutionJSON: String, reviewedETag: String) throws -> String
}

private struct LiveS3SyncRequest: S3SyncRequesting, @unchecked Sendable {
    let raw: MobilecoreS3SyncRequest
    func cancel() { raw.cancel() }
    func conflictETag() -> String { raw.conflictETag() }
    func conflictNamesJSON() -> String { raw.conflictNamesJSON() }
    func conflictSnapshotJSON() -> String { raw.conflictSnapshotJSON() }
    func run(_ settings: String, credentials: String, local: String, baseline: String) throws -> String {
        var error: NSError?
        let result = raw.run(settings, credentials: credentials, local: local, baseline: baseline, error: &error)
        if let error { throw error }
        return result
    }
    func runWithChoice(_ settings: String, credentials: String, local: String, baseline: String, choice: String, reviewedETag: String) throws -> String {
        var error: NSError?
        let result = raw.run(withChoice: settings, credentials: credentials, local: local, baseline: baseline, choice: choice, reviewedETag: reviewedETag, error: &error)
        if let error { throw error }
        return result
    }
    func runWithResolution(_ settings: String, credentials: String, local: String, baseline: String, resolutionJSON: String, reviewedETag: String) throws -> String {
        var error: NSError?
        let result = raw.run(withResolution: settings, credentials: credentials, local: local, baseline: baseline, resolutionJSON: resolutionJSON, reviewedETag: reviewedETag, error: &error)
        if let error { throw error }
        return result
    }
}

@MainActor
final class S3SyncModel: ObservableObject {
    @Published var settings: S3SyncSettings {
        didSet { if settings != oldValue { activeRequest?.cancel() } }
    }
    private struct ReviewedConflict: Equatable {
        let profileID: String?
        let effectiveSettingsJSON: String
        let localJSON: String
        let remoteETag: String
        let names: [String]
        let snapshot: SyncConflictSnapshot
    }
    private var activeRequest: S3SyncRequesting?
    private var editingOriginal: S3SyncCredentials?
    private var savedSettings: S3SyncSettings
    private var reviewedConflict: ReviewedConflict?
    @Published private(set) var syncing = false
    @Published private(set) var notice = "Not synced yet"
    @Published private(set) var conflictNames: [String] = []
    @Published private(set) var conflictSnapshot: SyncConflictSnapshot?
    @Published var activeConflictSheet: SyncConflictSheetPresentation?
    var hasConflict: Bool { !conflictNames.isEmpty }
    var isActiveConfURLManaged: Bool { store.isRemoteConfSource }
    private let store: ConfigStore
    private let defaults: UserDefaults
    private let vault: TailscaleAuthKeyStoring
    private let makeRequest: @Sendable () -> S3SyncRequesting?
    private let settingsKey = "sakamoto.s3.settings"
    private var baselineKey: String { "sakamoto.s3.baseline." + (store.selectedProfileID ?? "unassigned") }

    init(store: ConfigStore, defaults: UserDefaults = .standard,
         vault: TailscaleAuthKeyStoring = TailscaleKeychainStore(account: "s3-sync-credentials"),
         makeRequest: @escaping @Sendable () -> S3SyncRequesting? = { MobilecoreNewS3SyncRequest().map(LiveS3SyncRequest.init) }) {
        self.vault = vault
        self.store = store
        self.defaults = defaults
        self.makeRequest = makeRequest
        let saved = defaults.data(forKey: settingsKey).flatMap { try? JSONDecoder().decode(S3SyncSettings.self, from: $0) } ?? S3SyncSettings()
        savedSettings = saved
        settings = saved
    }

    private func savedCredentials() throws -> S3SyncCredentials {
        guard let raw = try vault.readAuthKey() else { return S3SyncCredentials() }
        return try JSONDecoder().decode(S3SyncCredentials.self, from: Data(raw.utf8))
    }

    func beginCredentialEdit() -> S3SyncCredentials? {
        do {
            editingOriginal = try savedCredentials()
        } catch {
            editingOriginal = nil
            notice = "Could not read S3 credentials. Try again."
        }
        return editingOriginal
    }

    func endCredentialEdit() { editingOriginal = nil }
    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    @discardableResult func saveSettings(credentials candidate: S3SyncCredentials? = nil) -> Bool {
        do {
            let raw = try json(settings)
            var error: NSError?
            MobilecoreValidateS3SettingsJSON(raw, &error)
            if let error { throw error }
            if let candidate {
                guard let original = editingOriginal, try savedCredentials() == original else {
                    throw AppSetupError("Reopen the credential editor before saving.")
                }
                try vault.storeAuthKey(try json(candidate))
                endCredentialEdit()
            }
            if settings != savedSettings {
                reviewedConflict = nil
                conflictNames = []
                conflictSnapshot = nil
                activeConflictSheet = nil
            }
            defaults.set(Data(raw.utf8), forKey: settingsKey)
            savedSettings = settings
            notice = "S3 settings saved"
            return true
        } catch {
            settings = savedSettings
            notice = "Could not save S3 settings: \(error.localizedDescription)"
            return false
        }
    }
    private func effectiveSettings(for configured: S3SyncSettings) -> S3SyncSettings {
        var effective = configured
        // HTTPS URL rule configs stay owned by the URL importer on this device
        // (docs/s3-sync.md), matching macOS and Android.
        if store.isRemoteConfSource {
            effective.includeConf = false
        }
        return effective
    }
    private func export() throws -> SourceBundle {
        var bundle = store.sourceBundle
        // S3's contract is conf/<relative path>, whereas iCloud preserves
        // runtime-relative names. Normalize each .conf key individually so a
        // profile holding both local and conf/-prefixed imports never produces
        // conf/conf/... or drops a tracked path.
        var normalizedFiles: [String: String] = [:]
        let activeMain = bundle.mainConf
        for (name, content) in bundle.files.sorted(by: { $0.key < $1.key }) {
            if name.lowercased().hasSuffix(".conf") {
                let s3Name = name.hasPrefix("conf/") ? name : "conf/" + name
                if normalizedFiles[s3Name] == nil || name == activeMain {
                    normalizedFiles[s3Name] = content
                }
            } else {
                normalizedFiles[name] = content
            }
        }
        bundle.files = normalizedFiles
        if !bundle.mainConf.isEmpty && !bundle.mainConf.hasPrefix("conf/") {
            bundle.mainConf = "conf/" + bundle.mainConf
        }
        return bundle
    }
    private static func adoptPaths(in incoming: SourceBundle, matching previous: SourceBundle) -> SourceBundle {
        var bundle = incoming
        let previousConfs = previous.files.keys.filter { $0.lowercased().hasSuffix(".conf") }
        let prefersUnprefixed = previousConfs.isEmpty || previousConfs.contains(where: { !$0.hasPrefix("conf/") })
        func localName(for s3Name: String) -> String {
            guard s3Name.hasPrefix("conf/") else { return s3Name }
            let stripped = String(s3Name.dropFirst(5))
            if previous.files[s3Name] != nil && (previous.files[stripped] == nil || previous.mainConf == s3Name) {
                return s3Name
            }
            if previous.files[stripped] != nil {
                return stripped
            }
            return prefersUnprefixed ? stripped : s3Name
        }
        var mapped: [String: String] = [:]
        for (name, body) in bundle.files.sorted(by: { $0.key < $1.key }) {
            mapped[localName(for: name)] = body
        }
        bundle.files = mapped
        if !bundle.mainConf.isEmpty {
            bundle.mainConf = localName(for: bundle.mainConf)
        }
        return bundle
    }
    private static func decodeConflictNames(_ raw: String) -> [String] {
        guard !raw.isEmpty, let list = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return [] }
        return list.filter { !$0.isEmpty }
    }
    private static func decodeConflictSnapshot(_ raw: String, fallbackNames: [String], localBundle: SourceBundle) -> SyncConflictSnapshot {
        if !raw.isEmpty,
           let payload = try? JSONDecoder().decode(S3ConflictSnapshotPayload.self, from: Data(raw.utf8)),
           !payload.files.isEmpty {
            return payload.toSnapshot(remoteLabel: "S3")
        }
        let files = fallbackNames.map { name in
            SyncConflictFile(name: name, localContent: localBundle.files[name], remoteContent: nil)
        }
        return SyncConflictSnapshot(remoteLabel: "S3", files: files)
    }

    func validateEditedFile(name: String, content: String) -> String? {
        var error: NSError?
        MobilecoreValidateSourceFile(name, content, &error)
        if let error {
            return TunnelDiagnostics.sanitized(error.localizedDescription)
        }
        return nil
    }

    func validateResolutionPlan(_ plan: SyncConflictResolutionPlan) -> String? {
        guard let snapshot = conflictSnapshot else {
            return "No active S3 sync conflict to resolve."
        }
        guard plan.isComplete(for: snapshot) else {
            return "Choose how to resolve every conflicting item before syncing."
        }
        for file in snapshot.files {
            if case .custom(let content) = plan.files[file.name],
               let message = validateEditedFile(name: file.name, content: content) {
                return "\(file.name): \(message)"
            }
        }
        guard var candidate = try? export() else {
            return "Could not read local sources for validation."
        }
        var remoteAllowedIncludes = Set<String>()
        for file in snapshot.files {
            if file.name.lowercased().hasSuffix(".conf"),
               let remoteBody = file.remoteContent,
               let refs = try? ICloudSyncConf.localIncludes(ofConfContent: Data(remoteBody.utf8)) {
                let parent = (file.name as NSString).deletingLastPathComponent
                for ref in refs {
                    remoteAllowedIncludes.insert(parent.isEmpty ? ref : parent + "/" + ref)
                }
            }
            switch plan.files[file.name] {
            case .useDevice:
                if let local = file.localContent { candidate.files[file.name] = local }
                else { candidate.files.removeValue(forKey: file.name) }
            case .useCloud:
                if let remote = file.remoteContent { candidate.files[file.name] = remote }
                else { candidate.files.removeValue(forKey: file.name) }
            case .custom(let text):
                candidate.files[file.name] = text
            case .delete:
                candidate.files.removeValue(forKey: file.name)
            case nil:
                return "Choose how to resolve \(file.name)."
            }
        }
        if snapshot.mainConfConflict != nil, let selectedMain = plan.selectedMainConf {
            let trimmed = selectedMain.trimmingCharacters(in: .whitespacesAndNewlines)
            candidate.mainConf = trimmed.isEmpty ? "" : (trimmed.hasPrefix("conf/") ? trimmed : "conf/" + trimmed)
        } else if !candidate.mainConf.isEmpty,
                  candidate.files[candidate.mainConf] == nil,
                  let mainEntry = snapshot.files.first(where: { $0.name == candidate.mainConf }),
                  mainEntry.remoteContent == nil {
            // Remote already removed or replaced local mainConf without a 3-way main_conf
            // conflict (base.mainConf == local.mainConf); accepting that removal is valid.
            candidate.mainConf = ""
        }
        if !candidate.mainConf.isEmpty {
            guard candidate.files[candidate.mainConf] != nil else {
                return "The selected active rule file (\(candidate.mainConf)) is missing or marked for deletion."
            }
            // Verify relative includes locally except children already referenced
            // by the remote copy that may reside in non-conflicting remote files.
            var queue = [candidate.mainConf]
            var visited = Set<String>()
            while let current = queue.popLast() {
                guard visited.insert(current).inserted else { continue }
                guard let body = candidate.files[current] else {
                    if remoteAllowedIncludes.contains(current) { continue }
                    return "Missing included rule file: \(current)"
                }
                if let refs = try? ICloudSyncConf.localIncludes(ofConfContent: Data(body.utf8)) {
                    let parent = (current as NSString).deletingLastPathComponent
                    for ref in refs {
                        let child = parent.isEmpty ? ref : parent + "/" + ref
                        let normalized = child.hasPrefix("conf/") ? child : "conf/" + child
                        queue.append(normalized)
                    }
                }
            }
        }
        return nil
    }

    func openConflictResolver() {
        guard let snapshot = conflictSnapshot else { return }
        if var existing = activeConflictSheet {
            existing.snapshot = snapshot
            activeConflictSheet = existing
        } else {
            activeConflictSheet = SyncConflictSheetPresentation(snapshot: snapshot)
        }
    }

    func resolveConflict(_ plan: SyncConflictResolutionPlan) {
        if let validationError = validateResolutionPlan(plan) {
            notice = "S3 sync: \(validationError)"
            return
        }
        syncNow(resolutionPlan: plan)
    }

    func syncNow(conflictChoice: S3ConflictChoice? = nil) {
        syncNow(conflictChoice: conflictChoice, resolutionPlan: nil)
    }

    private func syncNow(conflictChoice: S3ConflictChoice? = nil, resolutionPlan: SyncConflictResolutionPlan?) {
        guard !syncing else { return }
        guard settings.enabled else { notice = "Enable S3 sync first"; return }
        do {
            try store.ensureSourceProfile()
            guard settings == savedSettings else { throw AppSetupError("Save your S3 settings before syncing.") }
            let userSettingsJSON = try json(settings)
            let effectiveSettingsJSON = try json(effectiveSettings(for: settings))
            let credentialsJSON = try json(savedCredentials())
            let localBundle = try export()
            let localJSON = try json(localBundle)
            let baseline = defaults.string(forKey: baselineKey) ?? ""
            let profileID = store.selectedProfileID
            let sourcesBefore = store.sourceBundle
            let capturedBaselineKey = baselineKey
            var activeChoice = conflictChoice
            var activeResolutionJSON: String?
            var reviewedETag = ""
            var staleLocalChoice = false
            let attemptedResolution = conflictChoice != nil || resolutionPlan != nil
            if attemptedResolution {
                if let reviewed = reviewedConflict,
                   reviewed.profileID == profileID,
                   reviewed.effectiveSettingsJSON == effectiveSettingsJSON,
                   reviewed.localJSON == localJSON,
                   !reviewed.remoteETag.isEmpty {
                    reviewedETag = reviewed.remoteETag
                    if let resolutionPlan {
                        activeResolutionJSON = try json(resolutionPlan.s3Payload(for: reviewed.snapshot))
                    }
                } else {
                    // Local sources or scope changed after review; re-run a
                    // non-destructive review pass instead of overwriting.
                    activeChoice = nil
                    activeResolutionJSON = nil
                    staleLocalChoice = true
                }
            }
            guard let request = makeRequest() else { throw AppSetupError("Could not start S3 sync") }
            // Selection and source edits both publish a new profile snapshot. Cancel
            // synchronously so a pending GET cannot turn into an obsolete PUT.
            let profileChanges = store.$profiles.dropFirst().sink { _ in request.cancel() }
            activeRequest = request
            syncing = true
            Task {
                defer { profileChanges.cancel(); activeRequest = nil; syncing = false }
                do {
                    let raw = try await Task.detached {
                        if let activeResolutionJSON {
                            return try request.runWithResolution(
                                effectiveSettingsJSON,
                                credentials: credentialsJSON,
                                local: localJSON,
                                baseline: baseline,
                                resolutionJSON: activeResolutionJSON,
                                reviewedETag: reviewedETag
                            )
                        }
                        if let activeChoice {
                            return try request.runWithChoice(
                                effectiveSettingsJSON,
                                credentials: credentialsJSON,
                                local: localJSON,
                                baseline: baseline,
                                choice: activeChoice.rawValue,
                                reviewedETag: reviewedETag
                            )
                        }
                        return try request.run(effectiveSettingsJSON, credentials: credentialsJSON, local: localJSON, baseline: baseline)
                    }.value
                    profileChanges.cancel()
                    let response = try JSONDecoder().decode(S3SyncResponse.self, from: Data(raw.utf8))
                    guard store.selectedProfileID == profileID,
                          try json(export()) == localJSON,
                          try json(settings) == userSettingsJSON,
                          try json(effectiveSettings(for: settings)) == effectiveSettingsJSON else {
                        throw AppSetupError("Local sources changed during sync; retry without overwriting")
                    }
                    var bundle = Self.adoptPaths(in: response.bundle, matching: sourcesBefore)
                    for (name, body) in sourcesBefore.files where !(response.downloads ?? []).contains(name) && bundle.files[name] != nil && (name == "policy.json" || name == "subscriptions.json" || name == AutomaticGroupSources.fileName) {
                        bundle.files[name] = body
                    }
                    try store.adoptSourceBundle(bundle)
                    defaults.set(try json(response.baseline), forKey: capturedBaselineKey)
                    reviewedConflict = nil
                    conflictNames = []
                    conflictSnapshot = nil
                    activeConflictSheet = nil
                    notice = "Synced \((response.downloads ?? []).count) source files" + (response.uploaded ? "; uploaded changes" : "")
                } catch {
                    let names = Self.decodeConflictNames(request.conflictNamesJSON())
                    let remoteETag = request.conflictETag()
                    if !names.isEmpty {
                        let snap = Self.decodeConflictSnapshot(
                            request.conflictSnapshotJSON(),
                            fallbackNames: names,
                            localBundle: localBundle
                        )
                        conflictNames = names
                        conflictSnapshot = snap
                        if activeConflictSheet != nil {
                            activeConflictSheet?.snapshot = snap
                        }
                        reviewedConflict = ReviewedConflict(
                            profileID: profileID,
                            effectiveSettingsJSON: effectiveSettingsJSON,
                            localJSON: localJSON,
                            remoteETag: remoteETag,
                            names: names,
                            snapshot: snap
                        )
                        if staleLocalChoice || attemptedResolution {
                            notice = "The files changed since your last review. Choose which versions to keep again."
                        } else {
                            notice = "S3 sync: \(error.localizedDescription)"
                        }
                    } else if attemptedResolution, reviewedConflict != nil {
                        if error.localizedDescription.contains("remote bundle changed during sync") {
                            reviewedConflict = nil
                            conflictNames = []
                            conflictSnapshot = nil
                            activeConflictSheet = nil
                            notice = "The remote files changed during sync. Tap Sync now to load the latest state."
                        } else {
                            // Preserve the active conflict snapshot on transient or validation
                            // errors so the user does not lose manual edits in the sheet.
                            notice = "S3 sync: \(error.localizedDescription)"
                        }
                    } else {
                        reviewedConflict = nil
                        conflictNames = []
                        conflictSnapshot = nil
                        activeConflictSheet = nil
                        notice = "S3 sync: \(error.localizedDescription)"
                    }
                }
            }
        } catch { notice = "S3 sync: \(error.localizedDescription)" }
    }
}
