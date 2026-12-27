import CryptoKit
import Foundation
import Security
import WalletKit

/// Use the Mac login keychain with its default code-signing ACL. Plover is
/// distributed outside the App Store without a Keychain access-group profile.
struct WalletKeychain: Sendable, Hashable {
    enum Kind: Sendable, Equatable { case saved, generated }

    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "Plover couldn’t access this Mac’s Keychain. Check Keychain Access and try again."
        }
    }

    private static let insertion = NSLock()
    private let account: String

    static func generatePassword() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes {
            var bytes = Data($0)
            defer { bytes.resetBytes(in: bytes.indices) }
            return bytes.base64EncodedString()
        }
    }

    init(vault: Vault, chain: Chain, name: String) {
        // Avoid putting human-readable wallet names into Keychain metadata.
        // Name hashes aren't secret. Include the network and vault for isolation.
        let path = vault.folder(chain).appendingPathComponent(name).standardizedFileURL.path
        account = Data(SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))).base64EncodedString()
    }

    private func query(_ kind: Kind) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: kind == .saved ? "com.moodysalem.Plover.unlock.v1" : "com.moodysalem.Plover.generated.v1",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: false]
    }

    // SecItem calls block. Run these nonisolated async methods off the UI actor.
    private func status(_ kind: Kind) -> OSStatus {
        var request = query(kind)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(request as CFDictionary, nil)
    }

    func kind() async -> Kind? {
        switch status(.generated) {
        case errSecSuccess: return .generated
        case errSecItemNotFound: return status(.saved) == errSecSuccess ? .saved : nil
        default: return nil
        }
    }

    func remember(_ verifiedPassword: String, kind: Kind = .saved) async throws {
        try Task.checkCancellation()
        guard !verifiedPassword.isEmpty, !verifiedPassword.contains("\0") else { throw Failure.unavailable }
        // A generated password must never shadow an existing saved one, or
        // vice versa. SecItemAdd itself rejects duplicates of the same kind.
        try Self.insertion.withLock {
            guard status(kind == .saved ? .generated : .saved) == errSecItemNotFound else { throw Failure.unavailable }
            try Task.checkCancellation()
            var bytes = Data(verifiedPassword.utf8)
            defer { bytes.resetBytes(in: bytes.indices) }
            var item = query(kind)
            item[kSecAttrLabel as String] = "Plover wallet password"
            item[kSecValueData as String] = bytes
            // macOS can write to a default keychain excluded from its search
            // list. Do not publish a wallet that we cannot find a password for.
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
            guard status(kind) == errSecSuccess else {
                _ = SecItemDelete(query(kind) as CFDictionary)
                throw Failure.unavailable
            }
        }
    }

    func password(kind: Kind = .saved, after authenticating: () async throws -> Void) async throws -> String {
        try Task.checkCancellation()
        try await authenticating()
        try Task.checkCancellation()
        var request = query(kind)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              var bytes = result as? Data else { throw Failure.unavailable }
        result = nil
        defer { bytes.resetBytes(in: bytes.indices) }
        try Task.checkCancellation()
        guard let value = String(data: bytes, encoding: .utf8), !value.isEmpty, !value.contains("\0") else {
            throw Failure.unavailable
        }
        return value
    }

    func forget(kind: Kind = .saved) async throws {
        try Task.checkCancellation()
        let status = SecItemDelete(query(kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }

    // Rollback helper for uncommitted enrollment items. Never bail out on
    // Task cancellation so a cancelled enrollment cannot orphan a credential.
    @discardableResult
    func deleteUncommitted(kind: Kind = .generated) -> OSStatus {
        Self.insertion.withLock {
            SecItemDelete(query(kind) as CFDictionary)
        }
    }
}
