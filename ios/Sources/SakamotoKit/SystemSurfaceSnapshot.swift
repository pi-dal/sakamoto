import Foundation

/// Public display data shared with WidgetKit. Never includes config content,
/// node URLs, server addresses, auth keys or diagnostic logs.
public struct SystemSurfaceSnapshot: Codable, Equatable, Sendable {
    public var serviceState: ServiceState
    public var phase: SessionPhase
    public var selectedNode: String
    public var routingMode: String
    public var latencyMS: Int32?
    public var measuredAt: Date?
    public var updatedAt: Date
    /// Only set after NE accepts a control Start; separate from probe freshness.
    public var controlStartRequestedAt: Date?

    public init(serviceState: ServiceState = .unavailable, phase: SessionPhase = .unavailable,
                selectedNode: String = "", routingMode: String = "", latencyMS: Int32? = nil,
                measuredAt: Date? = nil, updatedAt: Date = Date(), controlStartRequestedAt: Date? = nil) {
        self.serviceState = serviceState
        self.phase = phase
        self.selectedNode = selectedNode
        self.routingMode = routingMode
        self.latencyMS = latencyMS
        self.measuredAt = measuredAt
        self.updatedAt = updatedAt
        self.controlStartRequestedAt = controlStartRequestedAt
    }

    public func hasPendingControlStart(at date: Date) -> Bool {
        guard let requestedAt = controlStartRequestedAt else { return false }
        return (0..<2).contains(date.timeIntervalSince(requestedAt))
    }

    public func recordingControlStart(at date: Date) -> Self {
        var result = self
        result.controlStartRequestedAt = date
        return result
    }

    /// Use the last app/provider observation only when this host cannot read
    /// the saved manager. Terminal observations clear the accepted request;
    /// an unfinished start is bounded independently of probe freshness.
    public func controlDisplayEnabled(at date: Date) -> Bool {
        switch serviceState {
        case .running: return true
        case .starting:
            return (0..<30).contains(date.timeIntervalSince(controlStartRequestedAt ?? updatedAt))
        case .stopped: return hasPendingControlStart(at: date)
        case .stopping, .unavailable: return false
        }
    }

    public func latencyIsFresh(at date: Date) -> Bool {
        guard let measuredAt, let latencyMS, latencyMS > 0 else { return false }
        return (0...120).contains(date.timeIntervalSince(measuredAt))
    }

    /// An old app/provider observation must not override current system VPN
    /// state. Reachability expires independently of the VPN being connected.
    public func reconciled(with service: ServiceState, at date: Date) -> Self {
        var result = self
        result.serviceState = service
        if service != .starting { result.controlStartRequestedAt = nil }
        if serviceState != service || service != .running {
            result.latencyMS = nil
            result.measuredAt = nil
        }
        if service != .running {
            switch service {
            case .starting: result.phase = .starting
            case .stopping: result.phase = .stopping
            case .stopped: result.phase = .disconnected
            case .unavailable: result.phase = .unavailable
            case .running: break
            }
        } else if serviceState != .running || !(0...120).contains(date.timeIntervalSince(updatedAt)) {
            result.phase = .tunRunning
        }
        return result
    }
}

public struct WidgetTimelinePlan: Equatable, Sendable {
    public let entryDates: [Date]
    public let nextReloadAfter: Date?

    public init(entryDates: [Date], nextReloadAfter: Date?) {
        self.entryDates = entryDates
        self.nextReloadAfter = nextReloadAfter
    }
}

public extension SystemSurfaceSnapshot {
    /// Schedules exact freshness-expiration transitions and avoids 60-second
    /// background WidgetKit polling when disconnected or steady.
    func widgetTimelinePlan(at now: Date) -> WidgetTimelinePlan {
        switch serviceState {
        case .stopped, .unavailable:
            if hasPendingControlStart(at: now) {
                let expiry = (controlStartRequestedAt ?? now).addingTimeInterval(2.5)
                return WidgetTimelinePlan(entryDates: [now], nextReloadAfter: max(expiry, now.addingTimeInterval(1)))
            }
            return WidgetTimelinePlan(entryDates: [now], nextReloadAfter: nil)
        case .starting, .stopping:
            return WidgetTimelinePlan(entryDates: [now], nextReloadAfter: now.addingTimeInterval(15))
        case .running:
            var dates: [Date] = [now]
            if latencyIsFresh(at: now), let measuredAt {
                let expiry = measuredAt.addingTimeInterval(121)
                if expiry > now, !dates.contains(expiry) {
                    dates.append(expiry)
                }
            }
            if phase == .reachable, (0...120).contains(now.timeIntervalSince(updatedAt)) {
                let expiry = updatedAt.addingTimeInterval(121)
                if expiry > now, !dates.contains(expiry) {
                    dates.append(expiry)
                }
            }
            dates.sort()
            return WidgetTimelinePlan(entryDates: dates, nextReloadAfter: now.addingTimeInterval(900))
        }
    }
}

public enum SystemSurfaceStore {
    public static let groupIdentifier = "group.com.pidal.sakamoto"
    private static let key = "sakamoto.system-surface.v1"

    public static func read(defaults: UserDefaults? = UserDefaults(suiteName: groupIdentifier)) -> SystemSurfaceSnapshot {
        guard let data = defaults?.data(forKey: key), let snapshot = try? JSONDecoder().decode(SystemSurfaceSnapshot.self, from: data) else {
            return SystemSurfaceSnapshot()
        }
        return snapshot
    }

    public static func write(_ snapshot: SystemSurfaceSnapshot, defaults: UserDefaults? = UserDefaults(suiteName: groupIdentifier)) {
        if let existing = defaults?.data(forKey: key),
           let previous = try? JSONDecoder().decode(SystemSurfaceSnapshot.self, from: existing),
           previous == snapshot {
            return
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults?.set(data, forKey: key)
    }
}

public enum SystemTunnelAction: Sendable { case connect, disconnect, toggle }
public enum SystemTunnelDecision: Equatable, Sendable { case start, stop, unchanged, busy }

public enum SystemTunnelPolicy {
    /// A system switch sets the requested state; repeated On never reverses it.
    public static func action(enabled: Bool) -> SystemTunnelAction {
        enabled ? .connect : .disconnect
    }

    public static func decision(for action: SystemTunnelAction, state: ServiceState) -> SystemTunnelDecision {
        switch action {
        case .connect:
            if state == .running || state == .starting { return .unchanged }
            if state == .stopping { return .busy }
            return .start
        case .disconnect:
            if state == .stopped || state == .unavailable || state == .stopping { return .unchanged }
            return .stop
        case .toggle:
            if state == .stopping { return .busy }
            return state == .running || state == .starting ? .stop : .start
        }
    }
}
