import Foundation
import XCTest
@testable import SakamotoKit

final class SyncSourceCombinerTests: XCTestCase {
    func testConfCombinerMergesLargeAndDifferentlyNamedConfsKeepingFinalLast() {
        var deviceLines = [
            "[General]",
            "bypass-system = true",
            "dns-server = 192.0.2.53",
            "include = common.conf, iphone-extra.conf",
            "[Rule]",
            "DOMAIN,shared.example,DIRECT",
            "DOMAIN,conflict-action.example,DIRECT",
            "DOMAIN,iphone-only.example,PROXY",
        ]
        for idx in 0..<800 {
            deviceLines.append("DOMAIN-SUFFIX,shared-\(idx).example,PROXY")
        }
        deviceLines.append("FINAL,DIRECT")
        deviceLines.append("[Host]")
        deviceLines.append("nas.local = 192.168.1.10")

        var cloudLines = [
            "[General]",
            "bypass-system = true",
            "dns-server = 1.1.1.1",
            "ipv6 = false",
            "include = common.conf, mac-extra.conf",
            "[Rule]",
            "DOMAIN,shared.example,DIRECT",
            "DOMAIN,conflict-action.example,PROXY",
            "DOMAIN,mac-only.example,PROXY",
        ]
        for idx in 0..<800 {
            cloudLines.append("DOMAIN-SUFFIX,shared-\(idx).example,PROXY")
        }
        cloudLines.append("IP-CIDR,198.51.100.0/24,DIRECT,no-resolve")
        cloudLines.append("FINAL,PROXY")
        cloudLines.append("[Host]")
        cloudLines.append("router.local = 192.168.1.1")

        var doc = SyncConfDocument.combine(
            device: deviceLines.joined(separator: "\n") + "\n",
            cloud: cloudLines.joined(separator: "\n") + "\n"
        )

        // 1. General settings: shared kept once, cloud-only ipv6 included, dns-server flagged as value conflict.
        let dnsIndex = doc.generalSettings.firstIndex(where: { $0.key == "dns-server" })
        XCTAssertNotNil(dnsIndex)
        if let dnsIndex {
            XCTAssertEqual(doc.generalSettings[dnsIndex].deviceValue, "192.0.2.53")
            XCTAssertEqual(doc.generalSettings[dnsIndex].cloudValue, "1.1.1.1")
            XCTAssertTrue(doc.generalSettings[dnsIndex].hasValueConflict)
            doc.generalSettings[dnsIndex].selectCloud()
        }

        // 2. Includes unioned without duplicates.
        XCTAssertEqual(doc.includes.filter(\.isEnabled).map(\.value), ["common.conf", "iphone-extra.conf", "mac-extra.conf"])

        // 3. Rules: 800 shared rules deduplicated (not 1,600!), same-predicate conflict detected, unique rules from both sides included.
        XCTAssertEqual(doc.rules.filter { $0.matchValue.hasPrefix("shared-") }.count, 800)
        let actionConflictIdx = doc.rules.firstIndex(where: { $0.matchValue == "conflict-action.example" })
        XCTAssertNotNil(actionConflictIdx)
        if let actionConflictIdx {
            XCTAssertEqual(doc.rules[actionConflictIdx].origin, .conflict)
            XCTAssertEqual(doc.rules[actionConflictIdx].deviceTarget, "DIRECT")
            XCTAssertEqual(doc.rules[actionConflictIdx].cloudTarget, "PROXY")
            doc.rules[actionConflictIdx].selectedTarget = "PROXY"
        }

        // Toggle off iphone-only rule and add a brand-new user rule.
        if let iphoneOnlyIdx = doc.rules.firstIndex(where: { $0.matchValue == "iphone-only.example" }) {
            doc.rules[iphoneOnlyIdx].isEnabled = false
        }
        doc.addRule(type: "DOMAIN-SUFFIX", matchValue: "added-on-phone.example", target: "PROXY", noResolve: false)

        // 4. FINAL conflict detected and always rendered at the very end of [Rule].
        XCTAssertEqual(doc.finalRule.deviceTarget, "DIRECT")
        XCTAssertEqual(doc.finalRule.cloudTarget, "PROXY")
        doc.finalRule.selectedTarget = "PROXY"

        let rendered = doc.render()
        XCTAssertTrue(rendered.contains("dns-server = 1.1.1.1"))
        XCTAssertTrue(rendered.contains("ipv6 = false"))
        XCTAssertTrue(rendered.contains("include = common.conf, iphone-extra.conf, mac-extra.conf"))
        XCTAssertFalse(rendered.contains("iphone-only.example"))
        XCTAssertTrue(rendered.contains("DOMAIN,conflict-action.example,PROXY"))
        XCTAssertTrue(rendered.contains("DOMAIN,mac-only.example,PROXY"))
        XCTAssertTrue(rendered.contains("IP-CIDR,198.51.100.0/24,DIRECT,no-resolve"))
        XCTAssertTrue(rendered.contains("DOMAIN-SUFFIX,added-on-phone.example,PROXY"))
        XCTAssertTrue(rendered.contains("nas.local = 192.168.1.10"))
        XCTAssertTrue(rendered.contains("router.local = 192.168.1.1"))

        // Verify FINAL appears strictly AFTER every rule in [Rule] and only once.
        let ruleSection = rendered.components(separatedBy: "[Rule]")[1].components(separatedBy: "[Host]")[0]
        let nonEmptyRuleLines = ruleSection
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        XCTAssertEqual(nonEmptyRuleLines.last, "FINAL,PROXY")
        XCTAssertEqual(nonEmptyRuleLines.filter { $0.hasPrefix("FINAL,") }.count, 1)
    }

    func testNodesPolicySubscriptionsAndGroupsSemanticCombiners() throws {
        // 1. nodes.txt
        let nodeShared = "trojan://secret-a@192.0.2.10:443?sni=a.example#Tokyo-A"
        let nodeDevice = "vless://11111111-1111-4111-8111-111111111111@192.0.2.20:443#Osaka-iPhone"
        let nodeCloud = "ss://YWVzLTEyOC1nY206c2VjcmV0@198.51.100.30:8388#Seoul-Mac"
        var nodesModel = SyncNodesDocument.combine(
            device: nodeShared + "\n" + nodeDevice + "\n",
            cloud: nodeShared + "\n" + nodeCloud + "\n"
        )
        XCTAssertEqual(nodesModel.items.count, 3)
        XCTAssertEqual(nodesModel.items.map(\.title), ["Tokyo-A", "Osaka-iPhone", "Seoul-Mac"])
        XCTAssertEqual(nodesModel.items.map(\.origin), [.both, .device, .cloud])
        XCTAssertFalse(nodesModel.items[0].subtitle.contains("secret-a"), "Node subtitle must never leak credentials")
        nodesModel.items[1].isEnabled = false
        let renderedNodes = nodesModel.render()
        XCTAssertTrue(renderedNodes.contains(nodeShared))
        XCTAssertFalse(renderedNodes.contains(nodeDevice))
        XCTAssertTrue(renderedNodes.contains(nodeCloud))

        // 2. policy.json (minified single-line JSON on both sides!)
        let devicePolicy = #"[{"match":"*.shared.example","action":"direct"},{"match":"*.conflict.example","action":"direct"},{"match":"*.iphone.example","action":"proxy"}]"#
        let cloudPolicy = #"[{"match":"*.shared.example","action":"direct"},{"match":"*.conflict.example","action":"proxy"},{"match":"*.mac.example","action":"reject"}]"#
        var policyModel = try SyncPolicyDocument.combine(device: devicePolicy, cloud: cloudPolicy)
        XCTAssertEqual(policyModel.items.count, 4)
        let conflictRuleIdx = try XCTUnwrap(policyModel.items.firstIndex(where: { $0.match == "*.conflict.example" }))
        XCTAssertEqual(policyModel.items[conflictRuleIdx].origin, .conflict)
        policyModel.items[conflictRuleIdx].selectedAction = "proxy"
        policyModel.addRule(match: "*.added.example", action: "direct")
        let renderedPolicy = try policyModel.render()
        let decodedPolicies = try JSONDecoder().decode([SyncPolicy].self, from: Data(renderedPolicy.utf8))
        XCTAssertEqual(decodedPolicies.map(\.match), [
            "*.shared.example", "*.conflict.example", "*.iphone.example", "*.mac.example", "*.added.example",
        ])
        XCTAssertEqual(decodedPolicies[1].action, "proxy")

        // 3. subscriptions.json
        let deviceSubs = #"[{"name":"Main","url":"https://subs.example/a?token=secret1","format":"auto"}]"#
        let cloudSubs = #"[{"name":"Main","url":"https://subs.example/a?token=secret1","format":"auto"},{"name":"Backup","url":"https://subs.example/b?token=secret2","format":"singbox"}]"#
        let subsModel = try SyncSubscriptionsDocument.combine(device: deviceSubs, cloud: cloudSubs)
        XCTAssertEqual(subsModel.items.count, 2)
        XCTAssertFalse(subsModel.items[0].maskedURL.contains("secret1"))
        let decodedSubs = try JSONDecoder().decode([SyncSubscription].self, from: Data(subsModel.render().utf8))
        XCTAssertEqual(decodedSubs.map(\.name), ["Main", "Backup"])

        // 4. groups.json
        let deviceGroups = #"{"RealityAuto":["Node-1","Node-2"]}"#
        let cloudGroups = #"{"OthersAuto":["Legacy-1"],"RealityAuto":["Node-2","Node-3"]}"#
        var groupsModel = try SyncGroupsDocument.combine(device: deviceGroups, cloud: cloudGroups)
        XCTAssertEqual(groupsModel.items.map { "\($0.group):\($0.member)" }, [
            "RealityAuto:Node-1",
            "RealityAuto:Node-2",
            "RealityAuto:Node-3",
            "OthersAuto:Legacy-1",
        ])
        if let idx = groupsModel.items.firstIndex(where: { $0.member == "Node-1" }) {
            groupsModel.items[idx].isEnabled = false
        }
        let decodedGroups = try AutomaticGroupSources.decode(Data(groupsModel.render().utf8))
        XCTAssertEqual(decodedGroups["RealityAuto"], ["Node-2", "Node-3"])
        XCTAssertEqual(decodedGroups["OthersAuto"], ["Legacy-1"])
    }

    func testPlanUseSpecificConfSourceAndCombineAll() throws {
        let snapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/imported.conf", localContent: "[Rule]\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n", remoteContent: nil),
                SyncConflictFile(name: "conf/macOS.conf", localContent: nil, remoteContent: "[Rule]\nDOMAIN,mac.example,PROXY\nFINAL,PROXY\n"),
                SyncConflictFile(name: "policy.json", localContent: #"[{"match":"*.a.example","action":"direct"}]"#, remoteContent: #"[{"match":"*.b.example","action":"proxy"}]"#),
            ],
            mainConfConflict: SyncMainConfConflict(localMainConf: "conf/imported.conf", remoteMainConf: "conf/macOS.conf")
        )

        // 1. Use a specific .conf file from a specific source ("Use conf/macOS.conf from S3") resolves the whole conf group in 1 action.
        var plan = SyncConflictResolutionPlan()
        plan.useSpecificConf(name: "conf/macOS.conf", source: .cloud, in: snapshot, allowDeletion: true)
        XCTAssertEqual(plan.selectedMainConf, "conf/macOS.conf")
        XCTAssertEqual(plan.files["conf/macOS.conf"], .useCloud)
        XCTAssertEqual(plan.files["conf/imported.conf"], .delete)

        // 2. Combine all resolves both differently-named .conf files AND minified policy.json into valid merged content.
        var combinedPlan = SyncConflictResolutionPlan()
        try combinedPlan.combineAll(in: snapshot, allowDeletion: true)
        XCTAssertTrue(combinedPlan.isComplete(for: snapshot))
        XCTAssertEqual(combinedPlan.selectedMainConf, "conf/macOS.conf")
        XCTAssertEqual(combinedPlan.files["conf/imported.conf"], .delete)
        guard case .custom(let mergedConf)? = combinedPlan.files["conf/macOS.conf"] else {
            return XCTFail("Expected custom combined conf/macOS.conf")
        }
        XCTAssertTrue(mergedConf.contains("DOMAIN,iphone.example,PROXY"))
        XCTAssertTrue(mergedConf.contains("DOMAIN,mac.example,PROXY"))
        guard case .custom(let mergedPolicy)? = combinedPlan.files["policy.json"] else {
            return XCTFail("Expected custom combined policy.json")
        }
        let policies = try JSONDecoder().decode([SyncPolicy].self, from: Data(mergedPolicy.utf8))
        XCTAssertEqual(policies.count, 2)
    }

    func testConflictUnitsCompletePlanWhenEachVisibleItemIsSelectedIndividually() throws {
        // Case A: mainConfConflict where iPhone has no .conf ("") while S3 has conf/macOS.conf, plus nodes.txt & policy.json (3 units).
        let emptyLocalMainSnapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/macOS.conf", localContent: nil, remoteContent: "[Rule]\nDOMAIN,mac.example,PROXY\nFINAL,PROXY\n"),
                SyncConflictFile(name: "nodes.txt", localContent: "trojan://a@192.0.2.1:443#A\n", remoteContent: "trojan://b@192.0.2.2:443#B\n"),
                SyncConflictFile(name: "policy.json", localContent: #"[{"match":"*.a.example","action":"direct"}]"#, remoteContent: #"[{"match":"*.b.example","action":"proxy"}]"#),
            ],
            mainConfConflict: SyncMainConfConflict(localMainConf: "", remoteMainConf: "conf/macOS.conf")
        )
        let unitsA = emptyLocalMainSnapshot.conflictUnits(allowDeletion: true)
        XCTAssertEqual(unitsA.count, 3)

        var planA = SyncConflictResolutionPlan()
        // User selects iPhone/Delete on unit 0 (keeping no .conf!), Cloud on unit 1, Combine on unit 2.
        planA.applyUnitChoice(.delete, for: unitsA[0], in: emptyLocalMainSnapshot, allowDeletion: true)
        planA.applyUnitChoice(.cloud, for: unitsA[1], in: emptyLocalMainSnapshot, allowDeletion: true)
        planA.applyUnitChoice(.combine, for: unitsA[2], in: emptyLocalMainSnapshot, allowDeletion: true)
        XCTAssertTrue(planA.isComplete(for: emptyLocalMainSnapshot), "Plan must be complete when all 3 units are selected even if surviving main_conf is empty")

        // Case B: Differently-named .conf pair + nodes.txt + subscriptions.json (4 raw files collapsed into 3 visible units).
        let pairedSnapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/imported.conf", localContent: "[Rule]\nDOMAIN,iphone.example,PROXY\nFINAL,DIRECT\n", remoteContent: nil),
                SyncConflictFile(name: "conf/macOS.conf", localContent: nil, remoteContent: "[Rule]\nDOMAIN,mac.example,PROXY\nFINAL,PROXY\n"),
                SyncConflictFile(name: "nodes.txt", localContent: "trojan://a@192.0.2.1:443#A\n", remoteContent: "trojan://b@192.0.2.2:443#B\n"),
                SyncConflictFile(name: "subscriptions.json", localContent: #"[{"name":"A","url":"https://a.example/sub","format":"auto"}]"#, remoteContent: #"[{"name":"B","url":"https://b.example/sub","format":"auto"}]"#),
            ],
            mainConfConflict: SyncMainConfConflict(localMainConf: "conf/imported.conf", remoteMainConf: "conf/macOS.conf")
        )
        let unitsB = pairedSnapshot.conflictUnits(allowDeletion: true)
        XCTAssertEqual(unitsB.count, 3, "Differently-named root .conf pair + 2 files must present exactly 3 selectable units")

        var planB = SyncConflictResolutionPlan()
        planB.applyUnitChoice(.device, for: unitsB[0], in: pairedSnapshot, allowDeletion: true)
        planB.applyUnitChoice(.cloud, for: unitsB[1], in: pairedSnapshot, allowDeletion: true)
        planB.applyUnitChoice(.combine, for: unitsB[2], in: pairedSnapshot, allowDeletion: true)
        XCTAssertEqual(planB.resolvedUnitCount(for: unitsB), 3)
        XCTAssertTrue(planB.isComplete(for: pairedSnapshot))
        XCTAssertEqual(planB.s3Payload(for: pairedSnapshot).mainConf, "conf/imported.conf")

        // Case C: Two separate .conf files that BOTH exist on both sides alongside mainConfConflict (3 units total) resolved individually.
        let dualBothSidesSnapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/a.conf", localContent: "[Rule]\nDOMAIN,a1.example,PROXY\n", remoteContent: "[Rule]\nDOMAIN,a2.example,PROXY\n"),
                SyncConflictFile(name: "conf/b.conf", localContent: "[Rule]\nDOMAIN,b1.example,DIRECT\n", remoteContent: "[Rule]\nDOMAIN,b2.example,DIRECT\n"),
                SyncConflictFile(name: "nodes.txt", localContent: "trojan://a@192.0.2.1:443#A\n", remoteContent: "trojan://b@192.0.2.2:443#B\n"),
            ],
            mainConfConflict: SyncMainConfConflict(localMainConf: "conf/a.conf", remoteMainConf: "conf/b.conf")
        )
        let unitsC = dualBothSidesSnapshot.conflictUnits(allowDeletion: true)
        XCTAssertEqual(unitsC.count, 3)
        var planC = SyncConflictResolutionPlan()
        planC.applyUnitChoice(.device, for: unitsC[0], in: dualBothSidesSnapshot, allowDeletion: true)
        planC.applyUnitChoice(.cloud, for: unitsC[1], in: dualBothSidesSnapshot, allowDeletion: true)
        planC.applyUnitChoice(.combine, for: unitsC[2], in: dualBothSidesSnapshot, allowDeletion: true)
        XCTAssertTrue(planC.isComplete(for: dualBothSidesSnapshot))
        XCTAssertEqual(planC.s3Payload(for: dualBothSidesSnapshot).mainConf, "conf/b.conf")
    }

    func testFastOverviewSummaryAndLargeConfParseCompleteQuickly() {
        let bulkA = (0..<6000).map { "DOMAIN-SUFFIX,fast-\($0).example.com,PROXY // inline note \($0)" }.joined(separator: "\n")
        let bulkB = (0..<6000).map { "DOMAIN-SUFFIX,fast-\($0).example.com,PROXY // inline note \($0)" }.joined(separator: "\n")
        let confA = "[General]\ndns-server = 192.0.2.53\n[Rule]\nRULE-SET,https://rules.example/list.txt,PROXY // keep https url\n\(bulkA)\nFINAL,DIRECT\n"
        let confB = "[General]\ndns-server = 1.1.1.1\n[Rule]\nRULE-SET,https://rules.example/list.txt,PROXY // keep https url\nDOMAIN,extra.example,DIRECT\n\(bulkB)\nFINAL,PROXY\n"
        let nodesA = (0..<100).map { "vless://00000000-0000-4000-8000-000000000001@n\($0).relay.example:443#N\($0)" }.joined(separator: "\n") + "\n"
        let nodesB = nodesA + "trojan://pw@extra.relay.example:443#Extra\n"

        let snapshot = SyncConflictSnapshot(
            remoteLabel: "S3",
            files: [
                SyncConflictFile(name: "conf/imported.conf", localContent: confA, remoteContent: confB),
                SyncConflictFile(name: "nodes.txt", localContent: nodesA, remoteContent: nodesB),
                SyncConflictFile(name: "policy.json", localContent: #"[{"match":"*.a.example","action":"direct"}]"#, remoteContent: #"[{"match":"*.b.example","action":"proxy"},{"match":"*.c.example","action":"reject"}]"#),
            ]
        )

        var overviewElapsedMs = Double.greatestFiniteMagnitude
        var units: [SyncConflictUnit] = []
        for _ in 0..<2 {
            let t0 = CFAbsoluteTimeGetCurrent()
            units = snapshot.conflictUnits(allowDeletion: true)
            overviewElapsedMs = min(overviewElapsedMs, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        XCTAssertLessThan(overviewElapsedMs, 40.0, "Overview unit metadata must use lightweight O(N) scanning without full document parsing")
        XCTAssertEqual(units.count, 3)
        XCTAssertTrue(units[0].countsSubtitle.contains("6001") && units[0].countsSubtitle.contains("6002"), units[0].countsSubtitle)
        XCTAssertTrue(units[1].countsSubtitle.contains("100") && units[1].countsSubtitle.contains("101"), units[1].countsSubtitle)

        var combineElapsedMs = Double.greatestFiniteMagnitude
        var combined = SyncConfDocument.parse(single: "", origin: .device)
        for _ in 0..<2 {
            let t1 = CFAbsoluteTimeGetCurrent()
            combined = SyncConfDocument.combine(device: confA, cloud: confB)
            combineElapsedMs = min(combineElapsedMs, (CFAbsoluteTimeGetCurrent() - t1) * 1000.0)
        }
        XCTAssertLessThan(combineElapsedMs, 300.0, "UTF-8 inline comment scanner must avoid per-line Character array heap allocations")
        XCTAssertEqual(combined.rules.count, 6002)
        XCTAssertEqual(combined.rules.first?.matchValue, "https://rules.example/list.txt")
        XCTAssertEqual(combined.rules.first?.renderLine(), "RULE-SET,https://rules.example/list.txt,PROXY // keep https url")
    }
}
