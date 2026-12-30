import Foundation

// Shared conflict inspection, line-level diff hunk merging, and per-file
// resolution models used by both S3 Sync and iCloud Sync on iOS.

public struct SyncConflictFile: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var localContent: String?
    public var remoteContent: String?

    public init(name: String, localContent: String?, remoteContent: String?) {
        self.name = name
        self.localContent = localContent
        self.remoteContent = remoteContent
    }

    public var isOneSidedDeletion: Bool {
        (localContent == nil) != (remoteContent == nil)
    }
}

public struct SyncMainConfConflict: Equatable, Sendable {
    public var localMainConf: String
    public var remoteMainConf: String

    public init(localMainConf: String, remoteMainConf: String) {
        self.localMainConf = localMainConf
        self.remoteMainConf = remoteMainConf
    }
}

public struct SyncConflictSnapshot: Equatable, Sendable {
    public var remoteLabel: String
    public var files: [SyncConflictFile]
    public var mainConfConflict: SyncMainConfConflict?

    public init(remoteLabel: String, files: [SyncConflictFile], mainConfConflict: SyncMainConfConflict? = nil) {
        self.remoteLabel = remoteLabel
        self.files = files.sorted { $0.name < $1.name }
        self.mainConfConflict = mainConfConflict
    }
}

public struct SyncConflictSheetPresentation: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var snapshot: SyncConflictSnapshot

    public init(id: UUID = UUID(), snapshot: SyncConflictSnapshot) {
        self.id = id
        self.snapshot = snapshot
    }
}

public enum SyncFileDecision: Equatable, Sendable {
    case useDevice
    case useCloud
    case custom(String)
    case delete
}

public struct SyncConflictResolutionPlan: Equatable, Sendable {
    public var files: [String: SyncFileDecision]
    public var selectedMainConf: String?

    public init(files: [String: SyncFileDecision] = [:], selectedMainConf: String? = nil) {
        self.files = files
        self.selectedMainConf = selectedMainConf
    }

    public func isComplete(for snapshot: SyncConflictSnapshot) -> Bool {
        for file in snapshot.files {
            guard files[file.name] != nil else { return false }
        }
        if let mainConflict = snapshot.mainConfConflict {
            guard let main = selectedMainConf else { return false }
            let trimmed = main.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                let oneSideEmpty = mainConflict.localMainConf.isEmpty || mainConflict.remoteMainConf.isEmpty
                let anyConfSurvives = snapshot.files.contains { file in
                    guard file.name.lowercased().hasSuffix(".conf") else { return false }
                    switch files[file.name] {
                    case .useDevice: return file.localContent != nil
                    case .useCloud: return file.remoteContent != nil
                    case .custom: return true
                    case .delete, nil: return false
                    }
                }
                if !oneSideEmpty && anyConfSurvives {
                    return false
                }
            }
        }
        return true
    }

    public mutating func useAllDevice(for snapshot: SyncConflictSnapshot) {
        for file in snapshot.files {
            files[file.name] = file.localContent != nil ? .useDevice : .delete
        }
        if let main = snapshot.mainConfConflict {
            selectedMainConf = main.localMainConf
        }
    }

    public mutating func useAllCloud(for snapshot: SyncConflictSnapshot) {
        for file in snapshot.files {
            files[file.name] = file.remoteContent != nil ? .useCloud : .delete
        }
        if let main = snapshot.mainConfConflict {
            selectedMainConf = main.remoteMainConf
        }
    }

    public func s3Payload(for snapshot: SyncConflictSnapshot) -> S3ResolutionPayload {
        var encodedFiles: [String: S3FileResolution] = [:]
        for file in snapshot.files {
            guard let decision = files[file.name] else { continue }
            switch decision {
            case .useDevice:
                encodedFiles[file.name] = S3FileResolution(action: .useDevice)
            case .useCloud:
                encodedFiles[file.name] = S3FileResolution(action: .useCloud)
            case .custom(let content):
                encodedFiles[file.name] = S3FileResolution(action: .custom, content: content)
            case .delete:
                encodedFiles[file.name] = S3FileResolution(action: .delete)
            }
        }
        var fallbackChoice: S3ConflictChoice?
        var mainConf: String?
        if let mainConflict = snapshot.mainConfConflict {
            let trimmed = (selectedMainConf ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                mainConf = trimmed
            } else if mainConflict.localMainConf.isEmpty {
                fallbackChoice = .useDevice
            } else if mainConflict.remoteMainConf.isEmpty {
                fallbackChoice = .useCloud
            }
        }
        return S3ResolutionPayload(choice: fallbackChoice, files: encodedFiles, mainConf: mainConf)
    }
}

// MARK: - S3 Wire Payloads (pkg/sourcesync JSON contract)

public enum S3FileResolutionAction: String, Codable, Equatable, Sendable {
    case useDevice = "use_device"
    case useCloud = "use_cloud"
    case custom = "custom"
    case delete = "delete"
}

public struct S3FileResolution: Codable, Equatable, Sendable {
    public var action: S3FileResolutionAction
    public var content: String?

    public init(action: S3FileResolutionAction, content: String? = nil) {
        self.action = action
        self.content = content
    }
}

public struct S3ResolutionPayload: Codable, Equatable, Sendable {
    public var choice: S3ConflictChoice?
    public var files: [String: S3FileResolution]
    public var mainConf: String?

    public init(choice: S3ConflictChoice? = nil, files: [String: S3FileResolution] = [:], mainConf: String? = nil) {
        self.choice = choice
        self.files = files
        self.mainConf = mainConf
    }

    enum CodingKeys: String, CodingKey {
        case choice
        case files
        case mainConf = "main_conf"
    }
}

public struct S3ConflictSnapshotPayload: Codable, Equatable, Sendable {
    public struct FileEntry: Codable, Equatable, Sendable {
        public var name: String
        public var local: String?
        public var hasLocal: Bool
        public var remote: String?
        public var hasRemote: Bool

        public init(name: String, local: String? = nil, hasLocal: Bool, remote: String? = nil, hasRemote: Bool) {
            self.name = name
            self.local = local
            self.hasLocal = hasLocal
            self.remote = remote
            self.hasRemote = hasRemote
        }

        enum CodingKeys: String, CodingKey {
            case name
            case local
            case hasLocal = "has_local"
            case remote
            case hasRemote = "has_remote"
        }
    }

    public struct MainEntry: Codable, Equatable, Sendable {
        public var local: String?
        public var remote: String?

        public init(local: String?, remote: String?) {
            self.local = local
            self.remote = remote
        }
    }

    public var etag: String
    public var files: [FileEntry]
    public var mainConf: MainEntry?

    public init(etag: String, files: [FileEntry], mainConf: MainEntry? = nil) {
        self.etag = etag
        self.files = files
        self.mainConf = mainConf
    }

    enum CodingKeys: String, CodingKey {
        case etag
        case files
        case mainConf = "main_conf"
    }

    public func toSnapshot(remoteLabel: String = "S3") -> SyncConflictSnapshot {
        let mapped = files.map { entry in
            SyncConflictFile(
                name: entry.name,
                localContent: entry.hasLocal ? (entry.local ?? "") : nil,
                remoteContent: entry.hasRemote ? (entry.remote ?? "") : nil
            )
        }
        let mainConflict: SyncMainConfConflict?
        if let mainConf {
            mainConflict = SyncMainConfConflict(
                localMainConf: mainConf.local ?? "",
                remoteMainConf: mainConf.remote ?? ""
            )
        } else {
            mainConflict = nil
        }
        return SyncConflictSnapshot(remoteLabel: remoteLabel, files: mapped, mainConfConflict: mainConflict)
    }
}

// MARK: - Line-Level Diff & Hunk Merger

public enum DiffHunkChoice: String, CaseIterable, Equatable, Sendable {
    case device
    case cloud
    case bothDeviceFirst
}

public struct DiffSegment: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case context([String])
        case conflict(deviceLines: [String], cloudLines: [String])
    }

    public let id: Int
    public let kind: Kind

    public init(id: Int, kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

public struct SyncConflictDiffAnalysis: Equatable, Sendable {
    public let segments: [DiffSegment]
    public let addedLineCount: Int
    public let removedLineCount: Int
    public let conflictBlockCount: Int
    public let prefersTrailingNewline: Bool

    public init(
        segments: [DiffSegment],
        addedLineCount: Int,
        removedLineCount: Int,
        conflictBlockCount: Int,
        prefersTrailingNewline: Bool
    ) {
        self.segments = segments
        self.addedLineCount = addedLineCount
        self.removedLineCount = removedLineCount
        self.conflictBlockCount = conflictBlockCount
        self.prefersTrailingNewline = prefersTrailingNewline
    }

    public func assemble(choices: [Int: DiffHunkChoice], defaultChoice: DiffHunkChoice = .device) -> String {
        var out: [String] = []
        for segment in segments {
            switch segment.kind {
            case .context(let lines):
                out.append(contentsOf: lines)
            case .conflict(let deviceLines, let cloudLines):
                switch choices[segment.id] ?? defaultChoice {
                case .device:
                    out.append(contentsOf: deviceLines)
                case .cloud:
                    out.append(contentsOf: cloudLines)
                case .bothDeviceFirst:
                    out.append(contentsOf: deviceLines)
                    out.append(contentsOf: cloudLines)
                }
            }
        }
        guard !out.isEmpty else { return "" }
        return out.joined(separator: "\n") + (prefersTrailingNewline ? "\n" : "")
    }
}

public enum SyncConflictDiff {
    private static let maxDPMatrixCells = 250_000

    public static func analyze(device: String, cloud: String) -> SyncConflictDiffAnalysis {
        let deviceNormalized = device.replacingOccurrences(of: "\r\n", with: "\n")
        let cloudNormalized = cloud.replacingOccurrences(of: "\r\n", with: "\n")
        let prefersTrailingNewline = deviceNormalized.hasSuffix("\n") || cloudNormalized.hasSuffix("\n")

        let dLines = splitLines(deviceNormalized)
        let cLines = splitLines(cloudNormalized)

        var prefix = 0
        let minCount = min(dLines.count, cLines.count)
        while prefix < minCount && dLines[prefix] == cLines[prefix] {
            prefix += 1
        }

        var suffix = 0
        while suffix < (dLines.count - prefix) &&
              suffix < (cLines.count - prefix) &&
              dLines[dLines.count - 1 - suffix] == cLines[cLines.count - 1 - suffix] {
            suffix += 1
        }

        let prefixLines = Array(dLines[0..<prefix])
        let dMid = Array(dLines[prefix..<(dLines.count - suffix)])
        let cMid = Array(cLines[prefix..<(cLines.count - suffix)])
        let suffixLines = Array(dLines[(dLines.count - suffix)..<dLines.count])

        var rawKinds: [DiffSegment.Kind] = []
        if !prefixLines.isEmpty {
            rawKinds.append(.context(prefixLines))
        }

        if dMid.isEmpty && cMid.isEmpty {
            // Identical after normalization.
        } else if dMid.isEmpty || cMid.isEmpty || (dMid.count * cMid.count > maxDPMatrixCells) {
            rawKinds.append(.conflict(deviceLines: dMid, cloudLines: cMid))
        } else {
            rawKinds.append(contentsOf: diffMiddle(device: dMid, cloud: cMid))
        }

        if !suffixLines.isEmpty {
            if case .context(let prev)? = rawKinds.last {
                rawKinds[rawKinds.count - 1] = .context(prev + suffixLines)
            } else {
                rawKinds.append(.context(suffixLines))
            }
        }

        var segments: [DiffSegment] = []
        var added = 0
        var removed = 0
        var conflictBlocks = 0
        for (idx, kind) in rawKinds.enumerated() {
            if case .conflict(let d, let c) = kind {
                removed += d.count
                added += c.count
                conflictBlocks += 1
            }
            segments.append(DiffSegment(id: idx, kind: kind))
        }

        return SyncConflictDiffAnalysis(
            segments: segments,
            addedLineCount: added,
            removedLineCount: removed,
            conflictBlockCount: conflictBlocks,
            prefersTrailingNewline: prefersTrailingNewline
        )
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var parts = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") {
            parts.removeLast()
        }
        return parts
    }

    private static func diffMiddle(device d: [String], cloud c: [String]) -> [DiffSegment.Kind] {
        let m = d.count
        let n = c.count
        let width = n + 1
        var dp = Array(repeating: 0, count: (m + 1) * width)

        for i in stride(from: m - 1, through: 0, by: -1) {
            let rowOffset = i * width
            let nextRowOffset = (i + 1) * width
            for j in stride(from: n - 1, through: 0, by: -1) {
                if d[i] == c[j] {
                    dp[rowOffset + j] = dp[nextRowOffset + j + 1] + 1
                } else {
                    let down = dp[nextRowOffset + j]
                    let right = dp[rowOffset + j + 1]
                    dp[rowOffset + j] = down >= right ? down : right
                }
            }
        }

        var out: [DiffSegment.Kind] = []
        var contextBuffer: [String] = []
        var deviceBuffer: [String] = []
        var cloudBuffer: [String] = []

        func flushConflict() {
            if !deviceBuffer.isEmpty || !cloudBuffer.isEmpty {
                out.append(.conflict(deviceLines: deviceBuffer, cloudLines: cloudBuffer))
                deviceBuffer.removeAll(keepingCapacity: true)
                cloudBuffer.removeAll(keepingCapacity: true)
            }
        }

        func flushContext() {
            if !contextBuffer.isEmpty {
                out.append(.context(contextBuffer))
                contextBuffer.removeAll(keepingCapacity: true)
            }
        }

        var i = 0
        var j = 0
        while i < m && j < n {
            if d[i] == c[j] {
                flushConflict()
                contextBuffer.append(d[i])
                i += 1
                j += 1
            } else if dp[(i + 1) * width + j] >= dp[i * width + (j + 1)] {
                flushContext()
                deviceBuffer.append(d[i])
                i += 1
            } else {
                flushContext()
                cloudBuffer.append(c[j])
                j += 1
            }
        }
        if i < m || j < n {
            flushContext()
            while i < m {
                deviceBuffer.append(d[i])
                i += 1
            }
            while j < n {
                cloudBuffer.append(c[j])
                j += 1
            }
        }
        flushConflict()
        flushContext()
        return out
    }
}
