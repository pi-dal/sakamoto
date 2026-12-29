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
    // Seeded once per presented conflict sheet; pruned/updated only when remote
    // snapshot refreshes due to concurrent drift so manual edits survive retries.
    @State private var plan = SyncConflictResolutionPlan()
    @State private var validationError: String?
    @State private var didSubmit = false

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

                Section {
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
                    Text("Batch choice")
                } footer: {
                    Text("Batch choices prefill every row below. You can still open any file to compare differences or edit its merged content before syncing.")
                }

                if let mainConflict = snapshot.mainConfConflict {
                    Section {
                        ForEach(mainConfOptions(for: mainConflict), id: \.path) { option in
                            Button {
                                validationError = nil
                                plan.selectedMainConf = option.path
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(URL(fileURLWithPath: option.path).lastPathComponent)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        Text("\(option.path) · \(option.origin)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if plan.selectedMainConf == option.path {
                                        Image(systemName: "checkmark")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(SakamotoPalette.controlAccent)
                                    }
                                }
                                .frame(minHeight: 40)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isSyncing)
                        }
                    } header: {
                        Text("Active rule file")
                    } footer: {
                        Text("Both copies selected a different active .conf entry. Pick which rule file stays active after merging.")
                    }
                }

                Section {
                    ForEach(snapshot.files) { file in
                        NavigationLink {
                            SyncConflictFileEditorView(
                                file: file,
                                remoteLabel: snapshot.remoteLabel,
                                allowDeletion: allowDeletion,
                                initialDecision: plan.files[file.name],
                                validateFile: { content in validateFile(file.name, content) },
                                onCommit: { decision in
                                    validationError = nil
                                    plan.files[file.name] = decision
                                }
                            )
                        } label: {
                            SyncConflictFileRow(
                                file: file,
                                remoteLabel: snapshot.remoteLabel,
                                decision: plan.files[file.name]
                            )
                        }
                        .disabled(isSyncing)
                        .accessibilityIdentifier("ConflictRow_\(file.name)")
                    }
                } header: {
                    Text("Conflicting files (\(resolvedCount)/\(snapshot.files.count))")
                        .monospacedDigit()
                } footer: {
                    Text("Tap a file to compare differing blocks or edit the merged text. Non-conflicting updates on either side are preserved automatically.")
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

    private var resolvedCount: Int {
        snapshot.files.filter { plan.files[$0.name] != nil }.count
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

    private func mainConfOptions(for conflict: SyncMainConfConflict) -> [(path: String, origin: String)] {
        var out: [(String, String)] = []
        if !conflict.localMainConf.isEmpty {
            out.append((conflict.localMainConf, "This iPhone"))
        }
        if !conflict.remoteMainConf.isEmpty && conflict.remoteMainConf != conflict.localMainConf {
            out.append((conflict.remoteMainConf, snapshot.remoteLabel))
        }
        return out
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

private struct SyncConflictFileRow: View {
    let file: SyncConflictFile
    let remoteLabel: String
    let decision: SyncFileDecision?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(URL(fileURLWithPath: file.name).lastPathComponent)
                    .font(.body)
                    .foregroundStyle(.primary)
                if file.name.contains("/") {
                    Text(file.name)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(diffSummary)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(badgeLabel)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(badgeBackground, in: Capsule())
                .foregroundStyle(badgeForeground)
        }
        .padding(.vertical, 2)
    }

    private var diffSummary: String {
        switch (file.localContent, file.remoteContent) {
        case (let local?, let remote?):
            let analysis = SyncConflictDiff.analyze(device: local, cloud: remote)
            let blocks = analysis.conflictBlockCount
            let blockNoun = blocks == 1 ? "1 differing block" : "\(blocks) differing blocks"
            return "\(blockNoun) · +\(analysis.addedLineCount) / −\(analysis.removedLineCount) lines"
        case (nil, .some):
            return "Removed on This iPhone · present in \(remoteLabel)"
        case (.some, nil):
            return "Present on This iPhone · removed in \(remoteLabel)"
        case (nil, nil):
            return "Removed on both sides"
        }
    }

    private var badgeLabel: String {
        switch decision {
        case nil:
            return "Review"
        case .useDevice:
            return "iPhone"
        case .useCloud:
            return remoteLabel
        case .custom:
            return "Edited"
        case .delete:
            return "Delete"
        }
    }

    private var badgeBackground: Color {
        switch decision {
        case nil:
            return Color(uiColor: .tertiarySystemFill)
        case .useDevice, .useCloud, .custom:
            return SakamotoPalette.controlAccent.opacity(0.16)
        case .delete:
            return Color.red.opacity(0.15)
        }
    }

    private var badgeForeground: Color {
        switch decision {
        case nil:
            return .secondary
        case .useDevice, .useCloud, .custom:
            return SakamotoPalette.controlAccent
        case .delete:
            return .red
        }
    }
}

struct SyncConflictFileEditorView: View {
    enum Mode: String, CaseIterable {
        case blocks = "Compare Blocks"
        case editor = "Edit Text"
    }

    let file: SyncConflictFile
    let remoteLabel: String
    let allowDeletion: Bool
    let initialDecision: SyncFileDecision?
    let validateFile: (String) -> String?
    let onCommit: (SyncFileDecision) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editorFocused: Bool
    @State private var mode: Mode
    @State private var hunkChoices: [Int: DiffHunkChoice]
    @State private var expandedContextIDs: Set<Int> = []
    @State private var draftText: String
    @State private var errorMessage: String?

    private let analysis: SyncConflictDiffAnalysis?

    init(
        file: SyncConflictFile,
        remoteLabel: String,
        allowDeletion: Bool,
        initialDecision: SyncFileDecision?,
        validateFile: @escaping (String) -> String?,
        onCommit: @escaping (SyncFileDecision) -> Void
    ) {
        self.file = file
        self.remoteLabel = remoteLabel
        self.allowDeletion = allowDeletion
        self.initialDecision = initialDecision
        self.validateFile = validateFile
        self.onCommit = onCommit

        let computedAnalysis: SyncConflictDiffAnalysis?
        if let local = file.localContent, let remote = file.remoteContent {
            computedAnalysis = SyncConflictDiff.analyze(device: local, cloud: remote)
        } else {
            computedAnalysis = nil
        }
        self.analysis = computedAnalysis

        var seededChoices: [Int: DiffHunkChoice] = [:]
        if let computedAnalysis {
            let defaultChoice: DiffHunkChoice = (initialDecision == .useCloud) ? .cloud : .device
            for segment in computedAnalysis.segments {
                if case .conflict = segment.kind {
                    seededChoices[segment.id] = defaultChoice
                }
            }
        }
        _hunkChoices = State(initialValue: seededChoices)

        let seededDraft: String
        switch initialDecision {
        case .custom(let customText):
            seededDraft = customText
        case .useCloud:
            seededDraft = file.remoteContent ?? file.localContent ?? ""
        case .useDevice, .delete, nil:
            seededDraft = file.localContent ?? file.remoteContent ?? ""
        }
        _draftText = State(initialValue: seededDraft)

        if case .custom = initialDecision {
            _mode = State(initialValue: .editor)
        } else if computedAnalysis == nil {
            _mode = State(initialValue: .editor)
        } else {
            _mode = State(initialValue: .blocks)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if analysis != nil {
                Picker("View mode", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(uiColor: .systemGroupedBackground))
            }

            if let errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .accessibilityIdentifier("ConflictFileValidationError")
            }

            switch mode {
            case .blocks:
                if let analysis {
                    blocksView(analysis: analysis)
                } else {
                    textEditorView
                }
            case .editor:
                textEditorView
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(URL(fileURLWithPath: file.name).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    commitDraft()
                }
                .fontWeight(.semibold)
                .accessibilityIdentifier("ConflictFileSave")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editorFocused = false }
            }
        }
    }

    @ViewBuilder
    private func blocksView(analysis: SyncConflictDiffAnalysis) -> some View {
        let assembled = analysis.assemble(choices: hunkChoices)
        let hasManualEdits = draftText != assembled

        List {
            Section {
                if file.localContent != nil {
                    Button {
                        errorMessage = nil
                        onCommit(.useDevice)
                        dismiss()
                    } label: {
                        Label("Keep entire iPhone copy", systemImage: "iphone")
                    }
                    .accessibilityIdentifier("ConflictKeepDevice")
                }
                if file.remoteContent != nil {
                    Button {
                        errorMessage = nil
                        onCommit(.useCloud)
                        dismiss()
                    } label: {
                        Label("Keep entire \(remoteLabel) copy", systemImage: "icloud")
                    }
                    .accessibilityIdentifier("ConflictKeepCloud")
                }

                if hasManualEdits {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Draft includes manual text edits.")
                            .font(.footnote.weight(.medium))
                        Text("Changing a block choice below rebuilds the draft from block selections, or switch to Edit Text to keep typing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                let blockLabel = analysis.conflictBlockCount == 1 ? "1 differing block" : "\(analysis.conflictBlockCount) differing blocks"
                Text("\(blockLabel). Pick which lines to keep for each block, then tap Save or switch to Edit Text to fine-tune.")
                    .monospacedDigit()
            }

            ForEach(analysis.segments) { segment in
                switch segment.kind {
                case .context(let lines):
                    contextSection(id: segment.id, lines: lines)
                case .conflict(let deviceLines, let cloudLines):
                    conflictBlockSection(
                        id: segment.id,
                        deviceLines: deviceLines,
                        cloudLines: cloudLines,
                        analysis: analysis
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private func contextSection(id: Int, lines: [String]) -> some View {
        let isExpanded = expandedContextIDs.contains(id) || lines.count <= 4
        Section {
            if isExpanded {
                Text(lines.joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lines.prefix(2).joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Button {
                        expandedContextIDs.insert(id)
                    } label: {
                        Text("Show \(lines.count - 4) unchanged lines")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(SakamotoPalette.controlAccent)
                    }
                    .buttonStyle(.plain)
                    Text(lines.suffix(2).joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            let lineNoun = lines.count == 1 ? "1 line" : "\(lines.count) lines"
            Text("Unchanged (\(lineNoun))")
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private func conflictBlockSection(
        id: Int,
        deviceLines: [String],
        cloudLines: [String],
        analysis: SyncConflictDiffAnalysis
    ) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("This iPhone")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if deviceLines.isEmpty {
                    Text("(No lines in iPhone copy)")
                        .font(.caption.italic())
                        .foregroundStyle(.tertiary)
                } else {
                    Text(deviceLines.map { "− " + $0 }.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(remoteLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if cloudLines.isEmpty {
                    Text("(No lines in \(remoteLabel) copy)")
                        .font(.caption.italic())
                        .foregroundStyle(.tertiary)
                } else {
                    Text(cloudLines.map { "+ " + $0 }.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(SakamotoPalette.controlAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            Picker("Keep block", selection: Binding(
                get: { hunkChoices[id] ?? .device },
                set: { newChoice in
                    hunkChoices[id] = newChoice
                    draftText = analysis.assemble(choices: hunkChoices)
                    errorMessage = nil
                }
            )) {
                Text("iPhone").tag(DiffHunkChoice.device)
                Text(remoteLabel).tag(DiffHunkChoice.cloud)
                Text("Both").tag(DiffHunkChoice.bothDeviceFirst)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("ConflictBlockPicker_\(id)")
        } header: {
            Text("Difference")
        }
    }

    private var textEditorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                let count = lineCount(of: draftText)
                Text(count == 1 ? "1 line" : "\(count) lines")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    if let local = file.localContent {
                        Button("Load iPhone copy") {
                            draftText = local
                            errorMessage = nil
                        }
                    }
                    if let remote = file.remoteContent {
                        Button("Load \(remoteLabel) copy") {
                            draftText = remote
                            errorMessage = nil
                        }
                    }
                    if let analysis {
                        Button("Rebuild from block selections") {
                            draftText = analysis.assemble(choices: hunkChoices)
                            errorMessage = nil
                        }
                    }
                    if allowDeletion && file.isOneSidedDeletion {
                        Divider()
                        Button("Delete this file", role: .destructive) {
                            errorMessage = nil
                            onCommit(.delete)
                            dismiss()
                        }
                    }
                } label: {
                    Label("Replace Draft", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.medium))
                }
                .accessibilityIdentifier("ConflictReplaceDraftMenu")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground))

            if file.isOneSidedDeletion {
                HStack(spacing: 8) {
                    Text(file.localContent == nil
                         ? "Removed on This iPhone. Save below to keep an edited copy, or choose Delete from Replace Draft."
                         : "Removed in \(remoteLabel). Save below to keep an edited copy, or choose Delete from Replace Draft.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
            }

            Divider()

            TextEditor(text: Binding(
                get: { draftText },
                set: { updated in
                    draftText = updated
                    if errorMessage != nil { errorMessage = nil }
                }
            ))
            .font(.footnote.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($editorFocused)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
            .accessibilityLabel("Merged source editor for \(file.name)")
            .accessibilityIdentifier("ConflictMergedTextEditor")
        }
    }

    private func lineCount(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let parts = normalized.components(separatedBy: "\n")
        return normalized.hasSuffix("\n") ? max(parts.count - 1, 1) : parts.count
    }

    private func commitDraft() {
        if let validationFailure = validateFile(draftText) {
            errorMessage = validationFailure
            return
        }
        errorMessage = nil
        if let local = file.localContent, draftText == local {
            onCommit(.useDevice)
        } else if let remote = file.remoteContent, draftText == remote {
            onCommit(.useCloud)
        } else {
            onCommit(.custom(draftText))
        }
        dismiss()
    }
}
