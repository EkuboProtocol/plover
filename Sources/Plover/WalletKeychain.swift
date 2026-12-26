import CryptoKit
import Foundation
import Security
import WalletKit

/// Use the Mac login keychain with its default code-signing ACL. Plover is
/// distributed outside the App Store without a Keychain access-group profile.
/// Only a verified wallet password is eligible for this opt-in feature.
struct WalletKeychain: Sendable, Hashable {
    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "Plover couldn’t access the local Keychain. Use your wallet password and check Keychain Access."
        }
    }

    private let account: String

    init(vault: Vault, chain: Chain, name: String) {
        // Avoid putting human-readable wallet names into Keychain metadata.
        // Name hashes aren't secret. Include the network and vault for isolation.
        let path = vault.folder(chain).appendingPathComponent(name).standardizedFileURL.path
        account = Data(SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))).base64EncodedString()
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.moodysalem.Plover.unlock.v1",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: false]
    }

    // SecItem calls block. Run these nonisolated async methods off the UI actor.
    func containsPassword() async -> Bool {
        var request = query
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(request as CFDictionary, nil) == errSecSuccess
    }

    func remember(_ verifiedPassword: String) async throws {
        try Task.checkCancellation()
        guard !verifiedPassword.isEmpty, !verifiedPassword.contains("\0") else { throw Failure.unavailable }
        var bytes = Data(verifiedPassword.utf8)
        defer { bytes.resetBytes(in: bytes.indices) }
        var item = query
        item[kSecAttrLabel as String] = "Plover wallet password"
        item[kSecValueData as String] = bytes
        // Never overwrite another entry. Remove a stale password explicitly.
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
    }

    func password(after authenticating: () async throws -> Void) async throws -> String {
        try await authenticating()
        try Task.checkCancellation()
        var request = query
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

    func forget() async throws {
        try Task.checkCancellation()
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }
}
