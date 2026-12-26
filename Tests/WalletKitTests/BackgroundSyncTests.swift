import Foundation
import WalletKit

enum BackgroundSyncTests {
    static func run() async throws {
        let files = FileManager.default
        let base = URL(fileURLWithPath: files.currentDirectoryPath)
        let vault = Vault(root: base.appendingPathComponent(".build/background-\(UUID())"))
        defer { try? files.removeItem(at: vault.root) }
        let directory = vault.folder(.stage)
        let runtime = base.appendingPathComponent(".cache/runtime/bin")
        let engine = Backend(binaries: runtime, vault: vault)
        let reopened = Backend(binaries: runtime, vault: vault)
        let password = UUID().uuidString
        let name = "Disposable"
        do {
            let client = try await engine.start(chain: .stage, route: .offline)
            try await client.createWallet(name: name, password: password)
            let address = try await client.accounts()[0].baseAddress
            let viewKey = try await client.viewKey()

            let sidecar = directory.appendingPathComponent(name + ".background.keys")
            try files.createSymbolicLink(at: sidecar, withDestinationURL: directory.appendingPathComponent("Missing"))
            do {
                try await client.setupBackgroundSync(name: name, directory: directory, password: password)
                throw CheckFailure(errorDescription: "Existing background file accepted")
            } catch EngineError.files { }
            try files.removeItem(at: sidecar)

            try await client.setupBackgroundSync(name: name, directory: directory, password: password)
            try await client.setupBackgroundSync(name: name, directory: directory, password: password)
            let height = try await client.height()
            try await client.startBackgroundSync()
            try await client.autoRefresh(false)
            try require(try await client.height() == height, "Locked height unavailable")
            try await client.store()
            try await denied { _ = try await client.seed() }
            try await denied { _ = try await client.viewKey() }
            try await denied { _ = try await client.spendKey() }
            try await denied { _ = try await client.sign(message: "locked") }
            try await denied { _ = try await client.accounts() }
            try await denied {
                _ = try await client.prepareTransfer(account: 0, destinations: [.init(address: address, amount: 1)])
            }
            do {
                try await client.stopBackgroundSync(password: "incorrect")
                throw CheckFailure(errorDescription: "Wrong password unlocked background wallet")
            } catch WalletRPCError.server(-22) { }
            try await denied { _ = try await client.spendKey() }
            try require(try await client.height() == height, "Wrong password interrupted background access")
            try await client.stopBackgroundSync(password: password)
            try await checkSigning(client, address: address)
            try await client.startBackgroundSync()
            try await client.stop()
            await engine.stop()

            let normal = try await reopened.start(chain: .stage, route: .offline)
            try await normal.openWallet(name: name, password: password)
            try await checkSigning(normal, address: address)
            let paths = try files.contentsOfDirectory(atPath: directory.path)
            try require(!paths.contains { $0.contains(".background") }, "Created a separate view wallet")
            try await normal.closeWallet()
            try await normal.restoreKeys(name: "View", password: password, address: address, viewKey: viewKey, height: 1)
            do {
                try await normal.setupBackgroundSync(name: "View", directory: directory, password: password)
                throw CheckFailure(errorDescription: "View-only wallet accepted background mode")
            } catch WalletRPCError.server(-29) { }
            await reopened.stop()
        } catch {
            await engine.stop()
            await reopened.stop()
            throw error
        }
    }

    private static func denied(_ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            throw CheckFailure(errorDescription: "Sensitive operation accepted during background sync")
        } catch WalletRPCError.backgroundLocked { }
    }

    private static func checkSigning(_ client: WalletRPC, address: String) async throws {
        let signature = try await client.sign(message: "unlocked")
        try require(try await client.verify(message: "unlocked", address: address, signature: signature),
                    "Wallet did not recover its original signing authority")
    }
}
