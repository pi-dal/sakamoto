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

    // Precomputed once per snapshot so `body` performs zero file parsing or diffing.
    @State private var units: [SyncConflictUnit]
    @State private var plan: SyncConflictResolutionPlan
    @State private var manuallyEditedUnits = Set<String>()
    @State private var navPath: [String] = []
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

        let initialUnits = snapshot.conflictUnits(allowDeletion: allowDeletion)
        var initialPlan = SyncConflictResolutionPlan()
        for unit in initialUnits where unit.availableChoices.count == 1 {
            if let only = unit.availableChoices.first {
                initialPlan.applyUnitChoice(only, for: unit, in: snapshot, allowDeletion: allowDeletion)
            }
        }
        _units = State(initialValue: initialUnits)
        _plan = State(initialValue: initialPlan)
    }

    private var isReadyToApply: Bool {
        !isSyncing && plan.isComplete(for: snapshot)
    }

    private var resolvedCount: Int {
        plan.resolvedUnitCount(for: units)
    }

    var body: some View {
        NavigationStack(path: $navPath) {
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

                if units.count > 1 {
                    batchBarSection
                }

                Section {
                    ForEach(units) { unit in
                        unitRow(unit)
                    }
                } header: {
                    Text("Conflicting files (\(resolvedCount)/\(units.count))")
                        .monospacedDigit()
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Conflicts")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { unitID in
                if let unit = units.first(where: { $0.id == unitID }) {
                    lazyDestinationEditor(for: unit)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSyncing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submitResolution()
                    } label: {
                        if isSyncing {
                            ProgressView()
                        } else {
                            Text("Apply")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!isReadyToApply)
                    .accessibilityIdentifier("ConflictApplyAndSync")
                }
            }
            .onChange(of: snapshot) { updated in
                let newUnits = updated.conflictUnits(allowDeletion: allowDeletion)
                let validNames = Set(updated.files.map(\.name))
                var nextPlan = plan
                nextPlan.files = nextPlan.files.filter { validNames.contains($0.key) }
                if updated.mainConfConflict == nil {
                    nextPlan.selectedMainConf = nil
                } else {
                    nextPlan.reconcileSelectedMainConf(in: updated)
                }
                for unit in newUnits where unit.availableChoices.count == 1 {
                    if nextPlan.currentUnitChoice(for: unit) == nil, let only = unit.availableChoices.first {
                        nextPlan.applyUnitChoice(only, for: unit, in: updated, allowDeletion: allowDeletion)
                    }
                }
                units = newUnits
                plan = nextPlan
                manuallyEditedUnits.removeAll()
                if didSubmit {
                    validationError = "The files changed since your last review. Review the updated copies before syncing."
                    didSubmit = false
                }
            }
            .onChange(of: hasActiveConflict) { active in
                if !active, didSubmit {
                    dismiss()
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

    // MARK: - Compact 1-Row Batch Bar

    private var batchChoice: SyncUnitChoice? {
        guard !units.isEmpty else { return nil }
        let choices = units.map { plan.currentUnitChoice(for: $0) }
        guard let first = choices.first, let unwrapped = first else { return nil }
        if choices.allSatisfy({ $0 == unwrapped }) {
            return unwrapped
        }
        return nil
    }

    private var batchBarSection: some View {
        Section {
            HStack(spacing: 10) {
                Text("All files")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                ConflictChoiceBar(
                    unitID: "all",
                    unitTitle: "All files",
                    choices: [.device, .cloud, .combine],
                    selected: batchChoice,
                    remoteLabel: snapshot.remoteLabel,
                    isEdited: false,
                    isDisabled: isSyncing
                ) { picked in
                    applyBatch(picked)
                }
                .frame(maxWidth: 248)
            }
            .padding(.vertical, 2)
        }
    }

    private func applyBatch(_ choice: SyncUnitChoice) {
        validationError = nil
        manuallyEditedUnits.removeAll()
        var next = plan
        switch choice {
        case .device:
            next.useAllDevice(for: snapshot)
            if !allowDeletion {
                for file in snapshot.files where file.localContent == nil && file.remoteContent != nil {
                    next.files[file.name] = .useCloud
                }
            }
        case .cloud:
            next.useAllCloud(for: snapshot)
            if !allowDeletion {
                for file in snapshot.files where file.remoteContent == nil && file.localContent != nil {
                    next.files[file.name] = .useDevice
                }
            }
        case .combine:
            for unit in units {
                let targetChoice: SyncUnitChoice = unit.availableChoices.contains(.combine)
                    ? .combine
                    : (unit.availableChoices.first ?? .device)
                next.applyUnitChoice(targetChoice, for: unit, in: snapshot, allowDeletion: allowDeletion)
            }
        case .delete:
            break
        }
        plan = next
    }

    // MARK: - Unified File Row (1 Visible Row == 1 Selectable Unit)

    @ViewBuilder
    private func unitRow(_ unit: SyncConflictUnit) -> some View {
        let selected = plan.currentUnitChoice(for: unit)
        let isEdited = manuallyEditedUnits.contains(unit.id) && selected == .combine

        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(unit.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(unit.countsSubtitle)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if unit.canEditItems {
                    Button {
                        navPath.append(unit.id)
                    } label: {
                        HStack(spacing: 3) {
                            Text(isEdited ? "Edited" : "Edit")
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accentForeground)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(accentForeground.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSyncing)
                    .accessibilityIdentifier("ConflictEditUnit_\(unit.id)")
                }
            }

            ConflictChoiceBar(
                unitID: unit.id,
                unitTitle: unit.title,
                choices: unit.availableChoices,
                selected: selected,
                remoteLabel: snapshot.remoteLabel,
                isEdited: isEdited,
                isDisabled: isSyncing
            ) { picked in
                validationError = nil
                manuallyEditedUnits.remove(unit.id)
                var next = plan
                next.applyUnitChoice(picked, for: unit, in: snapshot, allowDeletion: allowDeletion)
                plan = next
            }
        }
        .padding(.vertical, 4)
    }

    private var accentForeground: Color {
        colorScheme == .dark
            ? Color(red: 0.62, green: 0.76, blue: 1.0)
            : Color(red: 0.20, green: 0.35, blue: 0.72)
    }

    // MARK: - Lazy Structured Editors (Instantiated ONLY When User Taps Edit)

    @ViewBuilder
    private func lazyDestinationEditor(for unit: SyncConflictUnit) -> some View {
        switch unit.kind {
        case .confPair(let dFile, let cFile):
            let targetName = (plan.selectedMainConf == dFile.name) ? dFile.name : cFile.name
            let seedDoc = seedConfPairDocument(dFile: dFile, cFile: cFile)
            ConfStructuredEditorView(
                fileName: targetName,
                initialDocument: seedDoc,
                remoteLabel: snapshot.remoteLabel,
                deviceSource: dFile.localContent,
                cloudSource: cFile.remoteContent,
                validateContent: { content in validateFile(targetName, content) },
                onSave: { editedText in
                    validationError = nil
                    var next = plan
                    next.files[targetName] = .custom(editedText)
                    let otherName = (targetName == cFile.name) ? dFile.name : cFile.name
                    next.files[otherName] = allowDeletion ? .delete : (dFile.localContent != nil ? .useDevice : .useCloud)
                    if snapshot.mainConfConflict != nil {
                        next.selectedMainConf = targetName
                    }
                    plan = next
                    manuallyEditedUnits.insert(unit.id)
                }
            )

        case .singleFile(let file):
            switch SyncSourceKind.classify(file.name) {
            case .conf:
                let seedDoc = seedSingleConfDocument(file: file)
                ConfStructuredEditorView(
                    fileName: file.name,
                    initialDocument: seedDoc,
                    remoteLabel: snapshot.remoteLabel,
                    deviceSource: file.localContent,
                    cloudSource: file.remoteContent,
                    validateContent: { content in validateFile(file.name, content) },
                    onSave: { editedText in
                        commitEditedSingleFile(unitID: unit.id, file: file, decision: .custom(editedText))
                    }
                )
            case .nodes:
                NodesConflictEditorView(
                    file: file,
                    remoteLabel: snapshot.remoteLabel,
                    initialDecision: plan.files[file.name],
                    validate: { text in validateFile(file.name, text) },
                    onCommit: { decision in
                        commitEditedSingleFile(unitID: unit.id, file: file, decision: decision)
                    }
                )
            case .policy:
                PolicyConflictEditorView(
                    file: file,
                    remoteLabel: snapshot.remoteLabel,
                    initialDecision: plan.files[file.name],
                    validate: { text in validateFile(file.name, text) },
                    onCommit: { decision in
                        commitEditedSingleFile(unitID: unit.id, file: file, decision: decision)
                    }
                )
            case .subscriptions:
                SubscriptionsConflictEditorView(
                    file: file,
                    remoteLabel: snapshot.remoteLabel,
                    initialDecision: plan.files[file.name],
                    validate: { text in validateFile(file.name, text) },
                    onCommit: { decision in
                        commitEditedSingleFile(unitID: unit.id, file: file, decision: decision)
                    }
                )
            case .groups:
                GroupsConflictEditorView(
                    file: file,
                    remoteLabel: snapshot.remoteLabel,
                    initialDecision: plan.files[file.name],
                    validate: { text in validateFile(file.name, text) },
                    onCommit: { decision in
                        commitEditedSingleFile(unitID: unit.id, file: file, decision: decision)
                    }
                )
            case .other:
                let initialRaw: String = {
                    switch plan.files[file.name] {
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
                    commitEditedSingleFile(unitID: unit.id, file: file, decision: .custom(saved))
                }
            }
        }
    }

    private func commitEditedSingleFile(unitID: String, file: SyncConflictFile, decision: SyncFileDecision) {
        validationError = nil
        var next = plan
        next.files[file.name] = decision
        if SyncSourceKind.classify(file.name) == .conf, snapshot.mainConfConflict != nil {
            next.reconcileSelectedMainConf(in: snapshot, preferredEditedConf: file.name, preferredSide: .combine)
        }
        plan = next
        manuallyEditedUnits.insert(unitID)
    }

    private func seedConfPairDocument(dFile: SyncConflictFile, cFile: SyncConflictFile) -> SyncConfDocument {
        if case .custom(let text)? = plan.files[cFile.name] {
            return SyncConfDocument.parse(single: text, origin: .device)
        }
        if case .custom(let text)? = plan.files[dFile.name] {
            return SyncConfDocument.parse(single: text, origin: .device)
        }
        if plan.files[dFile.name] == .useDevice && plan.selectedMainConf == dFile.name {
            return SyncConfDocument.parse(single: dFile.localContent ?? "", origin: .device)
        }
        if plan.files[cFile.name] == .useCloud && plan.selectedMainConf == cFile.name {
            return SyncConfDocument.parse(single: cFile.remoteContent ?? "", origin: .cloud)
        }
        return SyncConfDocument.combine(device: dFile.localContent ?? "", cloud: cFile.remoteContent ?? "")
    }

    private func seedSingleConfDocument(file: SyncConflictFile) -> SyncConfDocument {
        switch plan.files[file.name] {
        case .custom(let text):
            return SyncConfDocument.parse(single: text, origin: .device)
        case .useDevice:
            return SyncConfDocument.parse(single: file.localContent ?? "", origin: .device)
        case .useCloud:
            return SyncConfDocument.parse(single: file.remoteContent ?? "", origin: .cloud)
        case .delete, nil:
            if let l = file.localContent, let r = file.remoteContent {
                return SyncConfDocument.combine(device: l, cloud: r)
            }
            if let l = file.localContent {
                return SyncConfDocument.parse(single: l, origin: .device)
            }
            return SyncConfDocument.parse(single: file.remoteContent ?? "", origin: .cloud)
        }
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

// MARK: - Deterministic Native-Styled Choice Bar (Immune to UISegmentedControl Untagged Selection)

private struct ConflictChoiceBar: View {
    let unitID: String
    let unitTitle: String
    let choices: [SyncUnitChoice]
    let selected: SyncUnitChoice?
    let remoteLabel: String
    let isEdited: Bool
    let isDisabled: Bool
    let onSelect: (SyncUnitChoice) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ForEach(choices, id: \.self) { choice in
                let isActive = (selected == choice)
                let text = label(for: choice, isActive: isActive)
                Button {
                    onSelect(choice)
                } label: {
                    Text(text)
                        .font(.caption.weight(isActive ? .semibold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(segmentBackground(choice: choice, isActive: isActive), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .foregroundStyle(segmentForeground(choice: choice, isActive: isActive))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .accessibilityLabel("\(text), \(unitTitle)")
                .accessibilityAddTraits(isActive ? .isSelected : [])
                .accessibilityIdentifier("ConflictChoice_\(unitID)_\(choice.rawValue)")
            }
        }
        .padding(3)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func label(for choice: SyncUnitChoice, isActive: Bool) -> String {
        switch choice {
        case .device: return "iPhone"
        case .cloud: return remoteLabel
        case .combine: return (isActive && isEdited) ? "Custom" : "Combine"
        case .delete: return "Delete"
        }
    }

    private func segmentBackground(choice: SyncUnitChoice, isActive: Bool) -> Color {
        guard isActive else { return .clear }
        if choice == .delete {
            return colorScheme == .dark
                ? Color(red: 0.45, green: 0.14, blue: 0.15)
                : Color(red: 0.98, green: 0.89, blue: 0.89)
        }
        return colorScheme == .dark
            ? Color(uiColor: .tertiarySystemBackground)
            : Color(uiColor: .systemBackground)
    }

    private func segmentForeground(choice: SyncUnitChoice, isActive: Bool) -> Color {
        if choice == .delete && isActive {
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.62, blue: 0.60)
                : Color(red: 0.75, green: 0.16, blue: 0.18)
        }
        if isActive {
            return .primary
        }
        return .secondary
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
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    newShareLink = ""
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add node share link")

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
                    Button("Raw Text…") { showRawEditor = true }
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
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    newMatch = ""
                    newAction = "proxy"
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add custom override")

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
                    Button("Raw JSON…") { showRawEditor = true }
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
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    newName = ""
                    newURL = ""
                    newFormat = "auto"
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add subscription")

                Menu {
                    if let l = file.localContent, let r = file.remoteContent {
                        Button("Combine iPhone + \(remoteLabel)") {
                            if let c = try? SyncSubscriptionsDocument.combine(device: l, cloud: r) { doc = c }
                        }
                    }
                    Divider()
                    Button("Raw JSON…") { showRawEditor = true }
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
