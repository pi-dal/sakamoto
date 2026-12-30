import Foundation
import SwiftUI
import Libbox
import SakamotoKit

// App-side owner of the iCloud sync feature (Settings → Sync sources to
// iCloud). Composition layer only:
//
//   * settings state  — persisted in UserDefaults (sakamoto.icloud.sync
//                       settings) and mirrored into the SakamotoKit
//                       ICloudSyncStore actor;
//   * payload staging — built from the shared ConfigStore staging state
//                       (nodes.txt / policy.json / subscriptions.json /
//                       conf/<file>.conf); nothing here reads arbitrary disk
//                       paths, so the sync scope can never silently widen;
//   * adoption        — downloads are validated through the SAME Go bridge
//                       entry points the Config tab uses (ParseShareLink,
//                       ParseConfContentJSON) and committed through the
//                       store's existing commit* methods, so synced data can
//                       never bypass the validation every manual import
//                       goes through.
//
// NEVER synced (enforced twice: payload construction + the store's
// allowlist): generated sing-box config content, Tailscale auth key
// (Keychain-only), API secrets, .srs, logs, sockets, the baseline state.

@MainActor
final class ICloudSyncModel: ObservableObject {

    static let settingsKey = "sakamoto.icloud.sync.settings"

    @Published private(set) var settings: ICloudSyncSettings
    @Published private(set) var status: ICloudSyncStatus = .disabled
    @Published private(set) var syncing = false
    @Published private(set) var notice: String?
    @Published private(set) var conflictSnapshot: SyncConflictSnapshot?
    @Published var activeConflictSheet: SyncConflictSheetPresentation?
    /// Additional source paths as an editable single string (one per line).
    @Published var additionalPathsDraft: String = ""
    @Published private(set) var directoryLabel = "Choose iCloud Drive folder"
    @Published private(set) var directoryLocation = "No shared folder selected"
    var hasSyncDirectory: Bool { selectedDirectory != nil }
    private static let bookmarkKey = "sakamoto.icloud.sync.directory.bookmark"
    private var selectedDirectory: URL?

    private let store: ConfigStore
    private let syncStore: ICloudSyncStore
    private let localDirectory: URL
    private let defaults: UserDefaults
    private let cloudFilesystem: ICloudFilesystem
    private let accessDirectory: (URL) -> Bool
    private let releaseDirectory: (URL) -> Void

    init(store: ConfigStore,
         defaults: UserDefaults = .standard,
         container: ICloudContainer = UbiquityICloudContainer(),
         clock: ICloudSyncClock = ICloudSystemClock(),
         cloudFilesystem: ICloudFilesystem = CloudFilesystem(),
         accessDirectory: @escaping (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
         releaseDirectory: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }) {
        self.cloudFilesystem = cloudFilesystem
        self.accessDirectory = accessDirectory
        self.releaseDirectory = releaseDirectory
        self.store = store
        self.defaults = defaults
        if let bookmark = defaults.data(forKey: Self.bookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale), !stale {
                selectedDirectory = url
                directoryLabel = url.lastPathComponent
                directoryLocation = "Selected folder"
            } else {
                directoryLabel = "Choose folder again"
                directoryLocation = "Folder access needs authorization"
            }
        }
        let restored: ICloudSyncSettings
        if let data = defaults.data(forKey: Self.settingsKey),
           let decoded = ICloudSyncSettings.decode(data) {
            restored = decoded
        } else {
            restored = ICloudSyncSettings()
        }
        let localDirectory = Self.makeLocalDirectory(defaults: defaults)
        self.localDirectory = URL(fileURLWithPath: localDirectory, isDirectory: true)
        self.settings = restored
        self.additionalPathsDraft = restored.additionalSourcePaths.joined(separator: "\n")
        self.syncStore = ICloudSyncStore(
            settings: restored,
            localFilesystem: LocalFilesystem(),
            cloudFilesystem: cloudFilesystem,
            container: container,
            clock: clock,
            localDirectory: localDirectory,
        )
        _ = prepareLocalDirectory()
    }

    /// Protect the digest store and retire the private cache used by older versions.
    private func prepareLocalDirectory() -> Bool {
        do {
            let fm = FileManager.default
            var directory = localDirectory
            guard try !LocalFilesystem().isSymbolicLink(atPath: directory.path) else {
                throw ICloudSyncError.symlinkRefused(directory.path)
            }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try directory.setResourceValues(attributes)
            let legacyCache = directory.appendingPathComponent("sources")
            do { try fm.removeItem(at: legacyCache) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return true
        } catch {
            status = .failed(Date(), "Could not protect local sync storage. Unlock this device and retry.")
            return false
        }
    }

    /// App-support directory for the local digest store.
    static func makeLocalDirectory(defaults: UserDefaults) -> String {
        #if DEBUG
        if let override = defaults.string(forKey: "sakamoto.icloud.sync.localdir"),
           !override.isEmpty {
            return override
        }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("sakamoto-sync", isDirectory: true).path
    }

    func selectDirectory(_ result: Result<URL, Error>) {
        guard !syncing else { return }
        let url: URL
        do { url = try result.get() }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSUserCancelledError { return }
            notice = "Could not open the selected folder. Try choosing it again."
            return
        }
        let scoped = accessDirectory(url)
        guard scoped else {
            notice = "Cannot access this folder. Select the shared folder in iCloud Drive."
            return
        }
        defer { releaseDirectory(url) }
        do {
            try cloudFilesystem.validateDestination(url)
        } catch {
            notice = "Choose the shared folder under iCloud Drive in Files."
            return
        }
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(bookmark, forKey: Self.bookmarkKey)
            selectedDirectory = url
            directoryLabel = url.lastPathComponent
            directoryLocation = "Selected folder"
            status = settings.enabled ? .waitingFirstRun : .disabled
            notice = "Folder selected. Use the same folder on your Mac and iPhone."
        } catch { notice = "Could not save access to this folder. Please select it again." }
    }

    func activate() {
        if settings.enabled && status == .disabled { status = .waitingFirstRun }
    }

    // MARK: Settings mutations (every consent change is explicit)

    /// The confirmation dialog action for "Sync sources to iCloud". The copy
    /// in SettingsView names what will be uploaded (node share links,
    /// subscription feed URLs, rule conf possibly containing proxy
    /// credentials) — this method is only reachable through it.
    func confirmEnable() {
        applySettings { settings in
            settings.enabled = true
            // Fresh enable: conf consent defaults to confirmed (docs:
            // include_conf "defaults to true for fresh configurations").
            // An upgraded config keeps nil until this same dialog confirms.
            if settings.includeConf == nil { settings.includeConf = true }
        }
    }

    func disable() {
        applySettings { $0.enabled = false }
    }

    func setIncludeConf(_ value: Bool) {
        applySettings { $0.includeConf = value }
    }

    func commitAdditionalPathsDraft() {
        let paths = additionalPathsDraft
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        applySettings { $0.additionalSourcePaths = paths }
    }

    private func applySettings(_ transform: (inout ICloudSyncSettings) -> Void) {
        guard !syncing else { return }
        var next = settings
        transform(&next)
        guard next.additionalSourcePaths.allSatisfy(ICloudSyncPaths.isValidSourceName) else {
            notice = "Use relative paths for supported source files."
            return
        }
        settings = next
        if let data = try? next.encoded() {
            defaults.set(data, forKey: Self.settingsKey)
        }
        notice = nil
        conflictSnapshot = nil
        activeConflictSheet = nil
        status = next.enabled ? .waitingFirstRun : .disabled
    }

    // MARK: Payload construction

    /// What this device currently offers to sync, built ONLY from the
    /// ConfigStore staging state. Empty payloads are skipped with a note —
    /// an empty device must not seed the cloud with empty files.
    func buildPayload() -> (payload: ICloudSyncPayload, skipped: [String]) {
        let bundle = store.sourceBundle
        let entries: [ICloudSyncPayload.Entry] = bundle.files.sorted(by: { $0.key < $1.key }).compactMap { name, body in
            if name.lowercased().hasSuffix(".conf") && !settings.includesConf { return nil }
            return .init(name: name, data: Data(body.utf8))
        }
        let skipped = settings.additionalSourcePaths.filter { bundle.files[$0] == nil }
        return (ICloudSyncPayload(entries: entries), skipped)
    }

    static func isRemoteURL(_ displaySource: String) -> Bool {
        let trimmed = displaySource.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

    // MARK: The pass

    nonisolated private static func validateICloudSourceData(name: String, data: Data) throws {
        switch name {
        case "nodes.txt":
            _ = try NodeFileImport.parse(data, allowEmpty: true, validate: ConfigModel.validateNode)
        case "policy.json", "subscriptions.json", AutomaticGroupSources.fileName:
            try ConfigStore.validateStructuredSource(name: name, data: data)
        default:
            if name.lowercased().hasSuffix(".conf") {
                _ = try ICloudSyncConf.localIncludes(ofConfContent: data)
                var error: NSError?
                _ = MobilecoreParseConfContentJSON(String(decoding: data, as: UTF8.self), &error)
                if let error { throw error }
            } else {
                var error: NSError?
                MobilecoreValidateSourceFile(name, String(decoding: data, as: UTF8.self), &error)
                if let error { throw error }
            }
        }
    }

    func validateEditedFile(name: String, content: String) -> String? {
        do {
            guard ICloudSyncPaths.isValidSourceName(name) else {
                throw ICloudSyncError.forbiddenSourceName(name)
            }
            let data = Data(content.utf8)
            guard data.count <= ICloudSyncLimits.maxSourceBytes else {
                throw ICloudSyncError.sourceTooLarge(name)
            }
            try Self.validateICloudSourceData(name: name, data: data)
            return nil
        } catch {
            return TunnelDiagnostics.sanitized(ICloudSyncStore.describe(error))
        }
    }

    func validateResolutionPlan(_ plan: SyncConflictResolutionPlan) -> String? {
        guard let snapshot = conflictSnapshot else {
            return "No active iCloud sync conflict to resolve."
        }
        guard plan.isComplete(for: snapshot) else {
            return "Choose how to resolve every conflicting file before syncing."
        }
        var candidateFiles = Dictionary(uniqueKeysWithValues: store.sourceBundle.files.map { ($0.key, Data($0.value.utf8)) })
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
                if let local = file.localContent { candidateFiles[file.name] = Data(local.utf8) }
            case .useCloud:
                if let remote = file.remoteContent { candidateFiles[file.name] = Data(remote.utf8) }
            case .custom(let content):
                if let message = validateEditedFile(name: file.name, content: content) {
                    return "\(file.name): \(message)"
                }
                candidateFiles[file.name] = Data(content.utf8)
            case .delete:
                return "iCloud sync does not delete shared source files; choose or edit a copy instead."
            case nil:
                return "Choose how to resolve \(file.name)."
            }
        }
        let activeMain = settings.includesConf ? store.sourceBundle.mainConf : ""
        if !activeMain.isEmpty {
            var queue = [activeMain]
            var visited = Set<String>()
            while let current = queue.popLast() {
                guard visited.insert(current).inserted else { continue }
                guard let body = candidateFiles[current] else {
                    if remoteAllowedIncludes.contains(current) { continue }
                    return "Missing included rule file: \(current)"
                }
                if let refs = try? ICloudSyncConf.localIncludes(ofConfContent: body) {
                    let parent = (current as NSString).deletingLastPathComponent
                    for ref in refs {
                        queue.append(parent.isEmpty ? ref : parent + "/" + ref)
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
            notice = validationError
            return
        }
        syncNow(conflictResolution: ICloudConflictResolution(files: plan.files))
    }

    func syncNow(conflictChoice: ICloudConflictChoice? = nil) {
        syncNow(conflictChoice: conflictChoice, conflictResolution: nil)
    }

    private func syncNow(conflictChoice: ICloudConflictChoice? = nil, conflictResolution: ICloudConflictResolution?) {
        guard !syncing else { return }
        guard settings.enabled else {
            notice = "Sync is disabled — enable it first."
            return
        }
        guard let directory = selectedDirectory else {
            notice = "Choose the shared folder in iCloud Drive before syncing."
            return
        }
        guard prepareLocalDirectory() else { return }
        do { try store.ensureSourceProfile() }
        catch { status = .failed(Date(), TunnelDiagnostics.sanitized(error.localizedDescription)); return }
        let passSettings = settings
        let nodesBefore = store.nodesSources
        let policyBefore = store.policy
        let importBefore = store.importedSource
        let profileBefore = store.selectedProfileID
        let batches = store.selectedProfile?.iCloudAdoptedBatches ?? [:]
        let sourceBefore = store.selectedProfile?.sourceBundleJSON
        let mainConf = passSettings.includesConf ? store.sourceBundle.mainConf : ""
        let (payload, skipped) = buildPayload()
        let attemptedResolution = conflictChoice != nil || conflictResolution != nil
        let sourcesAreCurrent: @MainActor @Sendable () -> Bool = { [store] in
            store.selectedProfileID == profileBefore && store.selectedProfile?.sourceBundleJSON == sourceBefore &&
                (store.selectedProfile?.iCloudAdoptedBatches ?? [:]) == batches &&
                store.nodesSources == nodesBefore && store.policy == policyBefore && store.importedSource == importBefore
        }
        syncing = true
        notice = nil
        Task {
            defer { syncing = false }
            guard accessDirectory(directory) else {
                status = .unavailable("Cannot access the selected folder. Choose it again.")
                return
            }
            defer { releaseDirectory(directory) }
            do { try await syncStore.updateSettings(passSettings) }
            catch { status = .failed(Date(), TunnelDiagnostics.sanitized(error.localizedDescription)); return }
            guard sourcesAreCurrent() else {
                status = .failed(Date(), "Sources or configuration changed. Start sync again.")
                return
            }
            let outcome = await syncStore.syncNow(
                staging: payload.entries, directoryURL: directory,
                downloadNames: ["nodes.txt", "policy.json", "subscriptions.json", AutomaticGroupSources.fileName],
                sourceScope: profileBefore ?? "unassigned",
                mainConf: mainConf,
                discoverConf: passSettings.includesConf,
                conflictChoice: conflictChoice,
                conflictResolution: conflictResolution,
                validateDownload: { name, data in
                    try Self.validateICloudSourceData(name: name, data: data)
                },
                sourcesAreCurrent: { await sourcesAreCurrent() },
                adoptedBatches: batches,
                adoptDownloads: { @MainActor [self] downloads, main, receipt in
                    guard sourcesAreCurrent() else {
                        throw ICloudSyncError.filesystem("local sources changed during sync. Retry after editing.")
                    }
                    try adopt(downloads, discoveredMain: main, receipt: receipt)
                }
            )
            let effectiveSkipped = skipped.filter { name in !outcome.downloads.contains(where: { $0.name == name }) } + outcome.skipped
            status = outcome.status
            if outcome.status.isConflict {
                let snap = SyncConflictSnapshot(remoteLabel: "iCloud", files: outcome.conflictFiles)
                conflictSnapshot = snap
                if activeConflictSheet != nil {
                    activeConflictSheet?.snapshot = snap
                }
            } else if !attemptedResolution || {
                if case .synced = outcome.status { return true }
                if case .upToDate = outcome.status { return true }
                return false
            }() {
                conflictSnapshot = nil
                activeConflictSheet = nil
            }
            if attemptedResolution, outcome.status.isConflict {
                notice = "The files changed since your last review. Choose which versions to keep again."
            } else if case .pending = outcome.status {
                notice = nil
            } else if !effectiveSkipped.isEmpty {
                notice = "Skipped: " + effectiveSkipped.joined(separator: "; ")
            } else {
                notice = nil
            }
        }
    }

    /// Apply downloads through the exact validation path manual imports use.
    private func adopt(_ downloads: [ICloudSyncOutcome.Download], discoveredMain: String?, receipt: ICloudAdoptionReceipt) throws {
        guard !downloads.isEmpty || discoveredMain != nil else { return }
        var bundle = store.sourceBundle
        if let discoveredMain { bundle.mainConf = discoveredMain }
        for download in downloads { bundle.files[download.name] = String(decoding: download.data, as: UTF8.self) }
        try store.adoptSourceBundle(bundle, receipt: receipt)
    }
}
