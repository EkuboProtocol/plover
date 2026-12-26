import Foundation
import WalletKit

// The test never queries an actual wallet's item. All account identifiers are
// derived from a random, non-existent vault. No interactive prompt is required.
@main struct KeychainChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = Vault(root: root)
        let item = WalletKeychain(vault: vault, chain: .stage, name: "Example")
        let other = WalletKeychain(vault: vault, chain: .main, name: "Example")
        let second = WalletKeychain(vault: vault, chain: .stage, name: "Other")
        let sample = " x " + UUID().uuidString + " e\u{301} "
        guard await !item.containsPassword() else { throw WalletKeychain.Failure.unavailable }
        try await item.remember(sample)
        do {
            guard await item.containsPassword(), await !other.containsPassword(),
                  await !second.containsPassword() else { throw WalletKeychain.Failure.unavailable }
            do {
                _ = try await item.password { throw CancellationError() }
                throw WalletKeychain.Failure.unavailable
            } catch is CancellationError {}
            let value = try await item.password { /* simulated successful authentication */ }
            guard value.utf8.elementsEqual(sample.utf8) else { throw WalletKeychain.Failure.unavailable }
            try await item.forget()
            guard await !item.containsPassword() else { throw WalletKeychain.Failure.unavailable }
            print("OK   Local Keychain round trip, cancelled gate, isolation and removal (simulated authentication)")
        } catch {
            try await item.forget()
            throw error
        }
    }
}
