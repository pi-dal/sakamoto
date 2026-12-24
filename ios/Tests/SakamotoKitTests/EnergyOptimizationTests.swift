import Foundation
import XCTest
@testable import SakamotoKit

final class EnergyOptimizationTests: XCTestCase {
    func testWidgetTimelineSchedulesExactExpiryAndStopsPollingWhenDisconnected() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Disconnected: single entry, zero background reload polling (.never -> nil).
        let stopped = SystemSurfaceSnapshot(serviceState: .stopped, phase: .disconnected, updatedAt: now.addingTimeInterval(-300))
        let stoppedPlan = stopped.widgetTimelinePlan(at: now)
        XCTAssertEqual(stoppedPlan.entryDates, [now])
        XCTAssertNil(stoppedPlan.nextReloadAfter, "Disconnected widget must not poll every 60s")

        // 2. Pending control start (<2s): short reconciliation reload after 2s window.
        let pendingStart = stopped.recordingControlStart(at: now.addingTimeInterval(-0.5))
        let pendingPlan = pendingStart.widgetTimelinePlan(at: now)
        XCTAssertTrue(pendingPlan.entryDates.contains(now))
        XCTAssertNotNil(pendingPlan.nextReloadAfter)
        if let reload = pendingPlan.nextReloadAfter {
            XCTAssertLessThanOrEqual(reload.timeIntervalSince(now), 5)
        }

        // 3. Connected with fresh latency + reachable phase: pre-computed expiry entries + 15m safety reload.
        let measured = now.addingTimeInterval(-20)
        let updated = now.addingTimeInterval(-10)
        let running = SystemSurfaceSnapshot(
            serviceState: .running,
            phase: .reachable,
            selectedNode: "Tokyo",
            routingMode: "Rule",
            latencyMS: 38,
            measuredAt: measured,
            updatedAt: updated
        )
        let runningPlan = running.widgetTimelinePlan(at: now)
        XCTAssertEqual(
            runningPlan.entryDates,
            [now, measured.addingTimeInterval(121), updated.addingTimeInterval(121)],
            "Timeline must pre-schedule exact freshness expiry boundaries without 60s polling"
        )
        XCTAssertEqual(runningPlan.nextReloadAfter, now.addingTimeInterval(900))
    }

    func testControlObservationAndSurfaceStoreSkipRedundantUserDefaultsWrites() throws {
        let suiteName = "sakamoto-energy-defaults-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = SystemSurfaceSnapshot(
            serviceState: .running,
            phase: .tunRunning,
            selectedNode: "Osaka",
            routingMode: "Rule",
            updatedAt: now
        )

        var changeNotifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            changeNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        SystemSurfaceStore.write(snapshot, defaults: defaults)
        let afterFirstSurfaceWrite = changeNotifications
        XCTAssertGreaterThanOrEqual(afterFirstSurfaceWrite, 1)

        // Identical surface writes must not dirty cfprefsd again.
        for _ in 0..<5 {
            SystemSurfaceStore.write(snapshot, defaults: defaults)
        }
        XCTAssertEqual(changeNotifications, afterFirstSurfaceWrite, "Identical SystemSurfaceSnapshot rewrote UserDefaults")

        TunnelDiagnostics.recordControlProfileRead(managerCount: 1, matched: true, nativeStatus: 3, defaults: defaults)
        let afterFirstProfileRead = changeNotifications
        XCTAssertGreaterThan(afterFirstProfileRead, afterFirstSurfaceWrite)

        // Passive Widget/Control Center status reads with unchanged observation must not rewrite UserDefaults.
        for _ in 0..<5 {
            TunnelDiagnostics.recordControlProfileRead(managerCount: 1, matched: true, nativeStatus: 3, defaults: defaults)
        }
        XCTAssertEqual(changeNotifications, afterFirstProfileRead, "Identical control profile read dirtied UserDefaults")

        // Actual state transition must still be persisted immediately.
        TunnelDiagnostics.recordControlProfileRead(managerCount: 1, matched: true, nativeStatus: 1, defaults: defaults)
        XCTAssertGreaterThan(changeNotifications, afterFirstProfileRead)
        XCTAssertEqual(
            TunnelDiagnostics.latestControlProfileRead(defaults: defaults)?.detail,
            "1 profiles; sakamoto match: true; NE status: 1"
        )
    }

    func testExperimentRuntimeFileCacheSkipsUnchangedDiskDecodes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sakamoto-exp-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profileID = UUID().uuidString

        var state = ExperimentRuntimeState()
        state.learned = ["a.example"]
        state.status = "Monitoring while VPN runs"
        state.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try ExperimentFiles.write(state, profileID: profileID, root: root)

        var decodeCount = 0
        var cache = ExperimentRuntimeFileCache { data in
            decodeCount += 1
            return try JSONDecoder().decode(ExperimentRuntimeState.self, from: data)
        }

        let first = try cache.read(profileID: profileID, root: root)
        XCTAssertEqual(first, state)
        XCTAssertEqual(decodeCount, 1)

        // 10 consecutive 1s UI ticks with unchanged file stat must perform zero reads/decodes.
        for _ in 0..<10 {
            let cached = try cache.read(profileID: profileID, root: root)
            XCTAssertEqual(cached, state)
        }
        XCTAssertEqual(decodeCount, 1, "Unchanged experiment-runtime.json was re-decoded during idle polling")

        // Updating the file on disk must invalidate the stat cache and decode the new state.
        state.learned.append("b.example")
        state.updatedAt = Date(timeIntervalSince1970: 1_700_000_010)
        try ExperimentFiles.write(state, profileID: profileID, root: root)
        let updated = try cache.read(profileID: profileID, root: root)
        XCTAssertEqual(updated.learned, ["a.example", "b.example"])
        XCTAssertEqual(decodeCount, 2)
    }
}
