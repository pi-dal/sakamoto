import Foundation

/// Shared atomic nodes.txt import. Parsing errors never contain source links.
public enum NodeFileImport {
    /// The source identity stays stable when credentials, port, transport options
    /// or the remark change. Protocol remains part of the identity so different
    /// node types can intentionally use the same server address.
    public static func identityKey(_ node: StagedNode) -> String {
        let server = node.server.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        return node.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() + "|" + server
    }

    public static func parse(_ data: Data, allowEmpty: Bool = false, validate: (String) throws -> StagedNode) throws -> [StagedNode] {
        guard data.count <= ICloudSyncLimits.maxSourceBytes else { throw Failure("Node file exceeds the 32 MiB limit") }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure("Node file must be UTF-8 text") }
        let textWithoutBOM = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var nodes: [StagedNode] = []
        var positions: [String: Int] = [:]
        let lines = textWithoutBOM.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            let link = line.trimmingCharacters(in: .whitespaces)
            guard !link.isEmpty, !link.hasPrefix("#") else { continue }
            do {
                let node = try validate(link)
                let key = identityKey(node)
                if let position = positions[key] {
                    nodes[position] = node
                } else {
                    positions[key] = nodes.count
                    nodes.append(node)
                }
            }
            catch { throw Failure("Invalid node at line \(index + 1). No nodes were imported.") }
        }
        guard allowEmpty || !nodes.isEmpty else { throw Failure("No node links found in the file") }
        return nodes
    }

    /// Manual imports add new nodes and replace changed links for an existing
    /// source identity. Existing IDs and timestamps survive replacements so
    /// local profile references remain attached to the same source node.
    public static func merging(_ nodes: [StagedNode], into book: NodesSourcesBook) -> NodesSourcesBook {
        var next = book
        var positions: [String: Int] = [:]
        var compacted: [StagedNode] = []
        for node in book.nodes {
            let key = identityKey(node)
            if let position = positions[key] {
                compacted[position] = node
            } else {
                positions[key] = compacted.count
                compacted.append(node)
            }
        }
        for var node in nodes {
            let key = identityKey(node)
            if let position = positions[key] {
                node.id = compacted[position].id
                node.addedAt = compacted[position].addedAt
                compacted[position] = node
            } else {
                positions[key] = compacted.count
                compacted.append(node)
            }
        }
        next.nodes = compacted
        return next
    }

    public struct Failure: LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}
