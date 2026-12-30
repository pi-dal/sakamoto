import Foundation

public enum SyncSourceSide: String, CaseIterable, Equatable, Sendable {
    case device
    case cloud
}

public enum SyncItemOrigin: String, Equatable, Sendable {
    case both
    case device
    case cloud
    case conflict
    case added
}

public enum SyncSourceKind: Equatable, Sendable {
    case conf
    case nodes
    case policy
    case subscriptions
    case groups
    case other

    public static func classify(_ fileName: String) -> SyncSourceKind {
        let lower = fileName.lowercased()
        if lower.hasSuffix(".conf") { return .conf }
        switch fileName {
        case "nodes.txt": return .nodes
        case "policy.json": return .policy
        case "subscriptions.json": return .subscriptions
        case AutomaticGroupSources.fileName: return .groups
        default: return .other
        }
    }
}

public enum SyncSourceCombiner {
    /// Combine two versions of a known source file into guaranteed-valid merged text.
    public static func combineText(fileName: String, device: String, cloud: String) throws -> String {
        switch SyncSourceKind.classify(fileName) {
        case .conf:
            return SyncConfDocument.combine(device: device, cloud: cloud).render()
        case .nodes:
            return SyncNodesDocument.combine(device: device, cloud: cloud).render()
        case .policy:
            return try SyncPolicyDocument.combine(device: device, cloud: cloud).render()
        case .subscriptions:
            return try SyncSubscriptionsDocument.combine(device: device, cloud: cloud).render()
        case .groups:
            return try SyncGroupsDocument.combine(device: device, cloud: cloud).render()
        case .other:
            let analysis = SyncConflictDiff.analyze(device: device, cloud: cloud)
            let choices = Dictionary(uniqueKeysWithValues: analysis.segments.compactMap { seg -> (Int, DiffHunkChoice)? in
                guard case .conflict = seg.kind else { return nil }
                return (seg.id, .bothDeviceFirst)
            })
            return analysis.assemble(choices: choices)
        }
    }

    /// Concise human-readable item count for conflict cards ("312 rules", "4 nodes", ...).
    /// Uses single-pass UTF-8 scanning so multi-thousand-line files take <1 ms without full AST parsing.
    public static func itemSummary(fileName: String, content: String) -> String {
        switch SyncSourceKind.classify(fileName) {
        case .conf:
            let count = fastCountConfRules(content)
            return count == 1 ? "1 rule" : "\(count) rules"
        case .nodes:
            let count = fastCountNonCommentLines(content)
            return count == 1 ? "1 node" : "\(count) nodes"
        case .policy:
            let count = fastCountJSONArray(content)
            return count == 1 ? "1 rule" : "\(count) rules"
        case .subscriptions:
            let count = fastCountJSONArray(content)
            return count == 1 ? "1 feed" : "\(count) feeds"
        case .groups:
            let count = fastCountGroupsExclusions(content)
            return count == 1 ? "1 exclusion" : "\(count) exclusions"
        case .other:
            let lines = fastCountTotalLines(content)
            return lines == 1 ? "1 line" : "\(lines) lines"
        }
    }

    public static func fastCountConfRules(_ content: String) -> Int {
        var inRuleSection = false
        var count = 0
        let utf8 = content.utf8
        var lineStart = utf8.startIndex
        let end = utf8.endIndex

        while lineStart < end {
            var lineEnd = lineStart
            while lineEnd < end && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
            }
            // Trim leading/trailing ASCII whitespace & CR
            var s = lineStart
            var e = lineEnd
            if s == utf8.startIndex && utf8.count >= 3 {
                // UTF-8 BOM (EF BB BF)
                let b1 = utf8.index(after: s)
                let b2 = utf8.index(after: b1)
                if utf8[s] == 0xEF && utf8[b1] == 0xBB && utf8[b2] == 0xBF {
                    s = utf8.index(after: b2)
                }
            }
            while s < e && (utf8[s] == 0x20 || utf8[s] == 0x09 || utf8[s] == 0x0D) {
                s = utf8.index(after: s)
            }
            while e > s {
                let prev = utf8.index(before: e)
                if utf8[prev] == 0x20 || utf8[prev] == 0x09 || utf8[prev] == 0x0D {
                    e = prev
                } else {
                    break
                }
            }
            if s < e {
                let first = utf8[s]
                if first == 0x5B { // '['
                    // Strip trailing inline comment if any before checking ']'
                    var headerEnd = e
                    var cur = s
                    while cur < e {
                        if utf8[cur] == 0x20 || utf8[cur] == 0x09 {
                            let n1 = utf8.index(after: cur)
                            if n1 < e && utf8[n1] == 0x2F {
                                let n2 = utf8.index(after: n1)
                                if n2 < e && utf8[n2] == 0x2F {
                                    headerEnd = cur
                                    break
                                }
                            }
                        }
                        cur = utf8.index(after: cur)
                    }
                    while headerEnd > s {
                        let prev = utf8.index(before: headerEnd)
                        if utf8[prev] == 0x20 || utf8[prev] == 0x09 {
                            headerEnd = prev
                        } else {
                            break
                        }
                    }
                    let lastIdx = utf8.index(before: headerEnd)
                    if lastIdx > s && utf8[lastIdx] == 0x5D { // ']'
                        let innerStart = utf8.index(after: s)
                        let headerName = String(content[innerStart..<lastIdx]).trimmingCharacters(in: .whitespaces).lowercased()
                        inRuleSection = (headerName == "rule")
                    }
                } else if inRuleSection && first != 0x23 && first != 0x3B { // not '#' or ';'
                    var isComment = false
                    if first == 0x2F {
                        let n1 = utf8.index(after: s)
                        if n1 < e && utf8[n1] == 0x2F { isComment = true }
                    }
                    if !isComment {
                        // Exclude FINAL,... from rule count (matches SyncConfDocument.rules.count)
                        var isFinal = false
                        let finalBytes: [UInt8] = [0x46, 0x49, 0x4E, 0x41, 0x4C] // FINAL
                        var cursor = s
                        var matched = 0
                        while cursor < e && matched < 5 {
                            let ch = utf8[cursor] & ~0x20 // ASCII uppercase
                            if ch != finalBytes[matched] { break }
                            matched += 1
                            cursor = utf8.index(after: cursor)
                        }
                        if matched == 5 {
                            while cursor < e && (utf8[cursor] == 0x20 || utf8[cursor] == 0x09) {
                                cursor = utf8.index(after: cursor)
                            }
                            if cursor < e && utf8[cursor] == 0x2C { // ','
                                isFinal = true
                            }
                        }
                        if !isFinal {
                            // Verify it has at least one comma (valid rule shape)
                            var comma = s
                            while comma < e {
                                if utf8[comma] == 0x2C {
                                    count += 1
                                    break
                                }
                                comma = utf8.index(after: comma)
                            }
                        }
                    }
                }
            }
            lineStart = lineEnd < end ? utf8.index(after: lineEnd) : end
        }
        return count
    }

    private static func fastCountNonCommentLines(_ content: String) -> Int {
        var count = 0
        let utf8 = content.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        while i < end {
            var lineEnd = i
            while lineEnd < end && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
            }
            var s = i
            while s < lineEnd && (utf8[s] == 0x20 || utf8[s] == 0x09 || utf8[s] == 0x0D) {
                s = utf8.index(after: s)
            }
            if s < lineEnd && utf8[s] != 0x23 {
                count += 1
            }
            i = lineEnd < end ? utf8.index(after: lineEnd) : end
        }
        return count
    }

    private static func fastCountTotalLines(_ content: String) -> Int {
        guard !content.isEmpty else { return 0 }
        var newlines = 0
        for b in content.utf8 where b == 0x0A { newlines += 1 }
        return content.utf8.last == 0x0A ? max(1, newlines) : (newlines + 1)
    }

    private static func fastCountJSONArray(_ content: String) -> Int {
        guard let data = content.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            return 0
        }
        return arr.count
    }

    private static func fastCountGroupsExclusions(_ content: String) -> Int {
        guard let data = content.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: [Any]] else {
            return 0
        }
        return dict.values.reduce(0) { $0 + $1.count }
    }

    /// Pretty-print structured JSON before opening the Advanced Raw Text fallback.
    public static func prettyTextForRawEditor(fileName: String, content: String) -> String {
        switch SyncSourceKind.classify(fileName) {
        case .policy, .subscriptions, .groups:
            guard let data = content.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
                return content
            }
            return String(decoding: pretty, as: UTF8.self) + "\n"
        default:
            return content
        }
    }
}

// MARK: - 1. Shadowrocket .conf Structured Document & O(N) Semantic Combiner

public struct SyncConfDocument: Equatable, Sendable {
    public struct SettingItem: Identifiable, Equatable, Sendable {
        public let id: String
        public var key: String
        public var deviceValue: String?
        public var cloudValue: String?
        public var selectedValue: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool

        public var hasValueConflict: Bool {
            if let d = deviceValue, let c = cloudValue { return d != c }
            return false
        }

        public mutating func selectDevice() {
            if let deviceValue { selectedValue = deviceValue }
        }

        public mutating func selectCloud() {
            if let cloudValue { selectedValue = cloudValue }
        }
    }

    public struct IncludeItem: Identifiable, Equatable, Sendable {
        public var id: String { value }
        public var value: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool
    }

    public struct RuleItem: Identifiable, Equatable, Sendable {
        public let id: String
        public var ruleType: String
        public var matchValue: String
        public var deviceTarget: String?
        public var cloudTarget: String?
        public var selectedTarget: String
        public var extraOptions: [String]
        public var inlineComment: String?
        public var origin: SyncItemOrigin
        public var isEnabled: Bool

        public var displayPredicate: String {
            ConfRulePresentation.displayLine("\(ruleType),\(matchValue)")
        }

        public func renderLine() -> String {
            var parts = [ruleType, matchValue, selectedTarget]
            parts.append(contentsOf: extraOptions)
            let base = parts.joined(separator: ",")
            if let inlineComment, !inlineComment.isEmpty {
                return base + " //" + inlineComment
            }
            return base
        }
    }

    public struct FinalItem: Equatable, Sendable {
        public var deviceTarget: String?
        public var cloudTarget: String?
        public var selectedTarget: String
        public var extraOptions: [String]
        public var isPresent: Bool

        public var hasValueConflict: Bool {
            if let d = deviceTarget, let c = cloudTarget { return d.uppercased() != c.uppercased() }
            return false
        }

        public func renderLine() -> String? {
            guard isPresent, !selectedTarget.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            var parts = ["FINAL", selectedTarget]
            parts.append(contentsOf: extraOptions)
            return parts.joined(separator: ",")
        }
    }

    public struct ExtraSection: Identifiable, Equatable, Sendable {
        public var id: String { header.lowercased() }
        public var header: String
        public var lines: [String]
    }

    public static let supportedRuleTypes = [
        "DOMAIN-SUFFIX", "DOMAIN", "DOMAIN-KEYWORD", "IP-CIDR", "IP-CIDR6", "GEOIP", "RULE-SET",
    ]
    public static let commonTargets = ["PROXY", "DIRECT", "REJECT"]

    public var preambleComments: [String]
    public var generalSettings: [SettingItem]
    public var includes: [IncludeItem]
    public var rules: [RuleItem]
    public var finalRule: FinalItem
    public var extraSections: [ExtraSection]

    private struct ParsedSingle {
        var preamble: [String] = []
        var generalOrder: [String] = []
        var generalValues: [String: String] = [:]
        var includes: [String] = []
        var rules: [ParsedRule] = []
        var finalTarget: String?
        var finalOptions: [String] = []
        var extraOrder: [String] = []
        var extraHeaders: [String: String] = [:]
        var extraLines: [String: [String]] = [:]
    }

    private struct ParsedRule {
        var dedupKey: String
        var ruleType: String
        var matchValue: String
        var target: String
        var extraOptions: [String]
        var inlineComment: String?
    }

    private static func splitInlineComment(_ raw: String) -> (code: String, comment: String?) {
        // Mirror pkg/mobileconf/document.go (`\s//`) via zero-allocation UTF-8 scan so https:// survives.
        let utf8 = raw.utf8
        guard utf8.count >= 3 else {
            return (raw.trimmingCharacters(in: .whitespaces), nil)
        }
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            let b0 = utf8[idx]
            if b0 == 0x20 || b0 == 0x09 {
                let n1 = utf8.index(after: idx)
                if n1 < end && utf8[n1] == 0x2F {
                    let n2 = utf8.index(after: n1)
                    if n2 < end && utf8[n2] == 0x2F {
                        let n3 = utf8.index(after: n2)
                        let code = String(raw[..<idx]).trimmingCharacters(in: .whitespaces)
                        let comment = String(raw[n3...])
                        return (code, comment)
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return (raw.trimmingCharacters(in: .whitespaces), nil)
    }

    private static func parseRaw(_ content: String) -> ParsedSingle {
        var out = ParsedSingle()
        var text = content.replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }

        var section = ""
        for rawLine in text.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let (uncommentedHeader, _) = splitInlineComment(trimmed)
            if uncommentedHeader.hasPrefix("[") && uncommentedHeader.hasSuffix("]") {
                let name = String(uncommentedHeader.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                section = name.lowercased()
                if section != "general" && section != "rule" {
                    if out.extraHeaders[section] == nil {
                        out.extraOrder.append(section)
                        out.extraHeaders[section] = name
                    }
                }
                continue
            }

            if section.isEmpty {
                if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") || trimmed.hasPrefix(";") {
                    out.preamble.append(trimmed)
                }
                continue
            }

            switch section {
            case "general":
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix(";") else { continue }
                let (code, _) = splitInlineComment(trimmed)
                guard let eq = code.firstIndex(of: "=") else { continue }
                let key = code[..<eq].trimmingCharacters(in: .whitespaces)
                let val = code[code.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { continue }
                if key.lowercased() == "include" {
                    for part in val.split(separator: ",") {
                        let inc = part.trimmingCharacters(in: .whitespaces)
                        if !inc.isEmpty && !out.includes.contains(inc) {
                            out.includes.append(inc)
                        }
                    }
                } else {
                    if out.generalValues[key] == nil {
                        out.generalOrder.append(key)
                    }
                    out.generalValues[key] = val
                }

            case "rule":
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix(";") else { continue }
                let (code, comment) = splitInlineComment(trimmed)
                guard !code.isEmpty else { continue }
                let parts = code.split(separator: ",", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                let rt = parts[0].uppercased()
                if rt == "FINAL" && parts.count >= 2 {
                    out.finalTarget = parts[1]
                    out.finalOptions = parts.count > 2 ? Array(parts.dropFirst(2)).filter { !$0.isEmpty } : []
                } else if parts.count >= 3 {
                    let matchVal = parts[1]
                    let target = parts[2]
                    let extras = parts.count > 3 ? Array(parts.dropFirst(3)).filter { !$0.isEmpty } : []
                    let key = "\(rt)|\(matchVal)"
                    out.rules.append(ParsedRule(
                        dedupKey: key,
                        ruleType: rt,
                        matchValue: matchVal,
                        target: target,
                        extraOptions: extras,
                        inlineComment: comment
                    ))
                } else if parts.count == 2 {
                    let key = "\(rt)|\(parts[1])"
                    out.rules.append(ParsedRule(
                        dedupKey: key,
                        ruleType: rt,
                        matchValue: parts[1],
                        target: "PROXY",
                        extraOptions: [],
                        inlineComment: comment
                    ))
                }

            default:
                guard !trimmed.isEmpty else { continue }
                out.extraLines[section, default: []].append(trimmed)
            }
        }
        return out
    }

    public static func parse(single content: String, origin: SyncItemOrigin = .device) -> SyncConfDocument {
        let p = parseRaw(content)
        let settings = p.generalOrder.compactMap { key -> SettingItem? in
            guard let val = p.generalValues[key] else { return nil }
            return SettingItem(
                id: "setting:\(key)",
                key: key,
                deviceValue: origin == .cloud ? nil : val,
                cloudValue: origin == .cloud ? val : nil,
                selectedValue: val,
                origin: origin,
                isEnabled: true
            )
        }
        let incs = p.includes.map { IncludeItem(value: $0, origin: origin, isEnabled: true) }
        var seenRuleKeys = Set<String>()
        var ruleItems: [RuleItem] = []
        for (idx, r) in p.rules.enumerated() {
            let uniqueID = seenRuleKeys.insert(r.dedupKey).inserted ? r.dedupKey : "\(r.dedupKey)#\(idx)"
            ruleItems.append(RuleItem(
                id: uniqueID,
                ruleType: r.ruleType,
                matchValue: r.matchValue,
                deviceTarget: origin == .cloud ? nil : r.target,
                cloudTarget: origin == .cloud ? r.target : nil,
                selectedTarget: r.target,
                extraOptions: r.extraOptions,
                inlineComment: r.inlineComment,
                origin: origin,
                isEnabled: true
            ))
        }
        let finalItem = FinalItem(
            deviceTarget: origin == .cloud ? nil : p.finalTarget,
            cloudTarget: origin == .cloud ? p.finalTarget : nil,
            selectedTarget: p.finalTarget ?? "DIRECT",
            extraOptions: p.finalOptions,
            isPresent: p.finalTarget != nil
        )
        let extras = p.extraOrder.compactMap { sec -> ExtraSection? in
            guard let header = p.extraHeaders[sec], let lines = p.extraLines[sec], !lines.isEmpty else { return nil }
            return ExtraSection(header: header, lines: lines)
        }
        return SyncConfDocument(
            preambleComments: p.preamble,
            generalSettings: settings,
            includes: incs,
            rules: ruleItems,
            finalRule: finalItem,
            extraSections: extras
        )
    }

    public static func combine(device: String, cloud: String) -> SyncConfDocument {
        let d = parseRaw(device)
        let c = parseRaw(cloud)

        // Preamble comments (deduplicated)
        var preamble: [String] = []
        var seenPreamble = Set<String>()
        for line in d.preamble + c.preamble where seenPreamble.insert(line).inserted {
            preamble.append(line)
        }

        // [General] settings
        var settingKeys: [String] = []
        var seenKeys = Set<String>()
        for key in d.generalOrder + c.generalOrder where seenKeys.insert(key).inserted {
            settingKeys.append(key)
        }
        let settings: [SettingItem] = settingKeys.map { key in
            let dv = d.generalValues[key]
            let cv = c.generalValues[key]
            let origin: SyncItemOrigin
            let chosen: String
            switch (dv, cv) {
            case (let l?, let r?):
                origin = (l == r) ? .both : .conflict
                chosen = l
            case (let l?, nil):
                origin = .device
                chosen = l
            case (nil, let r?):
                origin = .cloud
                chosen = r
            case (nil, nil):
                origin = .both
                chosen = ""
            }
            return SettingItem(
                id: "setting:\(key)",
                key: key,
                deviceValue: dv,
                cloudValue: cv,
                selectedValue: chosen,
                origin: origin,
                isEnabled: true
            )
        }

        // [General] include = ...
        let dIncSet = Set(d.includes)
        let cIncSet = Set(c.includes)
        var orderedIncs: [String] = []
        var seenIncs = Set<String>()
        for inc in d.includes + c.includes where seenIncs.insert(inc).inserted {
            orderedIncs.append(inc)
        }
        let includes: [IncludeItem] = orderedIncs.map { inc in
            let origin: SyncItemOrigin
            switch (dIncSet.contains(inc), cIncSet.contains(inc)) {
            case (true, true): origin = .both
            case (true, false): origin = .device
            default: origin = .cloud
            }
            return IncludeItem(value: inc, origin: origin, isEnabled: true)
        }

        // [Rule] O(N) indexed merge by dedupKey (ruleType|matchValue)
        var cloudByKey: [String: ParsedRule] = [:]
        for r in c.rules where cloudByKey[r.dedupKey] == nil {
            cloudByKey[r.dedupKey] = r
        }
        var consumedCloudKeys = Set<String>()
        var mergedRules: [RuleItem] = []
        mergedRules.reserveCapacity(d.rules.count + c.rules.count)
        var seenDeviceKeys = Set<String>()

        for r in d.rules {
            guard seenDeviceKeys.insert(r.dedupKey).inserted else { continue }
            if let cr = cloudByKey[r.dedupKey] {
                consumedCloudKeys.insert(r.dedupKey)
                let sameTarget = r.target.uppercased() == cr.target.uppercased()
                let extras = r.extraOptions.isEmpty ? cr.extraOptions : r.extraOptions
                mergedRules.append(RuleItem(
                    id: r.dedupKey,
                    ruleType: r.ruleType,
                    matchValue: r.matchValue,
                    deviceTarget: r.target,
                    cloudTarget: cr.target,
                    selectedTarget: r.target,
                    extraOptions: extras,
                    inlineComment: r.inlineComment ?? cr.inlineComment,
                    origin: sameTarget ? .both : .conflict,
                    isEnabled: true
                ))
            } else {
                mergedRules.append(RuleItem(
                    id: r.dedupKey,
                    ruleType: r.ruleType,
                    matchValue: r.matchValue,
                    deviceTarget: r.target,
                    cloudTarget: nil,
                    selectedTarget: r.target,
                    extraOptions: r.extraOptions,
                    inlineComment: r.inlineComment,
                    origin: .device,
                    isEnabled: true
                ))
            }
        }

        var seenCloudOnly = Set<String>()
        for cr in c.rules where !consumedCloudKeys.contains(cr.dedupKey) {
            guard seenCloudOnly.insert(cr.dedupKey).inserted else { continue }
            mergedRules.append(RuleItem(
                id: cr.dedupKey,
                ruleType: cr.ruleType,
                matchValue: cr.matchValue,
                deviceTarget: nil,
                cloudTarget: cr.target,
                selectedTarget: cr.target,
                extraOptions: cr.extraOptions,
                inlineComment: cr.inlineComment,
                origin: .cloud,
                isEnabled: true
            ))
        }

        // FINAL rule (always rendered last in [Rule])
        let hasFinal = d.finalTarget != nil || c.finalTarget != nil
        let chosenFinal = d.finalTarget ?? c.finalTarget ?? "DIRECT"
        let finalOpts = !d.finalOptions.isEmpty ? d.finalOptions : c.finalOptions
        let finalItem = FinalItem(
            deviceTarget: d.finalTarget,
            cloudTarget: c.finalTarget,
            selectedTarget: chosenFinal,
            extraOptions: finalOpts,
            isPresent: hasFinal
        )

        // Extra sections ([Host], [URL Rewrite], [MITM], etc.)
        var extraKeys: [String] = []
        var seenExtra = Set<String>()
        for sec in d.extraOrder + c.extraOrder where seenExtra.insert(sec).inserted {
            extraKeys.append(sec)
        }
        let extraSections: [ExtraSection] = extraKeys.compactMap { sec in
            let header = d.extraHeaders[sec] ?? c.extraHeaders[sec] ?? sec
            var unionLines: [String] = []
            var seenLine = Set<String>()
            for line in (d.extraLines[sec] ?? []) + (c.extraLines[sec] ?? []) where seenLine.insert(line).inserted {
                unionLines.append(line)
            }
            guard !unionLines.isEmpty else { return nil }
            return ExtraSection(header: header, lines: unionLines)
        }

        return SyncConfDocument(
            preambleComments: preamble,
            generalSettings: settings,
            includes: includes,
            rules: mergedRules,
            finalRule: finalItem,
            extraSections: extraSections
        )
    }

    public var differenceCount: Int {
        let settingDiffs = generalSettings.filter { $0.origin != .both }.count
        let includeDiffs = includes.filter { $0.origin != .both }.count
        let ruleDiffs = rules.filter { $0.origin != .both }.count
        let finalDiff = finalRule.hasValueConflict ? 1 : 0
        return settingDiffs + includeDiffs + ruleDiffs + finalDiff
    }

    public mutating func addRule(type: String, matchValue: String, target: String, noResolve: Bool) {
        let cleanType = type.trimmingCharacters(in: .whitespaces).uppercased()
        let cleanMatch = matchValue.trimmingCharacters(in: .whitespaces)
        let cleanTarget = target.trimmingCharacters(in: .whitespaces)
        guard !cleanType.isEmpty, !cleanMatch.isEmpty, !cleanTarget.isEmpty else { return }
        let key = "\(cleanType)|\(cleanMatch)"
        var extras: [String] = []
        if noResolve && (cleanType == "IP-CIDR" || cleanType == "IP-CIDR6" || cleanType == "GEOIP") {
            extras.append("no-resolve")
        }
        if let existingIdx = rules.firstIndex(where: { $0.id == key }) {
            rules[existingIdx].selectedTarget = cleanTarget
            rules[existingIdx].extraOptions = extras
            rules[existingIdx].isEnabled = true
        } else {
            rules.insert(RuleItem(
                id: key,
                ruleType: cleanType,
                matchValue: cleanMatch,
                deviceTarget: nil,
                cloudTarget: nil,
                selectedTarget: cleanTarget,
                extraOptions: extras,
                inlineComment: nil,
                origin: .added,
                isEnabled: true
            ), at: 0)
        }
    }

    public mutating func addGeneralSetting(key: String, value: String) {
        let k = key.trimmingCharacters(in: .whitespaces)
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty, !v.isEmpty else { return }
        if let idx = generalSettings.firstIndex(where: { $0.key.lowercased() == k.lowercased() }) {
            generalSettings[idx].selectedValue = v
            generalSettings[idx].isEnabled = true
        } else {
            generalSettings.append(SettingItem(
                id: "setting:\(k)",
                key: k,
                deviceValue: nil,
                cloudValue: nil,
                selectedValue: v,
                origin: .added,
                isEnabled: true
            ))
        }
    }

    public func render() -> String {
        var lines: [String] = []
        lines.append(contentsOf: preambleComments)

        let activeSettings = generalSettings.filter { $0.isEnabled && !$0.selectedValue.isEmpty }
        let activeIncludes = includes.filter(\.isEnabled).map(\.value)
        if !activeSettings.isEmpty || !activeIncludes.isEmpty {
            lines.append("[General]")
            for item in activeSettings {
                lines.append("\(item.key) = \(item.selectedValue)")
            }
            if !activeIncludes.isEmpty {
                lines.append("include = " + activeIncludes.joined(separator: ", "))
            }
        }

        let activeRules = rules.filter(\.isEnabled)
        let finalLine = finalRule.renderLine()
        if !activeRules.isEmpty || finalLine != nil || (activeSettings.isEmpty && activeIncludes.isEmpty) {
            lines.append("[Rule]")
            for item in activeRules {
                lines.append(item.renderLine())
            }
            if let finalLine {
                lines.append(finalLine)
            }
        }

        for extra in extraSections where !extra.lines.isEmpty {
            lines.append("[\(extra.header)]")
            lines.append(contentsOf: extra.lines)
        }

        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - 2. nodes.txt Structured Document & Combiner

public struct SyncNodesDocument: Equatable, Sendable {
    public struct NodeItem: Identifiable, Equatable, Sendable {
        public var id: String { rawLink }
        public var rawLink: String
        public var title: String
        public var subtitle: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool
    }

    public var headerComments: [String]
    public var items: [NodeItem]

    public init(headerComments: [String] = [], items: [NodeItem] = []) {
        self.headerComments = headerComments
        self.items = items
    }

    public static func parse(single content: String, origin: SyncItemOrigin = .device) -> SyncNodesDocument {
        let (comments, links) = splitCommentsAndLinks(content)
        var seen = Set<String>()
        var out: [NodeItem] = []
        for link in links where seen.insert(link).inserted {
            let meta = describeShareLink(link)
            out.append(NodeItem(rawLink: link, title: meta.title, subtitle: meta.subtitle, origin: origin, isEnabled: true))
        }
        return SyncNodesDocument(headerComments: comments, items: out)
    }

    public static func combine(device: String, cloud: String) -> SyncNodesDocument {
        let (dComments, dLinks) = splitCommentsAndLinks(device)
        let (cComments, cLinks) = splitCommentsAndLinks(cloud)

        var comments: [String] = []
        var seenComments = Set<String>()
        for c in dComments + cComments where seenComments.insert(c).inserted {
            comments.append(c)
        }

        let dSet = Set(dLinks)
        let cSet = Set(cLinks)
        var ordered: [String] = []
        var seen = Set<String>()
        for link in dLinks + cLinks where seen.insert(link).inserted {
            ordered.append(link)
        }

        let items: [NodeItem] = ordered.map { link in
            let origin: SyncItemOrigin
            switch (dSet.contains(link), cSet.contains(link)) {
            case (true, true): origin = .both
            case (true, false): origin = .device
            default: origin = .cloud
            }
            let meta = describeShareLink(link)
            return NodeItem(rawLink: link, title: meta.title, subtitle: meta.subtitle, origin: origin, isEnabled: true)
        }
        return SyncNodesDocument(headerComments: comments, items: items)
    }

    public mutating func addShareLink(_ raw: String) {
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if let idx = items.firstIndex(where: { $0.rawLink == trimmed }) {
                items[idx].isEnabled = true
            } else {
                let meta = Self.describeShareLink(trimmed)
                items.append(NodeItem(rawLink: trimmed, title: meta.title, subtitle: meta.subtitle, origin: .added, isEnabled: true))
            }
        }
    }

    public func render() -> String {
        var lines: [String] = []
        lines.append(contentsOf: headerComments)
        lines.append(contentsOf: items.filter(\.isEnabled).map(\.rawLink))
        guard !lines.isEmpty else { return "" }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func splitCommentsAndLinks(_ raw: String) -> ([String], [String]) {
        var comments: [String] = []
        var links: [String] = []
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") {
                comments.append(trimmed)
            } else {
                links.append(trimmed)
            }
        }
        return (comments, links)
    }

    private static func describeShareLink(_ link: String) -> (title: String, subtitle: String) {
        let scheme = link.components(separatedBy: "://").first?.lowercased() ?? "node"
        if scheme == "vmess" {
            let encoded = String(link.dropFirst("vmess://".count))
            if let padded = padBase64(encoded),
               let data = Data(base64Encoded: padded),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let ps = (obj["ps"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let host = (obj["add"] as? String) ?? "vmess"
                let port = obj["port"].map { String(describing: $0) } ?? ""
                let endpoint = port.isEmpty ? host : "\(host):\(port)"
                return (ps.isEmpty ? host : ps, "vmess · \(endpoint)")
            }
        }
        var fragmentTitle = ""
        if let hashIdx = link.lastIndex(of: "#") {
            let rawFrag = String(link[link.index(after: hashIdx)...])
            fragmentTitle = (rawFrag.removingPercentEncoding ?? rawFrag).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var endpoint = scheme
        let withoutFrag = link.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? link
        let withoutQuery = withoutFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFrag
        if let atIdx = withoutQuery.lastIndex(of: "@") {
            let hostPart = String(withoutQuery[withoutQuery.index(after: atIdx)...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !hostPart.isEmpty {
                endpoint = "\(scheme) · \(hostPart)"
            }
        } else if let components = URLComponents(string: link), let host = components.host, !host.isEmpty {
            let portSuffix = components.port.map { ":\($0)" } ?? ""
            endpoint = "\(scheme) · \(host)\(portSuffix)"
        }
        let fallbackHost = endpoint.components(separatedBy: " · ").last ?? "Unnamed node"
        return (fragmentTitle.isEmpty ? fallbackHost : fragmentTitle, endpoint)
    }

    private static func padBase64(_ raw: String) -> String? {
        let clean = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rem = clean.count % 4
        if rem == 1 { return nil }
        return rem == 0 ? clean : clean + String(repeating: "=", count: 4 - rem)
    }
}

// MARK: - 3. policy.json Structured Document & Combiner

public struct SyncPolicyDocument: Equatable, Sendable {
    public struct PolicyItem: Identifiable, Equatable, Sendable {
        public var id: String { match }
        public var match: String
        public var deviceAction: String?
        public var cloudAction: String?
        public var selectedAction: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool
    }

    public static let allowedActions = ["proxy", "direct", "reject"]
    public var items: [PolicyItem]

    public init(items: [PolicyItem] = []) {
        self.items = items
    }

    public static func parse(single content: String, origin: SyncItemOrigin = .device) throws -> SyncPolicyDocument {
        let rows = try decodeRows(content)
        var seen = Set<String>()
        var out: [PolicyItem] = []
        for row in rows {
            let m = row.match.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !m.isEmpty, seen.insert(m).inserted else { continue }
            let action = row.action.lowercased()
            out.append(PolicyItem(
                match: m,
                deviceAction: origin == .cloud ? nil : action,
                cloudAction: origin == .cloud ? action : nil,
                selectedAction: action,
                origin: origin,
                isEnabled: true
            ))
        }
        return SyncPolicyDocument(items: out)
    }

    public static func combine(device: String, cloud: String) throws -> SyncPolicyDocument {
        let dRows = try decodeRows(device)
        let cRows = try decodeRows(cloud)

        var cloudByMatch: [String: String] = [:]
        for r in cRows {
            let key = r.match.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && cloudByMatch[key] == nil {
                cloudByMatch[key] = r.action.lowercased()
            }
        }
        var consumed = Set<String>()
        var seenDevice = Set<String>()
        var items: [PolicyItem] = []

        for r in dRows {
            let key = r.match.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, seenDevice.insert(key).inserted else { continue }
            let da = r.action.lowercased()
            if let ca = cloudByMatch[key] {
                consumed.insert(key)
                items.append(PolicyItem(
                    match: key,
                    deviceAction: da,
                    cloudAction: ca,
                    selectedAction: da,
                    origin: da == ca ? .both : .conflict,
                    isEnabled: true
                ))
            } else {
                items.append(PolicyItem(
                    match: key,
                    deviceAction: da,
                    cloudAction: nil,
                    selectedAction: da,
                    origin: .device,
                    isEnabled: true
                ))
            }
        }

        var seenCloudOnly = Set<String>()
        for cr in cRows {
            let key = cr.match.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !consumed.contains(key), seenCloudOnly.insert(key).inserted else { continue }
            let ca = cr.action.lowercased()
            items.append(PolicyItem(
                match: key,
                deviceAction: nil,
                cloudAction: ca,
                selectedAction: ca,
                origin: .cloud,
                isEnabled: true
            ))
        }
        return SyncPolicyDocument(items: items)
    }

    public mutating func addRule(match: String, action: String) {
        let cleanMatch = match.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanMatch.isEmpty, !cleanAction.isEmpty else { return }
        if let idx = items.firstIndex(where: { $0.match == cleanMatch }) {
            items[idx].selectedAction = cleanAction
            items[idx].isEnabled = true
        } else {
            items.append(PolicyItem(
                match: cleanMatch,
                deviceAction: nil,
                cloudAction: nil,
                selectedAction: cleanAction,
                origin: .added,
                isEnabled: true
            ))
        }
    }

    public func render() throws -> String {
        let active = items.filter(\.isEnabled).map { SyncPolicy(match: $0.match, action: $0.selectedAction) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(active), as: UTF8.self)
    }

    private static func decodeRows(_ raw: String) throws -> [SyncPolicy] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        return try JSONDecoder().decode([SyncPolicy].self, from: Data(trimmed.utf8))
    }
}

// MARK: - 4. subscriptions.json Structured Document & Combiner

public struct SyncSubscriptionsDocument: Equatable, Sendable {
    public struct SubscriptionItem: Identifiable, Equatable, Sendable {
        public var id: String { url }
        public var name: String
        public var url: String
        public var format: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool

        public var maskedURL: String {
            SecretMasking.maskSource(url)
        }
    }

    public static let allowedFormats = ["auto", "singbox", "clash", "base64"]
    public var items: [SubscriptionItem]

    public init(items: [SubscriptionItem] = []) {
        self.items = items
    }

    public static func parse(single content: String, origin: SyncItemOrigin = .device) throws -> SyncSubscriptionsDocument {
        let rows = try decodeRows(content)
        var seen = Set<String>()
        var out: [SubscriptionItem] = []
        for row in rows {
            let cleanURL = row.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanURL.isEmpty, seen.insert(cleanURL).inserted else { continue }
            out.append(SubscriptionItem(
                name: row.name.trimmingCharacters(in: .whitespacesAndNewlines),
                url: cleanURL,
                format: row.format.isEmpty ? "auto" : row.format,
                origin: origin,
                isEnabled: true
            ))
        }
        return SyncSubscriptionsDocument(items: out)
    }

    public static func combine(device: String, cloud: String) throws -> SyncSubscriptionsDocument {
        let dRows = try decodeRows(device)
        let cRows = try decodeRows(cloud)

        var cloudByURL: [String: SyncSubscription] = [:]
        for r in cRows {
            let u = r.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty && cloudByURL[u] == nil {
                cloudByURL[u] = r
            }
        }
        var consumed = Set<String>()
        var seenDevice = Set<String>()
        var items: [SubscriptionItem] = []

        for r in dRows {
            let u = r.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !u.isEmpty, seenDevice.insert(u).inserted else { continue }
            let fmt = r.format.isEmpty ? "auto" : r.format
            if let cr = cloudByURL[u] {
                consumed.insert(u)
                let cFmt = cr.format.isEmpty ? "auto" : cr.format
                let same = r.name == cr.name && fmt == cFmt
                items.append(SubscriptionItem(
                    name: r.name,
                    url: u,
                    format: fmt,
                    origin: same ? .both : .conflict,
                    isEnabled: true
                ))
            } else {
                items.append(SubscriptionItem(
                    name: r.name,
                    url: u,
                    format: fmt,
                    origin: .device,
                    isEnabled: true
                ))
            }
        }

        var seenCloudOnly = Set<String>()
        for cr in cRows {
            let u = cr.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !u.isEmpty, !consumed.contains(u), seenCloudOnly.insert(u).inserted else { continue }
            items.append(SubscriptionItem(
                name: cr.name,
                url: u,
                format: cr.format.isEmpty ? "auto" : cr.format,
                origin: .cloud,
                isEnabled: true
            ))
        }
        return SyncSubscriptionsDocument(items: items)
    }

    public mutating func addSubscription(name: String, url: String, format: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFormat = format.isEmpty ? "auto" : format
        guard !cleanName.isEmpty, !cleanURL.isEmpty else { return }
        if let idx = items.firstIndex(where: { $0.url == cleanURL }) {
            items[idx].name = cleanName
            items[idx].format = cleanFormat
            items[idx].isEnabled = true
        } else {
            items.append(SubscriptionItem(
                name: cleanName,
                url: cleanURL,
                format: cleanFormat,
                origin: .added,
                isEnabled: true
            ))
        }
    }

    public func render() throws -> String {
        let active = items.filter(\.isEnabled).map { SyncSubscription(name: $0.name, url: $0.url, format: $0.format) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(active), as: UTF8.self)
    }

    private static func decodeRows(_ raw: String) throws -> [SyncSubscription] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        return try JSONDecoder().decode([SyncSubscription].self, from: Data(trimmed.utf8))
    }
}

// MARK: - 5. groups.json Structured Document & Combiner

public struct SyncGroupsDocument: Equatable, Sendable {
    public struct ExclusionItem: Identifiable, Equatable, Sendable {
        public var id: String { "\(group)|\(member)" }
        public var group: String
        public var member: String
        public var origin: SyncItemOrigin
        public var isEnabled: Bool
    }

    public static let orderedGroups = ["RealityAuto", "OthersAuto"]
    public var items: [ExclusionItem]

    public init(items: [ExclusionItem] = []) {
        self.items = items
    }

    public static func parse(single content: String, origin: SyncItemOrigin = .device) throws -> SyncGroupsDocument {
        let map = try decodeMap(content)
        var out: [ExclusionItem] = []
        for group in orderedGroups {
            for member in (map[group] ?? []).sorted() {
                out.append(ExclusionItem(group: group, member: member, origin: origin, isEnabled: true))
            }
        }
        return SyncGroupsDocument(items: out)
    }

    public static func combine(device: String, cloud: String) throws -> SyncGroupsDocument {
        let dMap = try decodeMap(device)
        let cMap = try decodeMap(cloud)
        var out: [ExclusionItem] = []
        for group in orderedGroups {
            let dSet = Set(dMap[group] ?? [])
            let cSet = Set(cMap[group] ?? [])
            for member in dSet.union(cSet).sorted() {
                let origin: SyncItemOrigin
                switch (dSet.contains(member), cSet.contains(member)) {
                case (true, true): origin = .both
                case (true, false): origin = .device
                default: origin = .cloud
                }
                out.append(ExclusionItem(group: group, member: member, origin: origin, isEnabled: true))
            }
        }
        return SyncGroupsDocument(items: out)
    }

    public mutating func addExclusion(group: String, member: String) {
        let cleanMember = member.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AutomaticGroupSources.tags.contains(group), !cleanMember.isEmpty else { return }
        if let idx = items.firstIndex(where: { $0.group == group && $0.member == cleanMember }) {
            items[idx].isEnabled = true
        } else {
            items.append(ExclusionItem(group: group, member: cleanMember, origin: .added, isEnabled: true))
        }
    }

    public func render() throws -> String {
        var grouped: [String: [String]] = [:]
        for item in items where item.isEnabled {
            grouped[item.group, default: []].append(item.member)
        }
        return try AutomaticGroupSources.encode(grouped)
    }

    private static func decodeMap(_ raw: String) throws -> [String: [String]] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        return try AutomaticGroupSources.decode(Data(trimmed.utf8))
    }
}

// MARK: - 6. Plan Helpers: Use Specific File from Source & Combine

public struct SyncConfCandidate: Identifiable, Equatable, Sendable {
    public var id: String { "\(source.rawValue):\(name)" }
    public var name: String
    public var source: SyncSourceSide
    public var content: String
    public var ruleCount: Int
}

public extension SyncConflictSnapshot {
    var confFiles: [SyncConflictFile] {
        files.filter { SyncSourceKind.classify($0.name) == .conf }
    }

    var nonConfFiles: [SyncConflictFile] {
        files.filter { SyncSourceKind.classify($0.name) != .conf }
    }

    /// All selectable .conf candidates across device and cloud, tagged with their source.
    var confCandidates: [SyncConfCandidate] {
        var out: [SyncConfCandidate] = []
        for file in confFiles {
            if let local = file.localContent {
                out.append(SyncConfCandidate(
                    name: file.name,
                    source: .device,
                    content: local,
                    ruleCount: SyncSourceCombiner.fastCountConfRules(local)
                ))
            }
            if let remote = file.remoteContent {
                out.append(SyncConfCandidate(
                    name: file.name,
                    source: .cloud,
                    content: remote,
                    ruleCount: SyncSourceCombiner.fastCountConfRules(remote)
                ))
            }
        }
        return out
    }

    /// Primary device vs cloud .conf pair suitable for semantic Combine (works for
    /// both identical filenames and differently-named main_conf conflicts).
    var primaryCombinableConfPair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String)? {
        if let main = mainConfConflict,
           let dFile = confFiles.first(where: { $0.name == main.localMainConf }),
           let dText = dFile.localContent,
           let cFile = confFiles.first(where: { $0.name == main.remoteMainConf }),
           let cText = cFile.remoteContent {
            return (dFile.name, dText, cFile.name, cText)
        }
        if confFiles.count == 1,
           let file = confFiles.first,
           let dText = file.localContent,
           let cText = file.remoteContent {
            return (file.name, dText, file.name, cText)
        }
        if let dCand = confCandidates.first(where: { $0.source == .device }),
           let cCand = confCandidates.first(where: { $0.source == .cloud }) {
            return (dCand.name, dCand.content, cCand.name, cCand.content)
        }
        return nil
    }
}

public extension SyncConflictResolutionPlan {
    /// Use a specific .conf file from a specific source (e.g. `conf/macOS.conf` from `S3`
    /// or `conf/imported.conf` from `iPhone`), automatically resolving sibling .conf rows
    /// and `mainConfConflict` in one action.
    mutating func useSpecificConf(
        name: String,
        source: SyncSourceSide,
        in snapshot: SyncConflictSnapshot,
        allowDeletion: Bool
    ) {
        for confFile in snapshot.confFiles {
            if confFile.name == name {
                files[confFile.name] = (source == .device) ? .useDevice : .useCloud
            } else {
                switch source {
                case .device:
                    if confFile.localContent != nil {
                        files[confFile.name] = .useDevice
                    } else {
                        files[confFile.name] = allowDeletion ? .delete : .useCloud
                    }
                case .cloud:
                    if confFile.remoteContent != nil {
                        files[confFile.name] = .useCloud
                    } else {
                        files[confFile.name] = allowDeletion ? .delete : .useDevice
                    }
                }
            }
        }
        if snapshot.mainConfConflict != nil {
            selectedMainConf = name
        }
    }

    /// Semantically combine the device and cloud primary .conf files into `targetName`.
    mutating func combinePrimaryConf(
        targetName: String? = nil,
        customCombinedText: String? = nil,
        in snapshot: SyncConflictSnapshot,
        allowDeletion: Bool
    ) {
        guard let pair = snapshot.primaryCombinableConfPair else { return }
        let chosenTarget = targetName ?? pair.cloudName
        let mergedText = customCombinedText ?? SyncConfDocument.combine(device: pair.deviceContent, cloud: pair.cloudContent).render()

        for confFile in snapshot.confFiles {
            if confFile.name == chosenTarget {
                files[confFile.name] = .custom(mergedText)
            } else if confFile.name == pair.deviceName || confFile.name == pair.cloudName {
                // Drop the unselected root .conf when merging two differently-named roots on S3.
                if allowDeletion {
                    files[confFile.name] = .delete
                } else {
                    files[confFile.name] = confFile.localContent != nil ? .useDevice : .useCloud
                }
            } else if let dText = confFile.localContent, let cText = confFile.remoteContent {
                files[confFile.name] = .custom(SyncConfDocument.combine(device: dText, cloud: cText).render())
            } else {
                files[confFile.name] = confFile.localContent != nil ? .useDevice : .useCloud
            }
        }
        if snapshot.mainConfConflict != nil {
            selectedMainConf = chosenTarget
        }
    }

    /// Semantically combine one non-conf (or same-named conf) file.
    mutating func combineSingleFile(_ file: SyncConflictFile, allowDeletion: Bool = true) throws {
        switch (file.localContent, file.remoteContent) {
        case (let local?, let remote?):
            let combined = try SyncSourceCombiner.combineText(fileName: file.name, device: local, cloud: remote)
            files[file.name] = .custom(combined)
        case (.some, nil):
            files[file.name] = .useDevice
        case (nil, .some):
            files[file.name] = .useCloud
        case (nil, nil):
            files[file.name] = allowDeletion ? .delete : .useDevice
        }
    }

    /// Semantically combine every conflicting item in the snapshot in one action.
    mutating func combineAll(in snapshot: SyncConflictSnapshot, allowDeletion: Bool) throws {
        if snapshot.primaryCombinableConfPair != nil {
            combinePrimaryConf(in: snapshot, allowDeletion: allowDeletion)
        } else {
            for confFile in snapshot.confFiles {
                try combineSingleFile(confFile, allowDeletion: allowDeletion)
            }
            if let main = snapshot.mainConfConflict {
                selectedMainConf = !main.remoteMainConf.isEmpty ? main.remoteMainConf : main.localMainConf
            }
        }
        for file in snapshot.nonConfFiles {
            try combineSingleFile(file, allowDeletion: allowDeletion)
        }
    }
}

// MARK: - 7. Unified 1:1 Conflict Units (Fast Overview + Deterministic Selection)

public enum SyncUnitChoice: String, Hashable, Sendable {
    case device
    case cloud
    case combine
    case delete
}

public struct SyncConflictUnit: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case singleFile(SyncConflictFile)
        case confPair(deviceFile: SyncConflictFile, cloudFile: SyncConflictFile)
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let categoryLabel: String
    public let countsSubtitle: String
    public let availableChoices: [SyncUnitChoice]
    public let canEditItems: Bool
}

public extension SyncConflictSnapshot {
    /// Partition the snapshot into 1:1 visible rows so every visible row corresponds
    /// deterministically to plan completion, with lightweight O(N) byte-scanned counts.
    func conflictUnits(allowDeletion: Bool) -> [SyncConflictUnit] {
        var units: [SyncConflictUnit] = []
        var pairedNames = Set<String>()

        if let main = mainConfConflict,
           !main.localMainConf.isEmpty,
           !main.remoteMainConf.isEmpty,
           main.localMainConf != main.remoteMainConf,
           let dFile = files.first(where: { $0.name == main.localMainConf && $0.localContent != nil && $0.remoteContent == nil }),
           let cFile = files.first(where: { $0.name == main.remoteMainConf && $0.localContent == nil && $0.remoteContent != nil }) {
            pairedNames.insert(dFile.name)
            pairedNames.insert(cFile.name)
            let dBase = URL(fileURLWithPath: dFile.name).lastPathComponent
            let cBase = URL(fileURLWithPath: cFile.name).lastPathComponent
            let dSummary = SyncSourceCombiner.itemSummary(fileName: dFile.name, content: dFile.localContent ?? "")
            let cSummary = SyncSourceCombiner.itemSummary(fileName: cFile.name, content: cFile.remoteContent ?? "")
            units.append(SyncConflictUnit(
                id: "pair:\(dFile.name)|\(cFile.name)",
                kind: .confPair(deviceFile: dFile, cloudFile: cFile),
                title: "\(dBase) ↔ \(cBase)",
                categoryLabel: "Rules",
                countsSubtitle: "iPhone: \(dSummary) · \(remoteLabel): \(cSummary)",
                availableChoices: [.device, .cloud, .combine],
                canEditItems: true
            ))
        }

        for file in files where !pairedNames.contains(file.name) {
            let sourceKind = SyncSourceKind.classify(file.name)
            let title: String
            let category: String
            switch sourceKind {
            case .conf:
                title = URL(fileURLWithPath: file.name).lastPathComponent
                category = "Rules"
            case .nodes:
                title = "Manual nodes"
                category = "nodes.txt"
            case .policy:
                title = "Custom overrides"
                category = "policy.json"
            case .subscriptions:
                title = "Subscriptions"
                category = "subscriptions.json"
            case .groups:
                title = "Group exclusions"
                category = "groups.json"
            case .other:
                title = file.name
                category = "File"
            }

            let subtitle: String
            let choices: [SyncUnitChoice]
            switch (file.localContent, file.remoteContent) {
            case (let l?, let r?):
                let lSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: l)
                let rSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: r)
                subtitle = "iPhone: \(lSum) · \(remoteLabel): \(rSum)"
                choices = [.device, .cloud, .combine]
            case (let l?, nil):
                let lSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: l)
                subtitle = "iPhone: \(lSum) · Removed in \(remoteLabel)"
                choices = allowDeletion ? [.device, .delete] : [.device]
            case (nil, let r?):
                let rSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: r)
                subtitle = "Removed on iPhone · \(remoteLabel): \(rSum)"
                choices = allowDeletion ? [.cloud, .delete] : [.cloud]
            case (nil, nil):
                subtitle = "Removed on both sides"
                choices = allowDeletion ? [.delete] : [.device]
            }

            let hasAnyContent = (file.localContent != nil || file.remoteContent != nil)
            units.append(SyncConflictUnit(
                id: "file:\(file.name)",
                kind: .singleFile(file),
                title: title,
                categoryLabel: category,
                countsSubtitle: subtitle,
                availableChoices: choices,
                canEditItems: hasAnyContent
            ))
        }

        // Put rule configurations first, followed by other files in stable order.
        let confUnits = units.filter {
            switch $0.kind {
            case .confPair: return true
            case .singleFile(let f): return SyncSourceKind.classify(f.name) == .conf
            }
        }
        let otherUnits = units.filter {
            switch $0.kind {
            case .confPair: return false
            case .singleFile(let f): return SyncSourceKind.classify(f.name) != .conf
            }
        }
        return confUnits + otherUnits
    }
}

public extension SyncConflictResolutionPlan {
    func currentUnitChoice(for unit: SyncConflictUnit) -> SyncUnitChoice? {
        switch unit.kind {
        case .confPair(let dFile, let cFile):
            if case .custom = files[cFile.name] { return .combine }
            if case .custom = files[dFile.name] { return .combine }
            if files[dFile.name] == .useDevice && (files[cFile.name] == .delete || files[cFile.name] == .useDevice || files[cFile.name] == .useCloud) {
                if selectedMainConf == nil || selectedMainConf == dFile.name { return .device }
            }
            if files[cFile.name] == .useCloud && (files[dFile.name] == .delete || files[dFile.name] == .useCloud || files[dFile.name] == .useDevice) {
                if selectedMainConf == nil || selectedMainConf == cFile.name { return .cloud }
            }
            return nil

        case .singleFile(let file):
            switch files[file.name] {
            case nil: return nil
            case .useDevice: return .device
            case .useCloud: return .cloud
            case .custom: return .combine
            case .delete: return .delete
            }
        }
    }

    func resolvedUnitCount(for units: [SyncConflictUnit]) -> Int {
        units.filter { currentUnitChoice(for: $0) != nil }.count
    }

    mutating func applyUnitChoice(
        _ choice: SyncUnitChoice,
        for unit: SyncConflictUnit,
        in snapshot: SyncConflictSnapshot,
        allowDeletion: Bool
    ) {
        switch unit.kind {
        case .confPair(let dFile, let cFile):
            switch choice {
            case .device:
                files[dFile.name] = .useDevice
                files[cFile.name] = allowDeletion ? .delete : .useCloud
                if snapshot.mainConfConflict != nil {
                    selectedMainConf = dFile.name
                }
            case .cloud:
                files[cFile.name] = .useCloud
                files[dFile.name] = allowDeletion ? .delete : .useDevice
                if snapshot.mainConfConflict != nil {
                    selectedMainConf = cFile.name
                }
            case .combine:
                let merged = SyncConfDocument.combine(
                    device: dFile.localContent ?? "",
                    cloud: cFile.remoteContent ?? ""
                ).render()
                files[cFile.name] = .custom(merged)
                files[dFile.name] = allowDeletion ? .delete : .useDevice
                if snapshot.mainConfConflict != nil {
                    selectedMainConf = cFile.name
                }
            case .delete:
                if allowDeletion {
                    files[dFile.name] = .delete
                    files[cFile.name] = .delete
                    if snapshot.mainConfConflict != nil {
                        selectedMainConf = ""
                    }
                }
            }

        case .singleFile(let file):
            switch choice {
            case .device:
                files[file.name] = file.localContent != nil ? .useDevice : (allowDeletion ? .delete : .useCloud)
            case .cloud:
                files[file.name] = file.remoteContent != nil ? .useCloud : (allowDeletion ? .delete : .useDevice)
            case .combine:
                if let l = file.localContent, let r = file.remoteContent {
                    if let combined = try? SyncSourceCombiner.combineText(fileName: file.name, device: l, cloud: r) {
                        files[file.name] = .custom(combined)
                    } else {
                        let fallback = SyncConflictDiff.analyze(device: l, cloud: r).assemble(choices: [:], defaultChoice: .bothDeviceFirst)
                        files[file.name] = .custom(fallback)
                    }
                } else {
                    files[file.name] = file.localContent != nil ? .useDevice : .useCloud
                }
            case .delete:
                files[file.name] = allowDeletion ? .delete : (file.localContent != nil ? .useDevice : .useCloud)
            }

            if SyncSourceKind.classify(file.name) == .conf, snapshot.mainConfConflict != nil {
                reconcileSelectedMainConf(in: snapshot, preferredEditedConf: file.name, preferredSide: choice)
            }
        }
    }

    mutating func reconcileSelectedMainConf(
        in snapshot: SyncConflictSnapshot,
        preferredEditedConf: String? = nil,
        preferredSide: SyncUnitChoice? = nil
    ) {
        guard let main = snapshot.mainConfConflict else { return }

        func survives(_ name: String) -> Bool {
            guard !name.isEmpty else { return false }
            guard let entry = snapshot.files.first(where: { $0.name == name }) else {
                return true
            }
            switch files[name] {
            case .useDevice: return entry.localContent != nil
            case .useCloud: return entry.remoteContent != nil
            case .custom: return true
            case .delete: return false
            case nil: return true
            }
        }

        if let preferredEditedConf,
           (preferredEditedConf == main.localMainConf || preferredEditedConf == main.remoteMainConf),
           survives(preferredEditedConf),
           preferredSide != .delete {
            selectedMainConf = preferredEditedConf
            return
        }
        if let current = selectedMainConf, !current.isEmpty, survives(current) {
            return
        }
        if !main.remoteMainConf.isEmpty && survives(main.remoteMainConf) {
            selectedMainConf = main.remoteMainConf
        } else if !main.localMainConf.isEmpty && survives(main.localMainConf) {
            selectedMainConf = main.localMainConf
        } else {
            selectedMainConf = ""
        }
    }
}
