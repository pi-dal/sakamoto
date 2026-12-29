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
}
