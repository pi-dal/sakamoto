// Run from the repository root with ios/scripts/check-icloud-sync.sh.
import Foundation

@main struct ICloudScenario {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let cloud = root.appendingPathComponent("provider", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        var settings = ICloudSyncSettings(); settings.enabled = true
        func makeStore(_ provider: ICloudFilesystem) -> ICloudSyncStore {
            ICloudSyncStore(settings: settings, localFilesystem: LocalFilesystem(), cloudFilesystem: provider, container: UbiquityICloudContainer(), localDirectory: root.appendingPathComponent("state").path)
        }
        let local = ICloudSyncPayload.Entry(name: "nodes.txt", data: Data("# phone".utf8))
        let refused = await makeStore(CloudFilesystem()).syncNow(staging: [local], directoryURL: cloud)
        guard case .unavailable = refused.status, !FileManager.default.fileExists(atPath: cloud.appendingPathComponent("nodes.txt").path) else { fatalError("ordinary folder accepted") }
        let store = makeStore(LocalFilesystem())
        func put(_ name: String, _ body: String) throws { try Data(body.utf8).write(to: cloud.appendingPathComponent(name)) }
        try put("nodes.txt", "# mac"); try put("draft.conf", "unfinished")
        try put("main.conf", "[General]\r\ninclude=child.conf\r\n"); try put("child.conf", "[Rule]\r\nFINAL,DIRECT\r\n")
        func run(_ choice: ICloudConflictChoice? = nil) async -> ICloudSyncOutcome {
            await store.syncNow(staging: [local], directoryURL: cloud, downloadNames: ["nodes.txt"], discoverConf: true, conflictChoice: choice)
        }
        let first = await run(); guard case .conflict(_, ["nodes.txt"]) = first.status else { fatalError(first.status.summary) }
        try put("nodes.txt", "# newer mac edit")
        let stale = await run(.useDevice); guard stale.status.isConflict else { fatalError("stale choice overwrote edit") }
        let adopted = await run(.useCloud)
        precondition(Set(adopted.downloads.map(\.name)) == ["nodes.txt", "main.conf", "child.conf"] && adopted.discoveredMainConf == "main.conf")
        precondition(adopted.downloads.first(where: { $0.name == "nodes.txt" })?.data == Data("# newer mac edit".utf8))
        let next = makeStore(LocalFilesystem())
        func fresh(_ choice: ICloudConflictChoice? = nil) async -> ICloudSyncOutcome {
            await next.syncNow(staging: [local], directoryURL: cloud, sourceScope: "second", conflictChoice: choice)
        }
        let second = await fresh(); precondition(second.status.isConflict)
        let uploaded = await fresh(.useDevice); guard case .synced = uploaded.status else { fatalError(uploaded.status.summary) }
        let saved = try Data(contentsOf: cloud.appendingPathComponent("nodes.txt")); precondition(saved == local.data)
        let rejected = await next.syncNow(staging: [], directoryURL: cloud, downloadNames: ["nodes.txt"], sourceScope: "retry", adoptDownloads: { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        guard case .failed = rejected.status else { fatalError("failed adoption acknowledged") }
        let retry = await next.syncNow(staging: [], directoryURL: cloud, downloadNames: ["nodes.txt"], sourceScope: "retry")
        precondition(retry.downloads.map(\.name) == ["nodes.txt"])
        print("PASS: destination, rule discovery and CRLF, stale choice, both conflict directions, adoption retry")
    }
}
