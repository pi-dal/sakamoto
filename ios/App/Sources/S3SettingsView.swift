import SwiftUI
import SakamotoKit

struct S3SettingsView: View {
    @ObservedObject var model: S3SyncModel
    @State private var confirmEnable = false
    @State private var showCredentials = false
    @State private var resolveSyncConflict = false
    @State private var draft = S3SyncCredentials()

    var body: some View {
        Form {
            Section {
                Toggle("Enable source sync", isOn: Binding(
                    get: { model.settings.enabled },
                    set: { enabled in
                        if enabled { confirmEnable = true } else { model.settings.enabled = false }
                    }
                ))
                TextField("HTTPS endpoint", text: $model.settings.endpoint)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Region", text: $model.settings.region)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Bucket", text: $model.settings.bucket)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Path prefix", text: $model.settings.prefix)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Share rule conf via S3", isOn: Binding(
                    get: { model.settings.confIncluded },
                    set: { model.settings.includeConf = $0 ? nil : false }
                ))
                Button("Save settings") { model.saveSettings() }
                    .disabled(model.syncing)
            } header: { Text("Sync sources") } footer: {
                if model.isActiveConfURLManaged {
                    Text("Only configuration sources sync. Your active HTTPS rule URL stays managed by the URL importer on this device. Downloaded changes require Apply & Reconnect.")
                } else {
                    Text("Only configuration sources sync. Turn off rule conf sharing to keep a platform-specific .conf on this device. Downloaded changes require Apply & Reconnect.")
                }
            }
            Section {
                Button("Edit credentials…") {
                    guard let saved = model.beginCredentialEdit() else { return }
                    draft = saved
                    showCredentials = true
                }
                .disabled(model.syncing)
            } header: { Text("Credentials") } footer: {
                Text("Credentials are encrypted in Keychain, never uploaded with sources and masked until you choose to edit them.")
            }
            Section("Actions") {
                Button {
                    model.syncNow()
                } label: {
                    HStack {
                        Text("Sync now")
                        if model.syncing { Spacer(); ProgressView() }
                    }
                }
                .disabled(model.syncing || !model.settings.enabled)
                if !model.conflictNames.isEmpty {
                    Text("Conflict — not overwritten: " + model.conflictNames.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.primary)
                    Button("Resolve conflicting files…") { resolveSyncConflict = true }
                        .disabled(model.syncing || !model.settings.enabled || model.conflictSnapshot == nil)
                        .accessibilityIdentifier("S3ResolveConflictsButton")
                }
                Text(model.notice)
                    .font(.footnote)
                    .foregroundStyle(model.hasConflict ? Color.primary : Color.secondary)
            }
        }
        .navigationTitle("S3 Sync")
        .confirmationDialog("Enable cloud source sync?", isPresented: $confirmEnable, titleVisibility: .visible) {
            Button("Enable") { model.settings.enabled = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Node links, subscription URLs and imported configuration may contain access tokens or private mappings. They will be sent to the configured object storage. Generated configs, keys and logs remain local.")
        }
        .sheet(isPresented: $showCredentials, onDismiss: clearDrafts) {
            NavigationStack {
                Form {
                    SecureField("Access key", text: $draft.accessKey)
                    SecureField("Secret key", text: $draft.secretKey)
                    SecureField("Session token (optional)", text: $draft.sessionToken)
                    if model.notice.hasPrefix("Could not save") { Text(model.notice) }
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .navigationTitle("Credentials")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showCredentials = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            if model.saveSettings(credentials: draft) { showCredentials = false }
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $resolveSyncConflict) {
            if let snapshot = model.conflictSnapshot {
                SyncConflictResolverView(
                    snapshot: snapshot,
                    allowDeletion: true,
                    isSyncing: model.syncing,
                    hasActiveConflict: model.hasConflict,
                    statusMessage: model.notice,
                    validateFile: { name, content in model.validateEditedFile(name: name, content: content) },
                    validatePlan: { plan in model.validateResolutionPlan(plan) },
                    onApply: { plan in model.resolveConflict(plan) }
                )
            }
        }
    }

    private func clearDrafts() {
        model.endCredentialEdit()
        draft = S3SyncCredentials()
    }
}
