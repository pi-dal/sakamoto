import Foundation

/// Thread-safe pre-iteration gate checked on Libbox's callback thread before
/// iterating `LibboxConnectionEventIterator` or marshaling strings across the
/// Objective-C bridge in the memory-limited packet tunnel extension.
public final class ExperimentConnectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let learningEnabled: Bool
    private let pauseKey: String
    private let defaults: UserDefaults?
    private var currentAttachment: UInt64 = 0
    private var connected = false
    private var busy = false
    private var memoryPressure = false
    private var stopped = false

    public init(
        learningEnabled: Bool,
        profileID: String,
        defaults: UserDefaults? = UserDefaults(suiteName: SystemSurfaceStore.groupIdentifier)
    ) {
        self.learningEnabled = learningEnabled
        self.pauseKey = "sakamoto.experiment.pause." + profileID
        self.defaults = defaults
    }

    public func update(
        attachment: UInt64? = nil,
        connected: Bool? = nil,
        busy: Bool? = nil,
        memoryPressure: Bool? = nil,
        stopped: Bool? = nil
    ) {
        lock.lock()
        if let attachment { self.currentAttachment = attachment }
        if let connected { self.connected = connected }
        if let busy { self.busy = busy }
        if let memoryPressure { self.memoryPressure = memoryPressure }
        if let stopped { self.stopped = stopped }
        lock.unlock()
    }

    public func setConnected(_ value: Bool, forAttachment attachment: UInt64) {
        lock.lock()
        if currentAttachment == attachment {
            connected = value
        }
        lock.unlock()
    }

    public func shouldObserve(attachment: UInt64) -> Bool {
        guard learningEnabled else { return false }
        lock.lock()
        let eligible = !stopped && connected && !busy && !memoryPressure && currentAttachment == attachment
        lock.unlock()
        guard eligible else { return false }
        return defaults?.bool(forKey: pauseKey) != true
    }
}
