import SwiftUI
import SakamotoKit

struct ConfStructuredEditorView: View {
    enum RuleFilter: String, CaseIterable {
        case all = "All"
        case diffs = "Diffs"
        case device = "iPhone"
        case cloud = "Cloud"
        case proxy = "PROXY"
        case direct = "DIRECT"
        case reject = "REJECT"
    }

    let fileName: String
    let remoteLabel: String?
    let deviceSource: String?
    let cloudSource: String?
    let validateContent: (String) -> String?
    let onSave: (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var doc: SyncConfDocument
    @State private var query = ""
    @State private var filter: RuleFilter
    @State private var visibleLimit = 120
    @State private var errorMessage: String?
    @State private var showAddRule = false
    @State private var showAddSetting = false
    @State private var showRawEditor = false

    private var isConflictMode: Bool { remoteLabel != nil && (deviceSource != nil && cloudSource != nil) }

    init(
        fileName: String,
        initialDocument: SyncConfDocument,
        remoteLabel: String? = nil,
        deviceSource: String? = nil,
        cloudSource: String? = nil,
        validateContent: @escaping (String) -> String?,
        onSave: @escaping (String) throws -> Void
    ) {
        self.fileName = fileName
        self.remoteLabel = remoteLabel
        self.deviceSource = deviceSource
        self.cloudSource = cloudSource
        self.validateContent = validateContent
        self.onSave = onSave
        _doc = State(initialValue: initialDocument)
        let hasDiffs = remoteLabel != nil && deviceSource != nil && cloudSource != nil && initialDocument.differenceCount > 0
        _filter = State(initialValue: hasDiffs ? .diffs : .all)
    }

    private var filterOptions: [RuleFilter] {
        if isConflictMode {
            return [.all, .diffs, .device, .cloud]
        }
        return [.all, .proxy, .direct, .reject]
    }

    private func filterTitle(_ option: RuleFilter) -> String {
        switch option {
        case .all:
            return "All"
        case .diffs:
            return "Diffs (\(doc.differenceCount))"
        case .device:
            return "iPhone"
        case .cloud:
            return remoteLabel ?? "Cloud"
        case .proxy, .direct, .reject:
            return option.rawValue
        }
    }

    private var filteredSettings: [SyncConfDocument.SettingItem] {
        doc.generalSettings.filter { item in
            if isConflictMode {
                switch filter {
                case .diffs where item.origin == .both: return false
                case .device where item.origin != .device && item.origin != .conflict: return false
                case .cloud where item.origin != .cloud && item.origin != .conflict: return false
                default: break
                }
            }
            guard !query.isEmpty else { return true }
            return item.key.localizedCaseInsensitiveContains(query) || item.selectedValue.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredRules: [SyncConfDocument.RuleItem] {
        doc.rules.filter { item in
            switch filter {
            case .all:
                break
            case .diffs:
                if item.origin == .both { return false }
            case .device:
                if item.origin != .device && item.origin != .conflict { return false }
            case .cloud:
                if item.origin != .cloud && item.origin != .conflict { return false }
            case .proxy, .direct, .reject:
                if item.selectedTarget.uppercased() != filter.rawValue { return false }
            }
            guard !query.isEmpty else { return true }
            return item.matchValue.localizedCaseInsensitiveContains(query) ||
                item.ruleType.localizedCaseInsensitiveContains(query) ||
                item.selectedTarget.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Label {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }

            Section {
                Picker("Filter", selection: $filter) {
                    ForEach(filterOptions, id: \.self) { option in
                        Text(filterTitle(option)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                HStack {
                    Text("Unmatched (FINAL)")
                        .font(.subheadline)
                    Spacer()
                    if doc.finalRule.isPresent {
                        Menu {
                            ForEach(finalTargets, id: \.self) { target in
                                Button {
                                    doc.finalRule.selectedTarget = target
                                } label: {
                                    HStack {
                                        Text(target)
                                        if doc.finalRule.selectedTarget.caseInsensitiveCompare(target) == .orderedSame {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button("Remove FINAL rule", role: .destructive) {
                                doc.finalRule.isPresent = false
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if doc.finalRule.hasValueConflict {
                                    originCapsule("Conflict", origin: .conflict)
                                }
                                Text(doc.finalRule.selectedTarget)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(targetColor(doc.finalRule.selectedTarget).opacity(0.15), in: Capsule())
                                    .foregroundStyle(targetColor(doc.finalRule.selectedTarget))
                            }
                        }
                    } else {
                        Button("Add FINAL") {
                            doc.finalRule.isPresent = true
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }

            if !filteredSettings.isEmpty || !doc.includes.isEmpty {
                Section {
                    ForEach(filteredSettings) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.key)
                                    .font(.subheadline.monospaced().weight(.medium))
                                if let badge = originBadge(for: item.origin) {
                                    originCapsule(badge, origin: item.origin)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { item.isEnabled },
                                    set: { newVal in updateSetting(id: item.id) { $0.isEnabled = newVal } }
                                ))
                                .labelsHidden()
                            }
                            if item.hasValueConflict,
                               let dv = item.deviceValue,
                               let cv = item.cloudValue {
                                Picker("Source value", selection: Binding(
                                    get: { item.selectedValue == cv ? SyncSourceSide.cloud : SyncSourceSide.device },
                                    set: { side in
                                        updateSetting(id: item.id) {
                                            if side == .cloud { $0.selectCloud() }
                                            else { $0.selectDevice() }
                                        }
                                    }
                                )) {
                                    Text("iPhone (\(dv))").tag(SyncSourceSide.device)
                                    Text("\(remoteLabel ?? "Cloud") (\(cv))").tag(SyncSourceSide.cloud)
                                }
                                .pickerStyle(.segmented)
                            }
                            TextField("Value", text: Binding(
                                get: { item.selectedValue },
                                set: { newVal in updateSetting(id: item.id) { $0.selectedValue = newVal } }
                            ))
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                        }
                        .padding(.vertical, 2)
                    }

                    ForEach($doc.includes) { $inc in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("include")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(ConfRulePresentation.displayLine(inc.value))
                                    .font(.caption.monospaced())
                            }
                            if let badge = originBadge(for: inc.origin) {
                                originCapsule(badge, origin: inc.origin)
                            }
                            Spacer()
                            Toggle("", isOn: $inc.isEnabled)
                                .labelsHidden()
                        }
                    }
                } header: {
                    Text("General settings")
                }
            }

            Section {
                let matchingRules = filteredRules
                let slice = Array(matchingRules.prefix(visibleLimit))
                if slice.isEmpty {
                    Text(filter == .diffs ? "No differing rules between copies." : "No matching rules.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(slice) { item in
                    confRuleRow(item: item)
                }
                if matchingRules.count > visibleLimit {
                    Button {
                        visibleLimit += 120
                    } label: {
                        Text("Show more (\(matchingRules.count - visibleLimit) remaining)")
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                    }
                }
            } header: {
                let activeCount = doc.rules.filter(\.isEnabled).count
                Text("Rules (\(activeCount) enabled · \(filteredRules.count) shown)")
                    .monospacedDigit()
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "Domain, IP or rule")
        .navigationTitle(URL(fileURLWithPath: fileName).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showAddRule = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add routing rule")
                .accessibilityIdentifier("ConfAddRuleButton")

                Menu {
                    Button {
                        showAddSetting = true
                    } label: {
                        Label("Add [General] setting…", systemImage: "slider.horizontal.3")
                    }
                    if let d = deviceSource, let c = cloudSource {
                        Divider()
                        Button("Reset to Combined") {
                            doc = SyncConfDocument.combine(device: d, cloud: c)
                            errorMessage = nil
                        }
                        Button("Load iPhone copy") {
                            doc = SyncConfDocument.parse(single: d, origin: .device)
                            errorMessage = nil
                        }
                        Button("Load \(remoteLabel ?? "Cloud") copy") {
                            doc = SyncConfDocument.parse(single: c, origin: .cloud)
                            errorMessage = nil
                        }
                    }
                    Divider()
                    Button {
                        showRawEditor = true
                    } label: {
                        Label("Raw Text…", systemImage: "doc.plaintext")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More editor options")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    commitSave()
                }
                .fontWeight(.semibold)
                .accessibilityIdentifier("ConfStructuredSave")
            }
        }
        .sheet(isPresented: $showAddRule) {
            AddConfRuleSheet { ruleType, matchVal, target, noResolve in
                doc.addRule(type: ruleType, matchValue: matchVal, target: target, noResolve: noResolve)
                if filter == .diffs && !isConflictMode { filter = .all }
            }
        }
        .sheet(isPresented: $showAddSetting) {
            AddConfSettingSheet { key, value in
                doc.addGeneralSetting(key: key, value: value)
            }
        }
        .sheet(isPresented: $showRawEditor) {
            RawSourceTextEditorSheet(
                title: URL(fileURLWithPath: fileName).lastPathComponent,
                initialText: doc.render(),
                validate: validateContent
            ) { validatedRaw in
                doc = SyncConfDocument.parse(single: validatedRaw, origin: .added)
                errorMessage = nil
            }
        }
    }

    private var finalTargets: [String] {
        var base = SyncConfDocument.commonTargets
        for candidate in [doc.finalRule.selectedTarget, doc.finalRule.deviceTarget, doc.finalRule.cloudTarget].compactMap({ $0 }) {
            if !candidate.isEmpty && !base.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                base.append(candidate)
            }
        }
        return base
    }

    private func ruleTargets(for item: SyncConfDocument.RuleItem) -> [String] {
        var base = SyncConfDocument.commonTargets
        for candidate in [item.selectedTarget, item.deviceTarget, item.cloudTarget].compactMap({ $0 }) {
            if !candidate.isEmpty && !base.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                base.append(candidate)
            }
        }
        return base
    }

    private func updateSetting(id: String, mutate: (inout SyncConfDocument.SettingItem) -> Void) {
        if let idx = doc.generalSettings.firstIndex(where: { $0.id == id }) {
            mutate(&doc.generalSettings[idx])
        }
    }

    private func updateRule(id: String, mutate: (inout SyncConfDocument.RuleItem) -> Void) {
        if let idx = doc.rules.firstIndex(where: { $0.id == id }) {
            mutate(&doc.rules[idx])
        }
    }

    @ViewBuilder
    private func confRuleRow(item: SyncConfDocument.RuleItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.ruleType)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let badge = originBadge(for: item.origin) {
                            originCapsule(badge, origin: item.origin)
                        }
                    }
                    Text(ConfRulePresentation.displayLine(item.matchValue))
                        .font(.footnote.monospaced())
                        .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Menu {
                    ForEach(ruleTargets(for: item), id: \.self) { target in
                        Button {
                            updateRule(id: item.id) { $0.selectedTarget = target }
                        } label: {
                            HStack {
                                Text(target)
                                if item.selectedTarget.caseInsensitiveCompare(target) == .orderedSame {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(item.selectedTarget)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(targetColor(item.selectedTarget).opacity(0.15), in: Capsule())
                        .foregroundStyle(targetColor(item.selectedTarget))
                }
                Toggle("", isOn: Binding(
                    get: { item.isEnabled },
                    set: { newVal in updateRule(id: item.id) { $0.isEnabled = newVal } }
                ))
                .labelsHidden()
            }
            if item.origin == .conflict,
               let dt = item.deviceTarget,
               let ct = item.cloudTarget {
                Text("iPhone: \(dt) · \(remoteLabel ?? "Cloud"): \(ct) — tap the target badge to switch.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                doc.rules.removeAll { $0.id == item.id }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func originBadge(for origin: SyncItemOrigin) -> String? {
        switch origin {
        case .both: return nil
        case .device: return isConflictMode ? "iPhone" : nil
        case .cloud: return remoteLabel ?? "Cloud"
        case .conflict: return "Conflict"
        case .added: return "Added"
        }
    }

    @ViewBuilder
    private func originCapsule(_ text: String, origin: SyncItemOrigin) -> some View {
        let fg: Color = (origin == .conflict)
            ? (colorScheme == .dark ? Color(red: 1.0, green: 0.73, blue: 0.32) : Color(red: 0.70, green: 0.35, blue: 0.0))
            : (colorScheme == .dark ? Color(red: 0.62, green: 0.76, blue: 1.0) : Color(red: 0.20, green: 0.35, blue: 0.72))
        let bgOpacity: Double = colorScheme == .dark ? 0.20 : 0.13
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(fg.opacity(bgOpacity), in: Capsule())
            .foregroundStyle(fg)
    }

    private func targetColor(_ target: String) -> Color {
        switch target.uppercased() {
        case "DIRECT":
            return colorScheme == .dark
                ? Color(red: 0.35, green: 0.86, blue: 0.58)
                : Color(red: 0.10, green: 0.48, blue: 0.28)
        case "REJECT", "REJECT-DROP":
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.56, blue: 0.55)
                : Color(red: 0.75, green: 0.16, blue: 0.18)
        default:
            return colorScheme == .dark
                ? Color(red: 0.62, green: 0.76, blue: 1.0)
                : Color(red: 0.20, green: 0.35, blue: 0.72)
        }
    }

    private func commitSave() {
        let rendered = doc.render()
        if let validationFailure = validateContent(rendered) {
            errorMessage = validationFailure
            return
        }
        do {
            try onSave(rendered)
            errorMessage = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct AddConfRuleSheet: View {
    let onAdd: (String, String, String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var ruleType = "DOMAIN-SUFFIX"
    @State private var matchValue = ""
    @State private var target = "PROXY"
    @State private var noResolve = true

    var body: some View {
        NavigationStack {
            Form {
                Picker("Rule type", selection: $ruleType) {
                    ForEach(SyncConfDocument.supportedRuleTypes, id: \.self) { kind in
                        Text(kind).tag(kind)
                    }
                }
                TextField(placeholder, text: $matchValue)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                Picker("Action", selection: $target) {
                    ForEach(SyncConfDocument.commonTargets, id: \.self) { action in
                        Text(action).tag(action)
                    }
                }
                .pickerStyle(.segmented)
                if ruleType == "IP-CIDR" || ruleType == "IP-CIDR6" || ruleType == "GEOIP" {
                    Toggle("Skip DNS resolution (no-resolve)", isOn: $noResolve)
                }
            }
            .navigationTitle("Add Rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(ruleType, matchValue, target, noResolve)
                        dismiss()
                    }
                    .disabled(matchValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var placeholder: String {
        switch ruleType {
        case "DOMAIN", "DOMAIN-SUFFIX": return "example.com"
        case "DOMAIN-KEYWORD": return "keyword"
        case "IP-CIDR": return "198.51.100.0/24"
        case "IP-CIDR6": return "2001:db8::/32"
        case "GEOIP": return "CN"
        case "RULE-SET": return "https://example.com/rules.list"
        default: return "Match value"
        }
    }
}

private struct AddConfSettingSheet: View {
    let onAdd: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var key = ""
    @State private var value = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Key (e.g. dns-server)", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("Value (e.g. 1.1.1.1)", text: $value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            }
            .navigationTitle("Add General Setting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(key, value)
                        dismiss()
                    }
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || value.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct RawSourceTextEditorSheet: View {
    let title: String
    let validate: (String) -> String?
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool
    @State private var draftText: String
    @State private var errorMessage: String?

    init(
        title: String,
        initialText: String,
        validate: @escaping (String) -> String?,
        onSave: @escaping (String) -> Void
    ) {
        self.title = title
        self.validate = validate
        self.onSave = onSave
        _draftText = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                }
                TextEditor(text: $draftText)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .onChange(of: draftText) { _ in
                        if errorMessage != nil { errorMessage = nil }
                    }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let err = validate(draftText) {
                            errorMessage = err
                            return
                        }
                        onSave(draftText)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Hide") { isFocused = false }
                }
            }
        }
    }
}
