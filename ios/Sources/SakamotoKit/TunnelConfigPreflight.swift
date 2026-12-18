import CryptoKit
import Foundation

/// Verifiable preflight validation digest for `LibboxCheckConfig`.
/// When the app validates the exact prepared configuration bytes before handing
/// them to the NetworkExtension, a live reload can skip rebuilding a duplicate
/// `BoxService` validation graph inside the 50 MB extension ceiling.
public enum TunnelConfigPreflight {
    /// Lowercase hex SHA-256 digest of `config`'s UTF-8 bytes.
    public static func sha256Hex(of config: String) -> String {
        SHA256.hash(data: Data(config.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns `true` only when an existing core service is running (`isLiveReload`)
    /// and `validatedSHA256` is non-empty and matches `sha256Hex(of: content)`.
    public static func canSkipInExtensionCheck(
        content: String,
        validatedSHA256: String?,
        isLiveReload: Bool
    ) -> Bool {
        guard isLiveReload, let validatedSHA256, !validatedSHA256.isEmpty else {
            return false
        }
        return validatedSHA256 == sha256Hex(of: content)
    }

    /// Convenience overload checking `options.validatedConfigSHA256`.
    public static func canSkipInExtensionCheck(
        content: String,
        options: TunnelStartOptions,
        isLiveReload: Bool
    ) -> Bool {
        canSkipInExtensionCheck(
            content: content,
            validatedSHA256: options.validatedConfigSHA256,
            isLiveReload: isLiveReload
        )
    }
}
