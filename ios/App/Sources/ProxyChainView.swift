import SwiftUI
import SakamotoKit

struct ProxyChainView: View {
    @ObservedObject var store: ConfigStore
    var body: some View {
        ProxyChainEditor(store: store, profileID: store.selectedProfileID)
            .id(store.selectedProfileID)
    }
}

private struct ProxyChainEditor: View {
    @ObservedObject var store: ConfigStore
    let profileID: String?
    @State private var settings = ProxyChainSettings()
    @State private var exitLink = ""
    @State private var notice: String?
    private static let nonUpstreamTypes: Set<String> = ["direct", "block", "dns"]

    var body: some View {
        let outbounds = (((try? JSONSerialization.jsonObject(with: Data(store.content.utf8))) as? [String: Any])?["outbounds"] as? [[String: Any]]) ?? []
        let upstreamTags = outbounds.compactMap { row -> String? in
            guard !Self.nonUpstreamTypes.contains(row["type"] as? String ?? ""), let tag = row["tag"] as? String, tag != settings.exit else { return nil }
            return tag
        }
        let exitTags = outbounds.filter { ProxyChainSettings.isChainable($0) }.compactMap { $0["tag"] as? String }
        Form {
            if upstreamTags.isEmpty {
                Section { Text("Add an upstream node or subscription in Config → Nodes & sources, then generate the configuration.").font(.footnote) }
            }
            Section {
                Toggle("Use proxy chain", isOn: $settings.enabled).accessibilityIdentifier("ChainEnabled")
                Picker("Upstream", selection: $settings.upstream) {
                    Text("Choose upstream").tag("")
                    ForEach(upstreamTags, id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("ChainUpstream")
                Picker("Exit node", selection: $settings.exit) {
                    Text("Choose exit").tag("")
                    ForEach(exitTags, id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("ChainExit")
                Text("Device → \(settings.upstream.isEmpty ? "upstream" : settings.upstream) → \(settings.exit.isEmpty ? "exit node" : settings.exit) → website")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Save chain") {
                    guard store.selectedProfileID == profileID else { return }
                    do { try store.saveProxyChain(settings); notice = "Saved. Apply changes in Config." }
                    catch { notice = error.localizedDescription }
                }.accessibilityIdentifier("ChainSave").disabled(store.generating || store.applying || store.content.isEmpty || (settings.enabled && settings.exit.isEmpty))
            } footer: { Text("PROXY rules and Global mode use this chain. DIRECT and REJECT rules keep their behavior. Saving does not interrupt the running VPN.") }
            Section("Add a chain exit") {
                TextField("Node share link", text: $exitLink)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button(store.generating ? "Generating…" : "Add exit & generate") {
                    Task { @MainActor in
                        guard store.selectedProfileID == profileID else { return }
                        do {
                            var link = exitLink
                            if var components = URLComponents(string: exitLink), ["socks", "socks5"].contains(components.scheme?.lowercased() ?? ""), components.user == nil {
                                components.user = ""
                                link = components.string ?? exitLink
                            }
                            let node = try ConfigModel.validateNode(link)
                            try await store.generateFromSources(adding: node)
                            exitLink = ""; notice = "Exit added. Choose it above and save the chain."
                        } catch { notice = TunnelDiagnostics.sanitized(error.localizedDescription) }
                    }
                }.disabled(!store.canGenerate || store.generating || store.applying || exitLink.isEmpty)
                if !store.canGenerate { Text("Add upstream source nodes before adding another exit. Existing imported exits can be selected above.").font(.footnote).foregroundStyle(.secondary) }
            }
            if let notice { Section { Text(notice).font(.footnote) } }
        }
        .navigationTitle("Proxy chain")
        .onAppear {
            settings = store.selectedProfile?.proxyChain ?? ProxyChainSettings.importedChain(in: store.content) ?? ProxyChainSettings()
            if !upstreamTags.contains(settings.upstream) { settings.upstream = upstreamTags.first ?? "" }
        }
    }
}
