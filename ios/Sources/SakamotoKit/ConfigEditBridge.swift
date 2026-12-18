import Foundation

/// Thread-safe bridge slot allowing host targets that link Libbox (`App` and
/// `PacketTunnel` extension) to back SakamotoKit config/node/group editors
/// with the shared Go `Mobilecore*` implementation while preserving a pure
/// Foundation `SakamotoKit` package for macOS `swift test`.
public enum ConfigEditBridge {
    public struct Handlers: Sendable {
        public var importedProxyChain: @Sendable (String) throws -> ProxyChainSettings?
        public var unchainConfig: @Sendable (String) throws -> String
        public var applyProxyChain: @Sendable (_ configJSON: String, _ upstream: String, _ exit: String) throws -> String
        public var inspectNodeLink: @Sendable (String) throws -> NodeLinkEditing.Endpoint
        public var updateNodeLink: @Sendable (_ raw: String, _ remark: String, _ server: String, _ port: Int?) throws -> String
        public var applyGroupSelection: @Sendable (_ configJSON: String, _ groupTag: String, _ selectedTag: String) throws -> String

        public init(
            importedProxyChain: @escaping @Sendable (String) throws -> ProxyChainSettings?,
            unchainConfig: @escaping @Sendable (String) throws -> String,
            applyProxyChain: @escaping @Sendable (_ configJSON: String, _ upstream: String, _ exit: String) throws -> String,
            inspectNodeLink: @escaping @Sendable (String) throws -> NodeLinkEditing.Endpoint,
            updateNodeLink: @escaping @Sendable (_ raw: String, _ remark: String, _ server: String, _ port: Int?) throws -> String,
            applyGroupSelection: @escaping @Sendable (_ configJSON: String, _ groupTag: String, _ selectedTag: String) throws -> String
        ) {
            self.importedProxyChain = importedProxyChain
            self.unchainConfig = unchainConfig
            self.applyProxyChain = applyProxyChain
            self.inspectNodeLink = inspectNodeLink
            self.updateNodeLink = updateNodeLink
            self.applyGroupSelection = applyGroupSelection
        }
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: Handlers?

        func current() -> Handlers? {
            lock.lock()
            defer { lock.unlock() }
            return handlers
        }

        func set(_ newValue: Handlers?) {
            lock.lock()
            handlers = newValue
            lock.unlock()
        }
    }

    private static let storage = Storage()

    public static var isRegistered: Bool {
        storage.current() != nil
    }

    static var current: Handlers? {
        storage.current()
    }

    public static func register(_ handlers: Handlers) {
        storage.set(handlers)
    }

    public static func reset() {
        storage.set(nil)
    }
}
