import Foundation
import WalletKit

// The test never queries an actual wallet's item. All account identifiers are
// derived from a random, non-existent vault. No interactive prompt is required.
@main struct KeychainChecks {
    private enum Failure: Error { case unexpectedAccess, wrongItem, invalidPassword }

    private static func expectUnavailable(_ action: () async throws -> Void) async throws {
        do {
            try await action()
            throw Failure.unexpectedAccess
        } catch WalletKeychain.Failure.unavailable {}
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = Vault(root: root)
        let item = WalletKeychain(vault: vault, chain: .stage, name: "Example")
        let other = WalletKeychain(vault: vault, chain: .main, name: "Example")
        let second = WalletKeychain(vault: vault, chain: .stage, name: "Other")
        let separate = WalletKeychain(vault: Vault(root: root.appendingPathComponent("Subfolder")),
                                      chain: .stage, name: "Example")
        let sample = " x " + UUID().uuidString + " e\u{301} "
        let generated = WalletKeychain.generatePassword()
        guard let bytes = Data(base64Encoded: generated), bytes.count == 32,
              generated != WalletKeychain.generatePassword() else { throw Failure.invalidPassword }
        guard await item.kind() == nil else { throw Failure.wrongItem }
        do {
            try await expectUnavailable { try await item.remember("") }
            try await expectUnavailable { try await item.remember("a\0b", kind: .generated) }
            for kind in [WalletKeychain.Kind.saved, .generated] {
                let wrong: WalletKeychain.Kind = kind == .saved ? .generated : .saved
                let expected = kind == .saved ? sample : generated
                if kind == .saved { try await item.remember(expected) }
                else { try await item.remember(expected, kind: kind) }
                guard await item.kind() == kind, await other.kind() == nil,
                      await second.kind() == nil, await separate.kind() == nil else { throw Failure.wrongItem }
                try await expectUnavailable { try await item.remember("overwrite", kind: kind) }
                try await expectUnavailable { try await item.remember("shadow", kind: wrong) }
                try await expectUnavailable { _ = try await item.password(kind: wrong) {} }
                try await item.forget(kind: wrong)
                do {
                    _ = try await item.password(kind: kind) { throw CancellationError() }
                    throw Failure.unexpectedAccess
                } catch is CancellationError {}
                let value = try await item.password(kind: kind) { /* simulated authentication */ }
                guard value.utf8.elementsEqual(expected.utf8) else { throw Failure.invalidPassword }
                if kind == .saved {
                    guard try await item.password(after: {}) == expected else { throw Failure.invalidPassword }
                    try await item.forget()
                } else {
                    try await item.forget(kind: kind)
                }
                guard await item.kind() == nil else { throw Failure.wrongItem }
            }
            // Uncommitted rollback must remove a generated item even when
            // executed from a cancelled task, without touching a saved item.
            try await item.remember(generated, kind: .generated)
            guard await item.kind() == .generated else { throw Failure.wrongItem }
            let rollback = Task {
                try? await Task.sleep(for: .seconds(10))
                guard Task.isCancelled else { throw Failure.unexpectedAccess }
                _ = item.deleteUncommitted(kind: .generated)
            }
            rollback.cancel()
            try await rollback.value
            guard await item.kind() == nil else { throw Failure.wrongItem }
            try await item.remember(sample, kind: .saved)
            _ = item.deleteUncommitted(kind: .generated)
            guard await item.kind() == .saved else { throw Failure.wrongItem }
            try await item.forget(kind: .saved)
            guard await item.kind() == nil else { throw Failure.wrongItem }
            print("OK   Saved and generated Keychain passwords, collisions, cancellation and isolation (simulated authentication)")
        } catch {
            try? await item.forget()
            try? await item.forget(kind: .generated)
            throw error
        }
    }
}
