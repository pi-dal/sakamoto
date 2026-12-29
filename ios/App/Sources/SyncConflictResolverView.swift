import SwiftUI
import SakamotoKit

struct SyncConflictResolverView: View {
    let snapshot: SyncConflictSnapshot
    let allowDeletion: Bool
    let isSyncing: Bool
    let hasActiveConflict: Bool
    let statusMessage: String?
    let validateFile: (String, String) -> String?
    let validatePlan: (SyncConflictResolutionPlan) -> String?
    let onApply: (SyncConflictResolutionPlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var plan = SyncConflictResolutionPlan()
    @State private var combinedConfTargetName: String = ""
    @State private var validationError: String?
    @State private var didSubmit = false

    init(
        snapshot: SyncConflictSnapshot,
        allowDeletion: Bool,
        isSyncing: Bool,
        hasActiveConflict: Bool,
        statusMessage: String?,
        validateFile: @escaping (String, String) -> String?,
        validatePlan: @escaping (SyncConflictResolutionPlan) -> String?,
        onApply: @escaping (SyncConflictResolutionPlan) -> Void
    ) {
        self.snapshot = snapshot
        self.allowDeletion = allowDeletion
        self.isSyncing = isSyncing
        self.hasActiveConflict = hasActiveConflict
        self.statusMessage = statusMessage
        self.validateFile = validateFile
        self.validatePlan = validatePlan
        self.onApply = onApply
        let defaultTarget = snapshot.primaryCombinableConfPair?.cloudName ?? snapshot.confFiles.first?.name ?? ""
        _combinedConfTargetName = State(initialValue: defaultTarget)
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorText = validationError ?? (didSubmit ? statusMessage : nil), !errorText.isEmpty {
                    Section {
                        Label {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }

                quickActionsSection

                if !snapshot.confFiles.isEmpty {
                    confResolutionSection
                }

                ForEach(snapshot.nonConfFiles) { file in
                    nonConfFileSection(file)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Conflicts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSyncing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSyncing {
                        ProgressView()
                    } else {
                        Button("Apply") {
                            submitResolution()
                        }
                        .fontWeight(.semibold)
                        .disabled(!plan.isComplete(for: snapshot))
                        .accessibilityIdentifier("ConflictApplyAndSync")
                    }
                }
            }
            .onChange(of: snapshot) { updated in
                let validNames = Set(updated.files.map(\.name))
                plan.files = plan.files.filter { validNames.contains($0.key) }
                if updated.mainConfConflict == nil {
                    plan.selectedMainConf = nil
                }
                if let pair = updated.primaryCombinableConfPair,
                   combinedConfTargetName != pair.deviceName && combinedConfTargetName != pair.cloudName {
                    combinedConfTargetName = pair.cloudName
                }
                if didSubmit {
                    validationError = "The files changed since your last review. Review the updated copies before syncing."
                    didSubmit = false
                }
            }
            .onChange(of: isSyncing) { syncingNow in
                guard !syncingNow, didSubmit else { return }
                if !hasActiveConflict {
                    dismiss()
                } else {
                    didSubmit = false
                    if let statusMessage, !statusMessage.isEmpty {
                        validationError = statusMessage
                    }
                }
            }
        }
    }

    // MARK: - Quick Actions

    private var quickActionsSection: some View {
        Section {
            Button {
                do {
                    validationError = nil
                    try plan.combineAll(in: snapshot, allowDeletion: allowDeletion)
                    if let pair = snapshot.primaryCombinableConfPair {
                        combinedConfTargetName = pair.cloudName
                    }
                } catch {
                    validationError = error.localizedDescription
                }
            } label: {
                HStack {
                    Label("Combine all conflicting files", systemImage: "arrow.triangle.merge")
                    Spacer()
                    if isAllCombined {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(SakamotoPalette.controlAccent)
                    }
                }
            }
            .disabled(isSyncing)
            .accessibilityIdentifier("ConflictCombineAll")

            Button {
                validationError = nil
                plan.useAllDevice(for: snapshot)
                if !allowDeletion {
                    for file in snapshot.files where file.localContent == nil && file.remoteContent != nil {
                        plan.files[file.name] = .useCloud
                    }
                }
            } label: {
                HStack {
                    Label("Use all iPhone copies", systemImage: "iphone")
                    Spacer()
                    if allDecisionsMatch(.useDevice) {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(SakamotoPalette.controlAccent)
                    }
                }
            }
            .disabled(isSyncing)
            .accessibilityIdentifier("ConflictUseAllDevice")

            Button {
                validationError = nil
                plan.useAllCloud(for: snapshot)
                if !allowDeletion {
                    for file in snapshot.files where file.remoteContent == nil && file.localContent != nil {
                        plan.files[file.name] = .useDevice
                    }
                }
            } label: {
                HStack {
                    Label("Use all \(snapshot.remoteLabel) copies", systemImage: "icloud")
                    Spacer()
                    if allDecisionsMatch(.useCloud) {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(SakamotoPalette.controlAccent)
                    }
                }
            }
            .disabled(isSyncing)
            .accessibilityIdentifier("ConflictUseAllCloud")
        } header: {
            Text("Quick actions (\(resolvedCount)/\(snapshot.files.count))")
                .monospacedDigit()
        } footer: {
            Text("Pick Combine or a specific source file below, then tap Edit items to toggle or fine-tune individual entries before syncing.")
        }
    }

    // MARK: - Rule Configuration (.conf) Section

    @ViewBuilder
    private var confResolutionSection: some View {
        let candidates = snapshot.confCandidates
        let pair = snapshot.primaryCombinableConfPair

        Section {
            ForEach(candidates) { candidate in
                let sourceTitle = candidate.source == .device ? "This iPhone" : snapshot.remoteLabel
                let isSelected = isConfCandidateSelected(candidate)
                Button {
                    validationError = nil
                    plan.useSpecificConf(
                        name: candidate.name,
                        source: candidate.source,
                        in: snapshot,
                        allowDeletion: allowDeletion
                    )
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: candidate.source == .device ? "iphone" : "icloud")
                            .foregroundStyle(isSelected ? SakamotoPalette.controlAccent : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Use \(URL(fileURLWithPath: candidate.name).lastPathComponent)")
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text("From \(sourceTitle) · \(candidate.ruleCount) rules")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(SakamotoPalette.controlAccent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSyncing)
                .accessibilityIdentifier("ConflictUseConf_\(candidate.source.rawValue)_\(candidate.name)")
            }

            if let pair {
                let combinedDoc = SyncConfDocument.combine(device: pair.deviceContent, cloud: pair.cloudContent)
                let isCombined = isPrimaryConfCombined(pair: pair)
                Button {
                    validationError = nil
                    let target = effectiveConfTarget(for: pair)
                    combinedConfTargetName = target
                    plan.combinePrimaryConf(targetName: target, in: snapshot, allowDeletion: allowDeletion)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.merge")
                            .foregroundStyle(isCombined ? SakamotoPalette.controlAccent : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Combine rules (iPhone + \(snapshot.remoteLabel))")
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text("\(combinedDoc.rules.count) merged rules · \(combinedDoc.differenceCount) differences")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isCombined {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(SakamotoPalette.controlAccent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSyncing)
                .accessibilityIdentifier("ConflictCombineConf")

                if isCombined && pair.deviceName != pair.cloudName {
                    Picker("Save combined file as", selection: Binding(
                        get: { effectiveConfTarget(for: pair) },
                        set: { newTarget in
                            let existingCustom = currentConfEditedText(for: pair)
                            combinedConfTargetName = newTarget
                            plan.combinePrimaryConf(
                                targetName: newTarget,
                                customCombinedText: existingCustom,
                                in: snapshot,
                                allowDeletion: allowDeletion
                            )
                        }
                    )) {
                        Text(URL(fileURLWithPath: pair.cloudName).lastPathComponent).tag(pair.cloudName)
                        Text(URL(fileURLWithPath: pair.deviceName).lastPathComponent).tag(pair.deviceName)
                    }
                    .font(.subheadline)
                }

                NavigationLink {
                    let target = effectiveConfTarget(for: pair)
                    let seedDoc = seedConfDocumentForEditor(pair: pair, target: target)
                    ConfStructuredEditorView(
                        fileName: target,
                        initialDocument: seedDoc,
                        remoteLabel: snapshot.remoteLabel,
                        deviceSource: pair.deviceContent,
                        cloudSource: pair.cloudContent,
                        validateContent: { content in validateFile(target, content) },
                        onSave: { editedText in
                            validationError = nil
                            combinedConfTargetName = target
                            plan.combinePrimaryConf(
                                targetName: target,
                                customCombinedText: editedText,
                                in: snapshot,
                                allowDeletion: allowDeletion
                            )
                        }
                    )
                } label: {
                    HStack {
                        Label("Edit rules & settings…", systemImage: "slider.horizontal.3")
                        Spacer()
                        if isConfManuallyCustomized(pair: pair) {
                            statusBadge("Edited")
                        }
                    }
                }
                .disabled(isSyncing)
                .accessibilityIdentifier("ConflictEditConfRules")
            }
        } header: {
            Text("Rule configuration (.conf)")
        } footer: {
            if snapshot.mainConfConflict != nil {
                Text("iPhone and \(snapshot.remoteLabel) selected different .conf files. Pick a specific file to use as-is, or Combine both rule sets into one.")
            } else {
                Text("Combine merges [General], [Rule] and host sections without duplicating rules, keeping FINAL at the end.")
            }
        }
    }

    private func effectiveConfTarget(for pair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String)) -> String {
        if combinedConfTargetName == pair.deviceName || combinedConfTargetName == pair.cloudName {
            return combinedConfTargetName
        }
        return pair.cloudName
    }

    private func isConfCandidateSelected(_ candidate: SyncConfCandidate) -> Bool {
        if let main = snapshot.mainConfConflict, plan.selectedMainConf != candidate.name {
            _ = main
            return false
        }
        switch (candidate.source, plan.files[candidate.name]) {
        case (.device, .useDevice?): return true
        case (.cloud, .useCloud?): return true
        default: return false
        }
    }

    private func isPrimaryConfCombined(pair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String)) -> Bool {
        let target = effectiveConfTarget(for: pair)
        if case .custom = plan.files[target] { return true }
        return false
    }

    private func currentConfEditedText(for pair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String)) -> String? {
        for name in [pair.cloudName, pair.deviceName] {
            if case .custom(let text)? = plan.files[name] { return text }
        }
        return nil
    }

    private func isConfManuallyCustomized(pair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String)) -> Bool {
        guard let custom = currentConfEditedText(for: pair) else { return false }
        let autoCombined = SyncConfDocument.combine(device: pair.deviceContent, cloud: pair.cloudContent).render()
        return custom != autoCombined
    }

    private func seedConfDocumentForEditor(
        pair: (deviceName: String, deviceContent: String, cloudName: String, cloudContent: String),
        target: String
    ) -> SyncConfDocument {
        if case .custom(let text)? = plan.files[target] {
            // If matches auto-combined, preserve rich device/cloud provenance badges.
            let autoCombined = SyncConfDocument.combine(device: pair.deviceContent, cloud: pair.cloudContent)
            if text == autoCombined.render() {
                return autoCombined
            }
            return SyncConfDocument.parse(single: text, origin: .device)
        }
        if plan.files[pair.deviceName] == .useDevice, (snapshot.mainConfConflict == nil || plan.selectedMainConf == pair.deviceName) {
            return SyncConfDocument.parse(single: pair.deviceContent, origin: .device)
        }
        if plan.files[pair.cloudName] == .useCloud, (snapshot.mainConfConflict == nil || plan.selectedMainConf == pair.cloudName) {
            return SyncConfDocument.parse(single: pair.cloudContent, origin: .cloud)
        }
        return SyncConfDocument.combine(device: pair.deviceContent, cloud: pair.cloudContent)
    }

    // MARK: - Non-Conf File Sections (nodes.txt, policy.json, subscriptions.json, groups.json)

    private enum InlineFileChoice: Hashable {
        case none
        case device
        case cloud
        case combine
        case delete
    }

    @ViewBuilder
    private func nonConfFileSection(_ file: SyncConflictFile) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(fileSummaryLine(for: file))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    statusBadge(decisionLabel(for: file))
                }

                if file.localContent != nil && file.remoteContent != nil {
                    Picker("Resolution for \(file.name)", selection: Binding(
                        get: { inlineChoice(for: file) },
                        set: { applyInlineChoice($0, to: file) }
                    )) {
                        Text("Use iPhone").tag(InlineFileChoice.device)
                        Text("Use \(snapshot.remoteLabel)").tag(InlineFileChoice.cloud)
                        Text("Combine").tag(InlineFileChoice.combine)
                    }
                    .pickerStyle(.segmented)
                    .disabled(isSyncing)
                } else {
                    let survivingSide: InlineFileChoice = file.localContent != nil ? .device : .cloud
                    let survivingLabel = file.localContent != nil ? "Use iPhone" : "Use \(snapshot.remoteLabel)"
                    Picker("Resolution for \(file.name)", selection: Binding(
                        get: { inlineChoice(for: file) },
                        set: { applyInlineChoice($0, to: file) }
                    )) {
                        Text(survivingLabel).tag(survivingSide)
                        if allowDeletion {
                            Text("Delete").tag(InlineFileChoice.delete)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isSyncing)
                }
            }
            .padding(.vertical, 2)

            NavigationLink {
                structuredEditor(for: file)
            } label: {
                Label("Edit items…", systemImage: "checklist")
            }
            .disabled(isSyncing)
            .accessibilityIdentifier("ConflictEditItems_\(file.name)")
        } header: {
            Text(friendlyHeader(for: file.name))
        }
    }

    private func friendlyHeader(for name: String) -> String {
        switch SyncSourceKind.classify(name) {
        case .nodes: return "Manual nodes (nodes.txt)"
        case .policy: return "Custom overrides (policy.json)"
        case .subscriptions: return "Subscriptions (subscriptions.json)"
        case .groups: return "Group exclusions (groups.json)"
        default: return name
        }
    }

    private func fileSummaryLine(for file: SyncConflictFile) -> String {
        switch (file.localContent, file.remoteContent) {
        case (let l?, let r?):
            let lSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: l)
            let rSum = SyncSourceCombiner.itemSummary(fileName: file.name, content: r)
            return "iPhone: \(lSum) · \(snapshot.remoteLabel): \(rSum)"
        case (let l?, nil):
            return "iPhone: \(SyncSourceCombiner.itemSummary(fileName: file.name, content: l)) · Removed in \(snapshot.remoteLabel)"
        case (nil, let r?):
            return "Removed on iPhone · \(snapshot.remoteLabel): \(SyncSourceCombiner.itemSummary(fileName: file.name, content: r))"
        case (nil, nil):
            return "Removed on both sides"
        }
    }

    private func inlineChoice(for file: SyncConflictFile) -> InlineFileChoice {
        switch plan.files[file.name] {
        case nil: return .none
        case .useDevice: return .device
        case .useCloud: return .cloud
        case .custom: return .combine
        case .delete: return .delete
        }
    }

    private func applyInlineChoice(_ choice: InlineFileChoice, to file: SyncConflictFile) {
        validationError = nil
        switch choice {
        case .none:
            break
        case .device:
            plan.files[file.name] = .useDevice
        case .cloud:
            plan.files[file.name] = .useCloud
        case .combine:
            do {
                try plan.combineSingleFile(file, allowDeletion: allowDeletion)
            } catch {
                validationError = error.localizedDescription
            }
        case .delete:
            plan.files[file.name] = .delete
        }
    }

    private func decisionLabel(for file: SyncConflictFile) -> String {
        switch plan.files[file.name] {
        case nil:
            return "Choose"
        case .useDevice:
            return "iPhone"
        case .useCloud:
            return snapshot.remoteLabel
        case .custom(let customText):
            if let l = file.localContent, let r = file.remoteContent,
               let auto = try? SyncSourceCombiner.combineText(fileName: file.name, device: l, cloud: r),
               auto == customText {
                return "Combined"
            }
            return "Edited"
        case .delete:
            return "Delete"
        }
    }

    @ViewBuilder
    private func statusBadge(_ label: String) -> some View {
        let isPending = (label == "Choose")
        let isDelete = (label == "Delete")
        let accentFg = colorScheme == .dark
            ? Color(red: 0.62, green: 0.76, blue: 1.0)
            : Color(red: 0.20, green: 0.35, blue: 0.72)
        let deleteFg = colorScheme == .dark
            ? Color(red: 1.0, green: 0.56, blue: 0.55)
            : Color(red: 0.75, green: 0.16, blue: 0.18)
        let bg: Color = isPending
            ? Color(uiColor: .tertiarySystemFill)
            : (isDelete ? deleteFg.opacity(0.18) : accentFg.opacity(colorScheme == .dark ? 0.20 : 0.13))
        let fg: Color = isPending
            ? .secondary
            : (isDelete ? deleteFg : accentFg)
        Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(bg, in: Capsule())
            .foregroundStyle(fg)
    }

    @ViewBuilder
    private func structuredEditor(for file: SyncConflictFile) -> some View {
        let currentDecision = plan.files[file.name]
        switch SyncSourceKind.classify(file.name) {
        case .nodes:
            NodesConflictEditorView(
                file: file,
                remoteLabel: snapshot.remoteLabel,
                initialDecision: currentDecision,
                validate: { text in validateFile(file.name, text) },
                onCommit: { decision in
                    validationError = nil
                    plan.files[file.name] = decision
                }
            )
        case .policy:
            PolicyConflictEditorView(
                file: file,
                remoteLabel: snapshot.remoteLabel,
                initialDecision: currentDecision,
                validate: { text in validateFile(file.name, text) },
                onCommit: { decision in
                    validationError = nil
                    plan.files[file.name] = decision
                }
            )
        case .subscriptions:
            SubscriptionsConflictEditorView(
                file: file,
                remoteLabel: snapshot.remoteLabel,
                initialDecision: currentDecision,
                validate: { text in validateFile(file.name, text) },
                onCommit: { decision in
                    validationError = nil
                    plan.files[file.name] = decision
                }
            )
        case .groups:
            GroupsConflictEditorView(
                file: file,
                remoteLabel: snapshot.remoteLabel,
                initialDecision: currentDecision,
                validate: { text in validateFile(file.name, text) },
                onCommit: { decision in
                    validationError = nil
                    plan.files[file.name] = decision
                }
            )
        default:
            let initialRaw: String = {
                switch currentDecision {
                case .custom(let t): return t
                case .useCloud: return file.remoteContent ?? file.localContent ?? ""
                default: return file.localContent ?? file.remoteContent ?? ""
                }
            }()
            RawSourceTextEditorSheet(
                title: file.name,
                initialText: SyncSourceCombiner.prettyTextForRawEditor(fileName: file.name, content: initialRaw),
                validate: { text in validateFile(file.name, text) }
            ) { saved in
                validationError = nil
                plan.files[file.name] = .custom(saved)
            }
        }
    }

    // MARK: - Helpers

    private var resolvedCount: Int {
        snapshot.files.filter { plan.files[$0.name] != nil }.count
    }

    private var isAllCombined: Bool {
        guard plan.isComplete(for: snapshot) else { return false }
        return snapshot.files.contains { file in
            if case .custom = plan.files[file.name] { return true }
            return false
        }
    }

    private func allDecisionsMatch(_ target: SyncFileDecision) -> Bool {
        guard !snapshot.files.isEmpty else { return false }
        for file in snapshot.files {
            guard let decision = plan.files[file.name] else { return false }
            switch (target, decision) {
            case (.useDevice, .useDevice): continue
            case (.useDevice, .delete) where file.localContent == nil: continue
            case (.useCloud, .useCloud): continue
            case (.useCloud, .delete) where file.remoteContent == nil: continue
            default: return false
            }
        }
        if let main = snapshot.mainConfConflict {
            let expected = target == .useDevice ? main.localMainConf : main.remoteMainConf
            if plan.selectedMainConf != expected { return false }
        }
        return true
    }

    private func submitResolution() {
        if let error = validatePlan(plan) {
            validationError = error
            return
        }
        validationError = nil
        didSubmit = true
        onApply(plan)
    }
}

// MARK: - Structured Item Editors for nodes.txt, policy.json, subscriptions.json, groups.json

struct NodesConflictEditorView: View {
    let file: SyncConflictFile
    let remoteLabel: String
    let validate: (String) -> String?
    let onCommit: (SyncFileDecision) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var doc: SyncNodesDocument
    @State private var query = ""
    @State private var showAddSheet = false
    @State private var newShareLink = ""
    @State private var showRawEditor = false
    @State private var errorMessage: String?

    init(
        file: SyncConflictFile,
        remoteLabel: String,
        initialDecision: SyncFileDecision?,
        validate: @escaping (String) -> String?,
        onCommit: @escaping (SyncFileDecision) -> Void
    ) {
        self.file = file
        self.remoteLabel = remoteLabel
        self.validate = validate
        self.onCommit = onCommit

        let seeded: SyncNodesDocument
        switch initialDecision {
        case .custom(let text):
            if let l = file.localContent, let r = file.remoteContent {
                let auto = SyncNodesDocument.combine(device: l, cloud: r)
                seeded = (auto.render() == text) ? auto : SyncNodesDocument.parse(single: text)
            } else {
                seeded = SyncNodesDocument.parse(single: text)
            }
        case .useDevice:
            seeded = SyncNodesDocument.parse(single: file.localContent ?? "", origin: .device)
        case .useCloud:
            seeded = SyncNodesDocument.parse(single: file.remoteContent ?? "", origin: .cloud)
        case .delete, nil:
            if let l = file.localContent, let r = file.remoteContent {
                seeded = SyncNodesDocument.combine(device: l, cloud: r)
            } else {
                seeded = SyncNodesDocument.parse(single: file.localContent ?? file.remoteContent ?? "")
            }
        }
        _doc = State(initialValue: seeded)
    }

    private var filteredItems: [SyncNodesDocument.NodeItem] {
        doc.items.filter { item in
            guard !query.isEmpty else { return true }
            return item.title.localizedCaseInsensitiveContains(query) || item.subtitle.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            if let errorMessage {
                Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                Button {
                    newShareLink = ""
                    showAddSheet = true
                } label: {
                    Label("Add node share link…", systemImage: "plus.circle.fill")
                }
            }
            Section {
                if filteredItems.isEmpty {
                    Text("No nodes.").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(filteredItems) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.body)
                                    .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                                if let badge = originLabel(item.origin, remote: remoteLabel) {
                                    originTag(badge, origin: item.origin)
                                }
                            }
                            Text(item.subtitle)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { item.isEnabled },
                            set: { newVal in
                                if let idx = doc.items.firstIndex(where: { $0.id == item.id }) {
                                    doc.items[idx].isEnabled = newVal
                                }
                            }
                        ))
                        .labelsHidden()
                    }
                }
            } header: {
                Text("Nodes (\(doc.items.filter(\.isEnabled).count) enabled)")
                    .monospacedDigit()
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "Node name or host")
        .navigationTitle("Manual Nodes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if let l = file.localContent, let r = file.remoteContent {
                        Button("Combine iPhone + \(remoteLabel)") { doc = SyncNodesDocument.combine(device: l, cloud: r) }
                    }
                    if let l = file.localContent {
                        Button("Load iPhone copy") { doc = SyncNodesDocument.parse(single: l, origin: .device) }
                    }
                    if let r = file.remoteContent {
                        Button("Load \(remoteLabel) copy") { doc = SyncNodesDocument.parse(single: r, origin: .cloud) }
                    }
                    Divider()
                    Button("Advanced Raw Text…") { showRawEditor = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let rendered = doc.render()
                    if let err = validate(rendered) {
                        errorMessage = err
                        return
                    }
                    onCommit(.custom(rendered))
                    dismiss()
                }
                .fontWeight(.semibold)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                Form {
                    TextField("vless://, trojan://, ss:// or vmess://", text: $newShareLink, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .navigationTitle("Add Node Link")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAddSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            doc.addShareLink(newShareLink)
                            showAddSheet = false
                        }
                        .disabled(newShareLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showRawEditor) {
            RawSourceTextEditorSheet(title: "nodes.txt", initialText: doc.render(), validate: validate) { raw in
                doc = SyncNodesDocument.parse(single: raw, origin: .added)
            }
        }
    }
}

struct PolicyConflictEditorView: View {
    let file: SyncConflictFile
    let remoteLabel: String
    let validate: (String) -> String?
    let onCommit: (SyncFileDecision) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var doc: SyncPolicyDocument
    @State private var query = ""
    @State private var showAddSheet = false
    @State private var newMatch = ""
    @State private var newAction = "proxy"
    @State private var showRawEditor = false
    @State private var errorMessage: String?

    init(
        file: SyncConflictFile,
        remoteLabel: String,
        initialDecision: SyncFileDecision?,
        validate: @escaping (String) -> String?,
        onCommit: @escaping (SyncFileDecision) -> Void
    ) {
        self.file = file
        self.remoteLabel = remoteLabel
        self.validate = validate
        self.onCommit = onCommit

        let fallback = SyncPolicyDocument(items: [])
        let seeded: SyncPolicyDocument
        switch initialDecision {
        case .custom(let text):
            if let l = file.localContent, let r = file.remoteContent,
               let auto = try? SyncPolicyDocument.combine(device: l, cloud: r),
               (try? auto.render()) == text {
                seeded = auto
            } else {
                seeded = (try? SyncPolicyDocument.parse(single: text)) ?? fallback
            }
        case .useDevice:
            seeded = (try? SyncPolicyDocument.parse(single: file.localContent ?? "[]", origin: .device)) ?? fallback
        case .useCloud:
            seeded = (try? SyncPolicyDocument.parse(single: file.remoteContent ?? "[]", origin: .cloud)) ?? fallback
        case .delete, nil:
            if let l = file.localContent, let r = file.remoteContent {
                seeded = (try? SyncPolicyDocument.combine(device: l, cloud: r)) ?? fallback
            } else {
                seeded = (try? SyncPolicyDocument.parse(single: file.localContent ?? file.remoteContent ?? "[]")) ?? fallback
            }
        }
        _doc = State(initialValue: seeded)
    }

    private var filteredItems: [SyncPolicyDocument.PolicyItem] {
        doc.items.filter { item in
            guard !query.isEmpty else { return true }
            return item.match.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            if let errorMessage {
                Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                Button {
                    newMatch = ""
                    newAction = "proxy"
                    showAddSheet = true
                } label: {
                    Label("Add custom override…", systemImage: "plus.circle.fill")
                }
            }
            Section {
                if filteredItems.isEmpty {
                    Text("No custom override rules.").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(filteredItems) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                if let badge = originLabel(item.origin, remote: remoteLabel) {
                                    originTag(badge, origin: item.origin)
                                }
                                Text(item.match)
                                    .font(.footnote.monospaced())
                                    .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Toggle("", isOn: Binding(
                                get: { item.isEnabled },
                                set: { newVal in
                                    if let idx = doc.items.firstIndex(where: { $0.id == item.id }) {
                                        doc.items[idx].isEnabled = newVal
                                    }
                                }
                            ))
                            .labelsHidden()
                        }
                        Picker("Action", selection: Binding(
                            get: { item.selectedAction },
                            set: { newAct in
                                if let idx = doc.items.firstIndex(where: { $0.id == item.id }) {
                                    doc.items[idx].selectedAction = newAct
                                }
                            }
                        )) {
                            ForEach(SyncPolicyDocument.allowedActions, id: \.self) { act in
                                Text(act).tag(act)
                            }
                        }
                        .pickerStyle(.segmented)
                        if item.origin == .conflict,
                           let da = item.deviceAction,
                           let ca = item.cloudAction {
                            Text("iPhone: \(da) · \(remoteLabel): \(ca)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Custom overrides (\(doc.items.filter(\.isEnabled).count) enabled)")
                    .monospacedDigit()
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "Domain or CIDR match")
        .navigationTitle("Custom Overrides")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if let l = file.localContent, let r = file.remoteContent {
                        Button("Combine iPhone + \(remoteLabel)") {
                            if let combined = try? SyncPolicyDocument.combine(device: l, cloud: r) { doc = combined }
                        }
                    }
                    if let l = file.localContent {
                        Button("Load iPhone copy") {
                            if let parsed = try? SyncPolicyDocument.parse(single: l, origin: .device) { doc = parsed }
                        }
                    }
                    if let r = file.remoteContent {
                        Button("Load \(remoteLabel) copy") {
                            if let parsed = try? SyncPolicyDocument.parse(single: r, origin: .cloud) { doc = parsed }
                        }
                    }
                    Divider()
                    Button("Advanced Raw JSON…") { showRawEditor = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        let rendered = try doc.render()
                        if let err = validate(rendered) {
                            errorMessage = err
                            return
                        }
                        onCommit(.custom(rendered))
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .fontWeight(.semibold)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                Form {
                    TextField("Match (e.g. *.example.com or domain:example.com)", text: $newMatch)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Action", selection: $newAction) {
                        ForEach(SyncPolicyDocument.allowedActions, id: \.self) { act in
                            Text(act).tag(act)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .navigationTitle("Add Override")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAddSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            doc.addRule(match: newMatch, action: newAction)
                            showAddSheet = false
                        }
                        .disabled(newMatch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showRawEditor) {
            let pretty = SyncSourceCombiner.prettyTextForRawEditor(
                fileName: "policy.json",
                content: (try? doc.render()) ?? "[]"
            )
            RawSourceTextEditorSheet(title: "policy.json", initialText: pretty, validate: validate) { raw in
                if let parsed = try? SyncPolicyDocument.parse(single: raw, origin: .added) {
                    doc = parsed
                }
            }
        }
    }
}

private struct SubscriptionsConflictEditorView: View {
    let file: SyncConflictFile
    let remoteLabel: String
    let validate: (String) -> String?
    let onCommit: (SyncFileDecision) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var doc: SyncSubscriptionsDocument
    @State private var showAddSheet = false
    @State private var newName = ""
    @State private var newURL = ""
    @State private var newFormat = "auto"
    @State private var showRawEditor = false
    @State private var errorMessage: String?

    init(
        file: SyncConflictFile,
        remoteLabel: String,
        initialDecision: SyncFileDecision?,
        validate: @escaping (String) -> String?,
        onCommit: @escaping (SyncFileDecision) -> Void
    ) {
        self.file = file
        self.remoteLabel = remoteLabel
        self.validate = validate
        self.onCommit = onCommit

        let fallback = SyncSubscriptionsDocument(items: [])
        switch initialDecision {
        case .custom(let text):
            if let l = file.localContent, let r = file.remoteContent,
               let auto = try? SyncSubscriptionsDocument.combine(device: l, cloud: r),
               (try? auto.render()) == text {
                _doc = State(initialValue: auto)
            } else {
                _doc = State(initialValue: (try? SyncSubscriptionsDocument.parse(single: text)) ?? fallback)
            }
        case .useDevice:
            _doc = State(initialValue: (try? SyncSubscriptionsDocument.parse(single: file.localContent ?? "[]", origin: .device)) ?? fallback)
        case .useCloud:
            _doc = State(initialValue: (try? SyncSubscriptionsDocument.parse(single: file.remoteContent ?? "[]", origin: .cloud)) ?? fallback)
        case .delete, nil:
            if let l = file.localContent, let r = file.remoteContent {
                _doc = State(initialValue: (try? SyncSubscriptionsDocument.combine(device: l, cloud: r)) ?? fallback)
            } else {
                _doc = State(initialValue: (try? SyncSubscriptionsDocument.parse(single: file.localContent ?? file.remoteContent ?? "[]")) ?? fallback)
            }
        }
    }

    var body: some View {
        List {
            if let errorMessage {
                Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                Button {
                    newName = ""
                    newURL = ""
                    newFormat = "auto"
                    showAddSheet = true
                } label: {
                    Label("Add subscription…", systemImage: "plus.circle.fill")
                }
            }
            Section {
                if doc.items.isEmpty {
                    Text("No subscriptions.").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach($doc.items) { $item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(item.name)
                                .font(.body)
                                .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                            if let badge = originLabel(item.origin, remote: remoteLabel) {
                                originTag(badge, origin: item.origin)
                            }
                            Spacer()
                            Menu {
                                ForEach(SyncSubscriptionsDocument.allowedFormats, id: \.self) { fmt in
                                    Button(fmt) { item.format = fmt }
                                }
                            } label: {
                                Text(item.format)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
                            Toggle("", isOn: $item.isEnabled)
                                .labelsHidden()
                        }
                        Text(item.maskedURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Subscriptions (\(doc.items.filter(\.isEnabled).count) enabled)")
                    .monospacedDigit()
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscriptions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if let l = file.localContent, let r = file.remoteContent {
                        Button("Combine iPhone + \(remoteLabel)") {
                            if let c = try? SyncSubscriptionsDocument.combine(device: l, cloud: r) { doc = c }
                        }
                    }
                    Divider()
                    Button("Advanced Raw JSON…") { showRawEditor = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        let rendered = try doc.render()
                        if let err = validate(rendered) {
                            errorMessage = err
                            return
                        }
                        onCommit(.custom(rendered))
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .fontWeight(.semibold)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                Form {
                    TextField("Name", text: $newName)
                    TextField("HTTPS feed URL", text: $newURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Format", selection: $newFormat) {
                        ForEach(SyncSubscriptionsDocument.allowedFormats, id: \.self) { fmt in
                            Text(fmt).tag(fmt)
                        }
                    }
                }
                .navigationTitle("Add Subscription")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAddSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            doc.addSubscription(name: newName, url: newURL, format: newFormat)
                            showAddSheet = false
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showRawEditor) {
            let pretty = SyncSourceCombiner.prettyTextForRawEditor(
                fileName: "subscriptions.json",
                content: (try? doc.render()) ?? "[]"
            )
            RawSourceTextEditorSheet(title: "subscriptions.json", initialText: pretty, validate: validate) { raw in
                if let parsed = try? SyncSubscriptionsDocument.parse(single: raw, origin: .added) {
                    doc = parsed
                }
            }
        }
    }
}

private struct GroupsConflictEditorView: View {
    let file: SyncConflictFile
    let remoteLabel: String
    let validate: (String) -> String?
    let onCommit: (SyncFileDecision) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var doc: SyncGroupsDocument
    @State private var showRawEditor = false
    @State private var errorMessage: String?

    init(
        file: SyncConflictFile,
        remoteLabel: String,
        initialDecision: SyncFileDecision?,
        validate: @escaping (String) -> String?,
        onCommit: @escaping (SyncFileDecision) -> Void
    ) {
        self.file = file
        self.remoteLabel = remoteLabel
        self.validate = validate
        self.onCommit = onCommit

        let fallback = SyncGroupsDocument(items: [])
        switch initialDecision {
        case .custom(let text):
            _doc = State(initialValue: (try? SyncGroupsDocument.parse(single: text)) ?? fallback)
        case .useDevice:
            _doc = State(initialValue: (try? SyncGroupsDocument.parse(single: file.localContent ?? "{}", origin: .device)) ?? fallback)
        case .useCloud:
            _doc = State(initialValue: (try? SyncGroupsDocument.parse(single: file.remoteContent ?? "{}", origin: .cloud)) ?? fallback)
        case .delete, nil:
            if let l = file.localContent, let r = file.remoteContent {
                _doc = State(initialValue: (try? SyncGroupsDocument.combine(device: l, cloud: r)) ?? fallback)
            } else {
                _doc = State(initialValue: (try? SyncGroupsDocument.parse(single: file.localContent ?? file.remoteContent ?? "{}")) ?? fallback)
            }
        }
    }

    var body: some View {
        List {
            if let errorMessage {
                Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            }
            ForEach(SyncGroupsDocument.orderedGroups, id: \.self) { groupName in
                let groupItems = doc.items.filter { $0.group == groupName }
                Section(groupName) {
                    if groupItems.isEmpty {
                        Text("No excluded nodes in \(groupName).").font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(groupItems) { item in
                        HStack {
                            Text(item.member)
                                .font(.body)
                            if let badge = originLabel(item.origin, remote: remoteLabel) {
                                originTag(badge, origin: item.origin)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { item.isEnabled },
                                set: { newVal in
                                    if let idx = doc.items.firstIndex(where: { $0.id == item.id }) {
                                        doc.items[idx].isEnabled = newVal
                                    }
                                }
                            ))
                            .labelsHidden()
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Group Exclusions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Raw JSON") { showRawEditor = true }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        let rendered = try doc.render()
                        if let err = validate(rendered) {
                            errorMessage = err
                            return
                        }
                        onCommit(.custom(rendered))
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .fontWeight(.semibold)
            }
        }
        .sheet(isPresented: $showRawEditor) {
            let pretty = SyncSourceCombiner.prettyTextForRawEditor(
                fileName: AutomaticGroupSources.fileName,
                content: (try? doc.render()) ?? "{}"
            )
            RawSourceTextEditorSheet(title: "groups.json", initialText: pretty, validate: validate) { raw in
                if let parsed = try? SyncGroupsDocument.parse(single: raw, origin: .added) {
                    doc = parsed
                }
            }
        }
    }
}

private func originLabel(_ origin: SyncItemOrigin, remote: String) -> String? {
    switch origin {
    case .both: return nil
    case .device: return "iPhone"
    case .cloud: return remote
    case .conflict: return "Conflict"
    case .added: return "Added"
    }
}

private struct OriginTagView: View {
    let text: String
    let origin: SyncItemOrigin
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let fg: Color = (origin == .conflict)
            ? (colorScheme == .dark ? Color(red: 1.0, green: 0.73, blue: 0.32) : Color(red: 0.70, green: 0.35, blue: 0.0))
            : (colorScheme == .dark ? Color(red: 0.62, green: 0.76, blue: 1.0) : Color(red: 0.20, green: 0.35, blue: 0.72))
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(fg.opacity(colorScheme == .dark ? 0.20 : 0.13), in: Capsule())
            .foregroundStyle(fg)
    }
}

private func originTag(_ text: String, origin: SyncItemOrigin) -> some View {
    OriginTagView(text: text, origin: origin)
}
