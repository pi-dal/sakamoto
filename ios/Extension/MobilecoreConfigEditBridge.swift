import Foundation
import Libbox
import SakamotoKit

/// Registers the shared Go `Mobilecore*` config/node/group editing handlers
/// into `SakamotoKit.ConfigEditBridge` for both the iOS App and the
/// PacketTunnel extension.
enum MobilecoreConfigEditBridge {
    private struct InspectedNodePayload: Decodable {
        let remark: String
        let server: String
        let port: Int
        let has_port: Bool
    }

    static func register() {
        ConfigEditBridge.register(
            ConfigEditBridge.Handlers(
                importedProxyChain: { configJSON in
                    var error: NSError?
                    let raw = MobilecoreImportedProxyChainJSON(configJSON, &error)
                    if let error { throw error }
                    guard !raw.isEmpty else { return nil }
                    return try JSONDecoder().decode(ProxyChainSettings.self, from: Data(raw.utf8))
                },
                unchainConfig: { configJSON in
                    var error: NSError?
                    let updated = MobilecoreUnchainConfigJSON(configJSON, &error)
                    if let error { throw error }
                    return updated
                },
                applyProxyChain: { configJSON, upstream, exit in
                    var error: NSError?
                    let updated = MobilecoreApplyProxyChainJSON(configJSON, upstream, exit, &error)
                    if let error { throw error }
                    return updated
                },
                inspectNodeLink: { raw in
                    var error: NSError?
                    let summaryJSON = MobilecoreInspectNodeLinkJSON(raw, &error)
                    if let error { throw error }
                    let decoded = try JSONDecoder().decode(InspectedNodePayload.self, from: Data(summaryJSON.utf8))
                    return NodeLinkEditing.Endpoint(
                        remark: decoded.remark,
                        server: decoded.server,
                        port: decoded.has_port ? decoded.port : nil
                    )
                },
                updateNodeLink: { raw, remark, server, port in
                    if let port, !(1...65535).contains(port) {
                        throw TunnelProfile.InvalidProfile("Port must be 1–65535.")
                    }
                    var error: NSError?
                    let updated = MobilecoreUpdateNodeLink(raw, remark, server, port ?? 0, &error)
                    if let error { throw error }
                    return updated
                },
                applyGroupSelection: { configJSON, groupTag, selectedTag in
                    var error: NSError?
                    let updated = MobilecoreApplyGroupSelectionJSON(configJSON, groupTag, selectedTag, &error)
                    if let error { throw error }
                    return updated
                }
            )
        )
    }
}
