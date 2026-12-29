import Foundation
import XCTest
@testable import SakamotoKit

final class SyncConflictResolutionTests: XCTestCase {
    func testDiffSegmentsAndBlockAssemblyMergeRulesCleanly() {
        let device = """
        [General]
        bypass-system = true
        [Rule]
        DOMAIN,shared.example,DIRECT
        DOMAIN,iphone-only.example,PROXY
        IP-CIDR,10.0.0.0/8,DIRECT
        FINAL,DIRECT
        """ + "\n"

        let cloud = [
            "[General]",
            "bypass-system = true",
            "[Rule]",
            "DOMAIN,shared.example,DIRECT",
            "DOMAIN,cloud-only.example,PROXY",
            "IP-CIDR,10.0.0.0/8,PROXY",
            "FINAL,DIRECT",
            "",
        ].joined(separator: "\r\n")

        let analysis = SyncConflictDiff.analyze(device: device, cloud: cloud)
        let conflicts = analysis.segments.compactMap { segment -> (Int, [String], [String])? in
            guard case .conflict(let d, let c) = segment.kind else { return nil }
            return (segment.id, d, c)
        }
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].1, [
            "DOMAIN,iphone-only.example,PROXY",
            "IP-CIDR,10.0.0.0/8,DIRECT",
        ])
        XCTAssertEqual(conflicts[0].2, [
            "DOMAIN,cloud-only.example,PROXY",
            "IP-CIDR,10.0.0.0/8,PROXY",
        ])
        XCTAssertEqual(analysis.addedLineCount, 2)
        XCTAssertEqual(analysis.removedLineCount, 2)
        XCTAssertTrue(analysis.prefersTrailingNewline)

        // Separate non-adjacent hunks can be chosen independently.
        let deviceTwoHunks = "[General]\ndns-server = 1.1.1.1\nbypass-system = true\n[Rule]\nDOMAIN,a.example,DIRECT\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n"
        let cloudTwoHunks = "[General]\ndns-server = 8.8.8.8\nbypass-system = true\n[Rule]\nDOMAIN,a.example,DIRECT\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"
        let two = SyncConflictDiff.analyze(device: deviceTwoHunks, cloud: cloudTwoHunks)
        let conflictIDs = two.segments.compactMap { segment -> Int? in
            if case .conflict = segment.kind { return segment.id }
            return nil
        }
        XCTAssertEqual(conflictIDs.count, 2)

        let assembled = two.assemble(choices: [
            conflictIDs[0]: .cloud,
            conflictIDs[1]: .bothDeviceFirst,
        ])
        XCTAssertEqual(
            assembled,
            "[General]\ndns-server = 8.8.8.8\nbypass-system = true\n[Rule]\nDOMAIN,a.example,DIRECT\nDOMAIN,iphone.example,PROXY\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"
        )
    }

    func testLargeUnrelatedFilesFallbackPreservesEveryLine() {
        let device = (0..<1200).map { "DOMAIN,device-\($0).example,PROXY" }.joined(separator: "\n") + "\n"
        let cloud = (0..<1200).map { "DOMAIN,cloud-\($0).example,DIRECT" }.joined(separator: "\n") + "\n"
        let analysis = SyncConflictDiff.analyze(device: device, cloud: cloud)
        let firstIDs = analysis.segments.compactMap { seg -> Int? in
            if case .conflict = seg.kind { return seg.id }
            return nil
        }
        XCTAssertFalse(firstIDs.isEmpty)
        XCTAssertEqual(analysis.assemble(choices: Dictionary(uniqueKeysWithValues: firstIDs.map { ($0, DiffHunkChoice.device) })), device)
        XCTAssertEqual(analysis.assemble(choices: Dictionary(uniqueKeysWithValues: firstIDs.map { ($0, DiffHunkChoice.cloud) })), cloud)
    }

    func testResolutionPlanCompletenessAndS3PayloadEncoding() throws {
        let snapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/device.conf", localContent: "[Rule]\nFINAL,DIRECT\n", remoteContent: nil),
                SyncConflictFile(name: "conf/cloud.conf", localContent: nil, remoteContent: "[Rule]\nFINAL,PROXY\n"),
                SyncConflictFile(name: "nodes.txt", localContent: "# device\n", remoteContent: "# cloud\n"),
            ],
            mainConfConflict: SyncMainConfConflict(localMainConf: "conf/device.conf", remoteMainConf: "conf/cloud.conf")
        )

        var plan = SyncConflictResolutionPlan()
        XCTAssertFalse(plan.isComplete(for: snapshot))

        plan.files["conf/device.conf"] = .delete
        plan.files["conf/cloud.conf"] = .custom("[Rule]\nDOMAIN,merged.example,PROXY\nFINAL,DIRECT\n")
        plan.files["nodes.txt"] = .useDevice
        XCTAssertFalse(plan.isComplete(for: snapshot), "Missing mainConf decision must keep plan incomplete")

        plan.selectedMainConf = "conf/cloud.conf"
        XCTAssertTrue(plan.isComplete(for: snapshot))

        let payload = plan.s3Payload(for: snapshot)
        XCTAssertEqual(payload.mainConf, "conf/cloud.conf")
        XCTAssertEqual(payload.files["conf/device.conf"], S3FileResolution(action: .delete))
        XCTAssertEqual(payload.files["nodes.txt"], S3FileResolution(action: .useDevice))
        XCTAssertEqual(
            payload.files["conf/cloud.conf"],
            S3FileResolution(action: .custom, content: "[Rule]\nDOMAIN,merged.example,PROXY\nFINAL,DIRECT\n")
        )
    }

    func testICloudSyncStoreCapturesConflictFilesAndResolvesPerFileCustomMerge() async throws {
        var settings = ICloudSyncSettings()
        settings.enabled = true
        settings.includeConf = true

        let localFS = InMemoryFilesystem()
        let cloudFS = InMemoryFilesystem()
        let cloudDir = URL(fileURLWithPath: "/icloud/sakamoto", isDirectory: true)
        try cloudFS.ensureDirectory(atPath: cloudDir.path)

        let store = ICloudSyncStore(
            settings: settings,
            localFilesystem: localFS,
            cloudFilesystem: cloudFS,
            container: StubICloudContainer(url: URL(fileURLWithPath: "/icloud", isDirectory: true)),
            localDirectory: "/local-sync"
        )

        let deviceMain = "[General]\ninclude = child.conf\n[Rule]\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n"
        let cloudMain = "[General]\ninclude = child.conf\n[Rule]\nDOMAIN,mac.example,PROXY\nFINAL,DIRECT\n"
        let childConf = "[Rule]\nDOMAIN,child.example,DIRECT\n"
        let deviceNodes = "# iphone-node\n"
        let cloudNodes = "# mac-node\n"
        let devicePolicy = #"[{"match":"*.iphone.example","action":"direct"}]"#
        let cloudPolicy = #"[{"match":"*.mac.example","action":"proxy"}]"#

        try cloudFS.writeAtomic(Data(cloudMain.utf8), toPath: "/icloud/sakamoto/main.conf")
        try cloudFS.writeAtomic(Data(childConf.utf8), toPath: "/icloud/sakamoto/child.conf")
        try cloudFS.writeAtomic(Data(cloudNodes.utf8), toPath: "/icloud/sakamoto/nodes.txt")
        try cloudFS.writeAtomic(Data(cloudPolicy.utf8), toPath: "/icloud/sakamoto/policy.json")

        let initialStaging: [ICloudSyncPayload.Entry] = [
            .init(name: "main.conf", data: Data(deviceMain.utf8)),
            .init(name: "nodes.txt", data: Data(deviceNodes.utf8)),
            .init(name: "policy.json", data: Data(devicePolicy.utf8)),
        ]

        let validate: @Sendable (String, Data) throws -> Void = { name, data in
            let text = String(decoding: data, as: UTF8.self)
            if name.hasSuffix(".conf") {
                _ = try ICloudSyncConf.localIncludes(ofConfContent: data)
            } else if name == "nodes.txt" && text.contains("INVALID") {
                throw ICloudSyncError.filesystem("invalid node line")
            }
        }

        // 1. Initial sync stops on conflict and returns full device + iCloud snapshots.
        let first = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            validateDownload: validate
        )
        guard case .conflict(_, let names) = first.status else {
            return XCTFail("Expected conflict, got \(first.status)")
        }
        XCTAssertEqual(names, ["main.conf", "nodes.txt", "policy.json"])
        XCTAssertEqual(first.conflictFiles, [
            SyncConflictFile(name: "main.conf", localContent: deviceMain, remoteContent: cloudMain),
            SyncConflictFile(name: "nodes.txt", localContent: deviceNodes, remoteContent: cloudNodes),
            SyncConflictFile(name: "policy.json", localContent: devicePolicy, remoteContent: cloudPolicy),
        ])

        // 2. Partial resolution (missing policy.json) refuses to overwrite anything.
        let partial = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            conflictResolution: ICloudConflictResolution(files: [
                "main.conf": .useDevice,
                "nodes.txt": .useCloud,
            ]),
            validateDownload: validate
        )
        XCTAssertTrue(partial.status.isConflict)
        XCTAssertEqual(try cloudFS.contents(atPath: "/icloud/sakamoto/main.conf"), Data(cloudMain.utf8))

        // 3. Invalid custom .conf (missing relative include) fails preflight before writing to iCloud.
        let brokenInclude = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            conflictResolution: ICloudConflictResolution(files: [
                "main.conf": .custom("[General]\ninclude = nonexistent.conf\n[Rule]\nFINAL,DIRECT\n"),
                "nodes.txt": .useCloud,
                "policy.json": .useDevice,
            ]),
            validateDownload: validate
        )
        if case .failed(_, let message) = brokenInclude.status {
            XCTAssertTrue(message.contains("nonexistent.conf"), message)
        } else {
            XCTFail("Expected failed preflight for missing include, got \(brokenInclude.status)")
        }
        XCTAssertEqual(try cloudFS.contents(atPath: "/icloud/sakamoto/main.conf"), Data(cloudMain.utf8))

        // 4. Re-review conflict, then mutate iCloud copy concurrently -> stale guard rejects without overwriting.
        let rereview = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            validateDownload: validate
        )
        XCTAssertTrue(rereview.status.isConflict)

        let cloudPolicyV2 = #"[{"match":"*.mac-v2.example","action":"proxy"}]"#
        try cloudFS.writeAtomic(Data(cloudPolicyV2.utf8), toPath: "/icloud/sakamoto/policy.json")

        let mergedMain = "[General]\ninclude = child.conf\n[Rule]\nDOMAIN,iphone.example,PROXY\nDOMAIN,mac.example,PROXY\nFINAL,DIRECT\n"
        let stale = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            conflictResolution: ICloudConflictResolution(files: [
                "main.conf": .custom(mergedMain),
                "nodes.txt": .useCloud,
                "policy.json": .useDevice,
            ]),
            validateDownload: validate
        )
        XCTAssertTrue(stale.status.isConflict, "Stale cloud mutation must return refreshed conflict")
        XCTAssertEqual(stale.conflictFiles.first(where: { $0.name == "policy.json" })?.remoteContent, cloudPolicyV2)
        XCTAssertEqual(try cloudFS.contents(atPath: "/icloud/sakamoto/policy.json"), Data(cloudPolicyV2.utf8))

        // 5. Resolve fresh review with custom merged main.conf, cloud nodes.txt, and device policy.json.
        let adoptedBox = AdoptedBox()
        let resolved = await store.syncNow(
            staging: initialStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            conflictResolution: ICloudConflictResolution(files: [
                "main.conf": .custom(mergedMain),
                "nodes.txt": .useCloud,
                "policy.json": .useDevice,
            ]),
            validateDownload: validate,
            adoptDownloads: { downloads, _, receipt in
                await adoptedBox.record(downloads: downloads, receipt: receipt)
            }
        )
        guard case .synced = resolved.status else {
            return XCTFail("Expected synced status, got \(resolved.status)")
        }

        // Verify iCloud folder contents:
        XCTAssertEqual(String(decoding: try XCTUnwrap(cloudFS.contents(atPath: "/icloud/sakamoto/main.conf")), as: UTF8.self), mergedMain)
        XCTAssertEqual(String(decoding: try XCTUnwrap(cloudFS.contents(atPath: "/icloud/sakamoto/nodes.txt")), as: UTF8.self), cloudNodes)
        XCTAssertEqual(String(decoding: try XCTUnwrap(cloudFS.contents(atPath: "/icloud/sakamoto/policy.json")), as: UTF8.self), devicePolicy)

        // Verify local adoption received custom merged main.conf, non-conflicting child.conf, and cloud nodes.txt:
        let adoptedFiles = await adoptedBox.files
        let rawReceipt = await adoptedBox.receipt
        let receipt = try XCTUnwrap(rawReceipt)
        XCTAssertEqual(adoptedFiles["main.conf"], mergedMain)
        XCTAssertEqual(adoptedFiles["child.conf"], childConf)
        XCTAssertEqual(adoptedFiles["nodes.txt"], cloudNodes)

        // 6. Follow-up pass with adopted local state + receipt is completely up to date.
        let postAdoptionStaging: [ICloudSyncPayload.Entry] = [
            .init(name: "main.conf", data: Data(mergedMain.utf8)),
            .init(name: "child.conf", data: Data(childConf.utf8)),
            .init(name: "nodes.txt", data: Data(cloudNodes.utf8)),
            .init(name: "policy.json", data: Data(devicePolicy.utf8)),
        ]
        let followUp = await store.syncNow(
            staging: postAdoptionStaging,
            directoryURL: cloudDir,
            downloadNames: ["nodes.txt", "policy.json"],
            sourceScope: "profile-1",
            mainConf: "main.conf",
            discoverConf: true,
            validateDownload: validate,
            adoptedBatches: [receipt.scope: receipt.batch]
        )
        guard case .upToDate = followUp.status else {
            return XCTFail("Expected upToDate on follow-up sync, got \(followUp.status)")
        }
    }
}

private struct StubICloudContainer: ICloudContainer {
    let url: URL?
    func containerURL() -> URL? { url }
}

private actor AdoptedBox {
    var files: [String: String] = [:]
    var receipt: ICloudAdoptionReceipt?

    func record(downloads: [ICloudSyncOutcome.Download], receipt: ICloudAdoptionReceipt) {
        for item in downloads {
            files[item.name] = String(decoding: item.data, as: UTF8.self)
        }
        self.receipt = receipt
    }
}
