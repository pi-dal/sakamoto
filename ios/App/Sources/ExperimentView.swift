import SwiftUI
import SakamotoKit

/// Settings share the selected profile. Runtime data belongs to the running
/// extension profile and remains local; no UI-process monitoring is required.
struct ExperimentView: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        ProfileExperimentView(model: model, profileID: model.store.selectedProfileID)
            .id(model.store.selectedProfileID)
    }
}

private struct ProfileExperimentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: SettingsModel
    let profileID: String?
    @State private var settings = ExperimentSettings()
    @State private var runtime = ExperimentRuntimeState()
    @State private var runtimeCache = ExperimentRuntimeFileCache()
    @State private var error: String?
    @State private var busy = false
    @State private var confirmAuto = false
    @State private var runtimeUnavailable = false
    @State private var priorityGroup = ""
    @State private var priorityMembers = ""
    @State private var confirmApply = false
    @State private var selectedFailures: Set<String> = []
    @State private var showFailurePicker = false

    var body: some View {
        Form {
            Section("Learning") {
                HStack {
                    Label(learningModeTitle, systemImage: settings.mode == .auto ? "wand.and.stars" : "circle.dashed")
                    Spacer()
                    Text(runtime.learned.isEmpty ? "No routes" : "\(runtime.learned.count) routes")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(learningStateText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if !runtime.status.isEmpty {
                    LabeledContent("Runtime", value: runtime.status)
                        .font(.footnote)
                }
            }

            Section("Traffic policy") {
                Picker("Unmatched policy", selection: Binding(get: { settings.mode }, set: { mode in
                    if mode == .auto { confirmAuto = true }
                    else { update { $0.mode = mode } }
                })) {
                    ForEach(ExperimentMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .sakamotoInspectTag("ExperimentMode")
                Text("Off: unmatched traffic connects directly. On: uses the configured proxy. Auto: verifies correlated direct failures before learning a proxy route.")
                    .font(.footnote).foregroundStyle(.secondary)
                Stepper("Direct failure threshold: \(settings.threshold)", value: Binding(get: { settings.threshold }, set: { value in update { $0.threshold = value } }), in: 1...20)
                Toggle("CF region auto-proxy", isOn: Binding(get: { settings.cfRegionBlock }, set: { value in update { $0.cfRegionBlock = value } }))
                Text("Requires explicit Cloudflare region-block evidence and a recent healthy proxy. Generic HTTP 403s, challenge pages and zero traffic never count. HTTPS response bodies are not intercepted.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(SettingsOverrides.experimentProxy(in: model.store.content) == nil || busy)

            Section("Proxy fallback") {
                Toggle("Automatic fallback", isOn: Binding(get: { settings.fallbackEnabled }, set: { value in update { $0.fallbackEnabled = value } }))
                Stepper("Recovery rounds: \(settings.recoverAfter)", value: Binding(get: { settings.recoverAfter }, set: { value in update { $0.recoverAfter = value } }), in: 1...20)
                ForEach(settings.fallbacks.keys.sorted(), id: \.self) { group in
                    VStack(alignment: .leading) {
                        Text(group)
                        Text(settings.fallbacks[group, default: []].joined(separator: " → ")).font(.footnote).foregroundStyle(.secondary)
                    }
                    .swipeActions { Button("Remove", role: .destructive) { update { $0.fallbacks.removeValue(forKey: group) } } }
                }
                DisclosureGroup("Edit priority chain") {
                    TextField("Selector group tag", text: $priorityGroup).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Priority tags, comma-separated", text: $priorityMembers).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save priority chain") {
                        let group = priorityGroup.trimmingCharacters(in: .whitespacesAndNewlines)
                        let members = priorityMembers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        update { $0.fallbacks[group] = members }
                    }
                    .disabled(priorityGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || priorityMembers.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("Run recovery tests") { Task { await perform { try await model.tunnel.recoverExperiment() } } }
                    .disabled(busy || !model.channelActive || !appliedProfile)
                Text("Fresh URL tests only. A failing priority falls back immediately; returning to a higher priority needs consecutive healthy rounds. Manual selections are preserved. Automatic rounds run in the VPN extension, including while the app is backgrounded.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(model.store.selectedProfile == nil || busy)

            Section("Learned routes") {
                if runtime.learned.isEmpty { Text("No learned routes").foregroundStyle(.secondary) }
                ForEach(runtime.learned, id: \.self) { domain in
                    Text(domain).swipeActions {
                        Button("Remove", role: .destructive) {
                            Task { await perform { try await model.tunnel.removeLearnedDomain(domain) } }
                        }.disabled(!model.channelActive || !appliedProfile || busy)
                    }
                }
                Text(runtime.status).font(.footnote).foregroundStyle(.secondary)
                Text("Learned domains stay local to this profile. Source DIRECT and REJECT rules keep priority.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Recent checks") {
                if runtimeUnavailable { Text("Experiment history is unavailable.") }
                else if runtime.history.isEmpty { Text("No origin checks yet").foregroundStyle(.secondary) }
                if !recentFailures.isEmpty {
                    Button {
                        selectedFailures = Set(recentFailures.map(\.domain))
                        showFailurePicker = true
                    } label: {
                        Label("Add recent failures to Config", systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("AddRecentFailures")
                }
                ForEach(Array(runtime.history.suffix(10).reversed())) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.domain)
                        Text(result.detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text("Checks compare the origin through direct and proxy exits. A new route is saved only after it passes another check. Results stay on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("Apply Experiment & configuration") { confirmApply = true }
                    .disabled(model.store.generating || (!model.store.canConnect && !model.store.canGenerate) || busy)
                if SettingsOverrides.experimentProxy(in: model.store.content) == nil {
                    Text("Add nodes or subscriptions and Generate in Config to enable Experiment.").font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.primary) }
                if let action = model.store.lastAction { Text(action).font(.footnote).foregroundStyle(.secondary) }
                if busy { ProgressView() }
            }
        }
        .navigationTitle("Automatic learning")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(model.store.applying ? "Applying…" : "Apply") { confirmApply = true }
                    .disabled(model.store.generating || (!model.store.canConnect && !model.store.canGenerate) || busy)
                    .accessibilityIdentifier("LearningApply")
            }
        }
        .sakamotoInspectTag("ExperimentView")
        .onAppear { loadSettings() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            model.activate()
            while !Task.isCancelled {
                readRuntime()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .sheet(isPresented: $showFailurePicker, onDismiss: { selectedFailures = [] }) {
            NavigationStack {
                List {
                    Section {
                        ForEach(recentFailures, id: \.domain) { failure in
                            Button {
                                if selectedFailures.contains(failure.domain) { selectedFailures.remove(failure.domain) }
                                else { selectedFailures.insert(failure.domain) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selectedFailures.contains(failure.domain) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedFailures.contains(failure.domain) ? Color.accentColor : Color.secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(failure.domain).foregroundStyle(.primary)
                                        Text(failure.detail).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    } footer: {
                        Text("Selected domains become exact proxy rules in this profile. The running tunnel changes only after Apply.")
                    }
                }
                .navigationTitle("Choose failed domains")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showFailurePicker = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add \(selectedFailures.count)") {
                            guard profileID == model.store.selectedProfileID else { return }
                            readRuntime()
                            guard !runtimeUnavailable, !selectedFailures.isEmpty,
                                  selectedFailures.isSubset(of: Set(recentFailures.map(\.domain))) else { return }
                            do {
                                try model.store.addProxyPolicyRules(Array(selectedFailures))
                                error = nil
                                showFailurePicker = false
                            } catch { self.error = TunnelDiagnostics.sanitized(error.localizedDescription) }
                        }.disabled(selectedFailures.isEmpty)
                    }
                }
            }
        }
        .confirmationDialog("Enable automatic learning?", isPresented: $confirmAuto, titleVisibility: .visible) {
            Button("Enable Auto") { update { $0.mode = .auto } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Correlated direct failures can add local proxy routes while this VPN profile runs. No HTTPS content interception. You can review and remove learned routes here.") }
        .confirmationDialog("Apply selected configuration?", isPresented: $confirmApply, titleVisibility: .visible) {
            Button("Apply") { Task { await perform { await model.store.regenerateAndApply(tunnel: model.tunnel) } } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Reloading may interrupt active connections. It also activates these Experiment settings in the VPN extension.") }
    }
    private var appliedProfile: Bool { model.store.selectedProfile?.pendingApply == false && model.store.selectedProfile?.sourcesChanged == false }
    private var recentFailures: [ExperimentLearningResult] {
        var seen = Set<String>()
        return runtime.history.suffix(20).reversed().filter { result in
            guard result.direct?.reachable == false else { return false }
            return seen.insert(result.domain).inserted
        }
    }
    private var learningModeTitle: String {
        switch settings.mode {
        case .auto: return "Automatic learning enabled"
        case .on: return "Proxy policy enabled"
        case .off: return "Learning is off"
        }
    }
    private var learningStateText: String {
        switch settings.mode {
        case .auto: return "iOS watches new direct failures, checks the origin through the protected tunnel, and only then adds a local route."
        case .on: return "Unmatched traffic uses the configured proxy. No domains are learned automatically."
        case .off: return "Turn on Auto to let the running VPN verify correlated failures and learn routes locally."
        }
    }
    private func loadSettings() { settings = model.store.experimentSettings; readRuntime() }
    private func update(_ edit: (inout ExperimentSettings) -> Void) {
        guard profileID == model.store.selectedProfileID else { return }
        var next = settings; edit(&next)
        do { try model.store.saveExperimentSettings(next); settings = next; error = nil }
        catch { self.error = TunnelDiagnostics.sanitized(error.localizedDescription) }
    }
    private func readRuntime() {
        guard let profileID, profileID == model.store.selectedProfileID else { return }
        do {
            runtime = try runtimeCache.read(profileID: profileID, root: AppPaths.sharedDirectory())
            runtimeUnavailable = false
        } catch {
            runtime = ExperimentRuntimeState()
            runtimeUnavailable = true
            selectedFailures.removeAll()
            showFailurePicker = false
        }
    }
    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy, profileID == model.store.selectedProfileID else { return }; busy = true; defer { busy = false; readRuntime() }
        do { try await action(); error = nil } catch { self.error = TunnelDiagnostics.sanitized(error.localizedDescription) }
    }
}
