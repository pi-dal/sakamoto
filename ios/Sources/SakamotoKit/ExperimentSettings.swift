import Foundation

public enum ExperimentMode: String, Codable, CaseIterable, Sendable { case off, on, auto }

/// Policy applies when the profile is connected/applied, not while editing.
public struct ExperimentSettings: Codable, Equatable, Sendable {
    public var mode: ExperimentMode = .off
    public var threshold: Int = 3
    public var cfRegionBlock = false
    public var fallbackEnabled = false
    public var recoverAfter = 2
    public var fallbacks: [String: [String]] = [:]
    public init() {}
    public var learningEnabled: Bool { mode == .auto || cfRegionBlock }
    public var requiresMonitoring: Bool { learningEnabled || fallbackEnabled }
    public func validate() throws {
        guard (1...20).contains(threshold), (1...20).contains(recoverAfter), fallbacks.count <= 32,
              fallbacks.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("\0") && (1...32).contains($0.value.count) && Set($0.value).count == $0.value.count && $0.value.allSatisfy { !$0.isEmpty && !$0.contains("\0") } }) else {
            throw TunnelProfile.InvalidProfile("Invalid Experiment threshold or fallback priorities")
        }
    }
    public static func hostMetadata(_ raw: String?) throws -> ExperimentSettings {
        var settings = ExperimentSettings()
        guard let raw else { return settings }
        guard let root = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return settings }
        let experiment = root["experiment"] as? [String: Any] ?? [:]
        if let mode = experiment["mode"] as? String {
            guard let parsed = ExperimentMode(rawValue: mode) else { throw TunnelProfile.InvalidProfile("Unknown Experiment mode") }
            settings.mode = parsed
        }
        settings.threshold = experiment["threshold"] as? Int ?? 3
        settings.cfRegionBlock = experiment["cf_region_block"] as? Bool ?? false
        settings.fallbackEnabled = root["fallback_enabled"] as? Bool ?? false
        settings.recoverAfter = root["recover_after"] as? Int ?? 2
        settings.fallbacks = root["fallbacks"] as? [String: [String]] ?? [:]
        try settings.validate()
        return settings
    }
}

public struct ExperimentOriginResult: Codable, Equatable, Sendable {
    public var reachable: Bool
    public var httpStatus: Int?
    public var error: String?
    private enum CodingKeys: String, CodingKey { case reachable, httpStatus = "http_status", error }
}

public struct ExperimentLearningResult: Codable, Equatable, Sendable, Identifiable {
    public var domain: String
    public var state: String
    public var detail: String
    public var time: String
    public var direct: ExperimentOriginResult?
    public var proxy: ExperimentOriginResult?
    public var id: String { time + domain }
}

public struct ExperimentRuntimeState: Codable, Equatable, Sendable {
    public var learned: [String] = []
    public var status = "Stopped"
    public var updatedAt = Date()
    public var history: [ExperimentLearningResult] = []
    public init() {}
    private enum CodingKeys: String, CodingKey { case learned, status, updatedAt, history }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        learned = try values.decodeIfPresent([String].self, forKey: .learned) ?? []
        status = try values.decodeIfPresent(String.self, forKey: .status) ?? "Stopped"
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        history = Array((try values.decodeIfPresent([ExperimentLearningResult].self, forKey: .history) ?? []).suffix(50))
    }
}

/// Timestamped latency facts, not the UI's selected/reachable shorthand.
public struct ExperimentGroup: Equatable, Sendable {
    public var tag: String
    public var selected: String
    public var items: [Item]
    public struct Item: Equatable, Sendable {
        public var tag: String
        public var delay: Int32
        public var testedAt: Int64
        public init(tag: String, delay: Int32, testedAt: Int64) { self.tag = tag; self.delay = delay; self.testedAt = testedAt }
    }
    public init(tag: String, selected: String, items: [Item]) { self.tag = tag; self.selected = selected; self.items = items }
    /// Native URL tests run at most ten leaves per batch, with a 15s
    /// per-leaf deadline. Count unique leaves through nested groups.
    public static func resultWaitSeconds(tags: [String], groups: [ExperimentGroup]) -> Int {
        func leaves(_ tag: String, visiting: Set<String>) -> Set<String> {
            guard !visiting.contains(tag), let group = groups.first(where: { $0.tag == tag }), !group.items.isEmpty else { return [tag] }
            return group.items.reduce(into: Set<String>()) { result, item in
                result.formUnion(leaves(item.tag, visiting: visiting.union([tag])))
            }
        }
        let members = tags.map { leaves($0, visiting: []).count }.max() ?? 1
        return 5 + max(1, (members + 9) / 10) * 15
    }
    public static func healthy(_ tag: String, groups: [ExperimentGroup], since: Int64) -> Bool {
        let candidates = groups.first(where: { $0.tag == tag })?.items ?? groups.flatMap(\.items).filter { $0.tag == tag }
        return candidates.contains { $0.delay > 0 && $0.testedAt >= since }
    }
    public static func selectedObservation(groups: [ExperimentGroup]) -> Item? {
        guard var tag = groups.first(where: { $0.tag == "MainProxy" })?.selected else { return nil }
        var seen = Set<String>()
        while !tag.isEmpty && seen.insert(tag).inserted {
            guard let group = groups.first(where: { $0.tag == tag }) else {
                return groups.lazy.flatMap(\.items).first(where: { $0.tag == tag })
            }
            tag = group.selected
        }
        return nil
    }
    public static func selectedProxyHealthy(groups: [ExperimentGroup], since: Int64) -> Bool {
        guard let selected = selectedObservation(groups: groups) else { return false }
        return selected.delay > 0 && selected.testedAt >= since
    }
    public static func candidate(selector: String, chain: [String], groups: [ExperimentGroup], since: Int64) -> String? {
        guard let selected = groups.first(where: { $0.tag == selector })?.selected, chain.contains(selected) else { return nil }
        return chain.first { healthy($0, groups: groups, since: since) }
    }
}

/// Consecutive, candidate-specific recovery streaks. No healthy result or
/// manual selection resets the streak instead of accumulating old rounds.
public struct ExperimentRecovery: Sendable {
    private var candidate: [String: String] = [:]
    private var counts: [String: Int] = [:]
    public init() {}
    public mutating func decision(selector: String, chain: [String], selected: String, healthy: String?, required: Int) -> String? {
        guard let current = chain.firstIndex(of: selected), let healthy, let desired = chain.firstIndex(of: healthy), desired != current else {
            candidate[selector] = nil; counts[selector] = nil; return nil
        }
        if desired > current { candidate[selector] = nil; counts[selector] = nil; return healthy }
        let count = candidate[selector] == healthy ? (counts[selector] ?? 0) + 1 : 1
        candidate[selector] = healthy; counts[selector] = count
        guard count >= required else { return nil }
        candidate[selector] = nil; counts[selector] = nil; return healthy
    }
    public mutating func reset() { candidate = [:]; counts = [:] }
}

/// Successful rounds back off; learning always refreshes within its 120s
/// evidence lifetime, leaving room for the native measurement window.
public struct ExperimentProbeSchedule: Sendable {
    private var healthyRounds = 0
    public init() {}
    public mutating func record(healthy: Bool) { healthyRounds = healthy ? min(3, healthyRounds + 1) : 0 }
    public mutating func reset() { healthyRounds = 0 }
    public func delaySeconds(learning: Bool) -> Int {
        let delay = [30, 60, 120, 300][healthyRounds]
        return learning ? min(60, delay) : delay
    }
}

/// Private, profile-scoped operational data. Never part of source sync.
public enum ExperimentFiles {
    public static func directory(profileID: String, root: URL) throws -> URL {
        guard UUID(uuidString: profileID) != nil else { throw TunnelProfile.InvalidProfile("Invalid profile identifier") }
        return root.appendingPathComponent("Profiles/" + profileID)
    }
    public static func read(profileID: String, root: URL) throws -> ExperimentRuntimeState {
        let file = try directory(profileID: profileID, root: root).appendingPathComponent("experiment-runtime.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return ExperimentRuntimeState() }
        return try JSONDecoder().decode(ExperimentRuntimeState.self, from: Data(contentsOf: file))
    }
    public static func write(_ state: ExperimentRuntimeState, profileID: String, root: URL) throws {
        let directory = try directory(profileID: profileID, root: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("experiment-runtime.json")
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Stat-gated reader for 1 Hz foreground Experiment status observation.
public struct ExperimentRuntimeFileCache {
    private var cachedPath: String?
    private var cachedModified: Date?
    private var cachedSize: Int?
    private var cachedState = ExperimentRuntimeState()
    private var hasCachedValue = false
    private let decode: (Data) throws -> ExperimentRuntimeState

    public init(decode: @escaping (Data) throws -> ExperimentRuntimeState = {
        try JSONDecoder().decode(ExperimentRuntimeState.self, from: $0)
    }) {
        self.decode = decode
    }

    public mutating func read(profileID: String, root: URL) throws -> ExperimentRuntimeState {
        let file = try ExperimentFiles.directory(profileID: profileID, root: root).appendingPathComponent("experiment-runtime.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            cachedPath = file.path
            cachedModified = nil
            cachedSize = nil
            cachedState = ExperimentRuntimeState()
            hasCachedValue = true
            return cachedState
        }
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate
        let size = values?.fileSize
        if hasCachedValue,
           cachedPath == file.path,
           let modified, let size,
           cachedModified == modified,
           cachedSize == size {
            return cachedState
        }
        let data = try Data(contentsOf: file)
        let decoded = try decode(data)
        cachedPath = file.path
        cachedModified = modified
        cachedSize = size
        cachedState = decoded
        hasCachedValue = true
        return decoded
    }
}
