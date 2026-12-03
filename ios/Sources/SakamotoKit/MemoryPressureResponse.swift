import Foundation

/// Turns OS memory-pressure transitions into bounded provider actions. The
/// caller owns the dispatch source and the native release call.
public final class MemoryPressureResponder: @unchecked Sendable {
    public enum Level: String, Sendable { case normal, warning, critical }

    public struct Action: Equatable, Sendable {
        public var sequence: UInt64
        public var level: Level
        /// Return freed Go heap now. Only warnings release: the native
        /// protection already releases memory on critical pressure.
        public var releaseMemory: Bool
        public var elevated: Bool { level != .normal }
    }

    private let lock = NSLock()
    private let minimumReleaseInterval: TimeInterval
    private let now: () -> Date
    private var sequence: UInt64 = 0
    private var lastRelease: Date?

    public init(minimumReleaseInterval: TimeInterval = 30, now: @escaping () -> Date = Date.init) {
        self.minimumReleaseInterval = minimumReleaseInterval
        self.now = now
    }

    public static func level(warning: Bool, critical: Bool) -> Level {
        critical ? .critical : warning ? .warning : .normal
    }

    public func action(for level: Level) -> Action {
        lock.lock(); defer { lock.unlock() }
        sequence &+= 1
        var release = false
        if level == .warning {
            let current = now()
            if lastRelease.map({ current.timeIntervalSince($0) >= minimumReleaseInterval }) ?? true {
                release = true
                lastRelease = current
            }
        }
        return Action(sequence: sequence, level: level, releaseMemory: release)
    }
}

/// Applies only the newest pressure transition when actions hop to another
/// executor and may arrive out of order.
public struct MemoryPressureGate: Sendable {
    public private(set) var elevated = false
    private var applied: UInt64 = 0

    public init() {}

    /// Returns true when the action is newer than every applied action.
    public mutating func accept(_ action: MemoryPressureResponder.Action) -> Bool {
        guard action.sequence > applied else { return false }
        applied = action.sequence
        elevated = action.elevated
        return true
    }
}
