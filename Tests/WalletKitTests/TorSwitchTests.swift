import Foundation
import WalletKit

/// Run the real Monero engine behind one loopback fixture. The fixture
/// answers status probes but never connects to the network or reads blocks.
enum TorSwitchTests {
    static func run() async throws {
        try await run(watchOnly: false)
        try await run(watchOnly: true)
    }

    private static func run(watchOnly: Bool) async throws {
        let files = FileManager.default
        let base = URL(fileURLWithPath: files.currentDirectoryPath)
        let root = base.appendingPathComponent(".build/switch-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        for name in ["guardian", "monero-wallet-rpc"] {
            try files.createSymbolicLink(at: root.appendingPathComponent(name),
                                         withDestinationURL: base.appendingPathComponent(".cache/runtime/bin/" + name))
        }
        let fixture = root.appendingPathComponent("tor")
        try files.copyItem(at: base.appendingPathComponent("Tests/TorSwitchProxy.py"), to: fixture)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        // Keep the tor executable distinct from the Tor data directory on APFS.
        let vault = Vault(root: root.appendingPathComponent("Vault"))
        let engine = Backend(binaries: root, vault: vault)
        do {
            try await exercise(engine, vault: vault, watchOnly: watchOnly)
        } catch {
            await engine.stop()
            throw error
        }
        await engine.stop()
    }

    private static func exercise(_ engine: Backend, vault: Vault, watchOnly: Bool) async throws {
        let directory = vault.root.appendingPathComponent("Tor")
        let password = UUID().uuidString
        let initial = Chain.stage.preferredOnion
        let wallet = try await engine.start(chain: .stage, route: .tor(initial))
        try await wallet.createWallet(name: "Disposable", password: password)
        let address = try await wallet.accounts()[0].baseAddress
        if watchOnly {
            let view = try await wallet.viewKey()
            try await wallet.closeWallet()
            try await wallet.restoreKeys(name: "Watch", password: password, address: address, viewKey: view, height: 1)
        } else {
            try await wallet.setupBackgroundSync(name: "Disposable", directory: vault.folder(.stage), password: password)
        }
        let attempts = directory.appendingPathComponent("attempts")
        func checkEndpoint(_ expected: String) async throws {
            try Data().write(to: attempts)
            do { _ = try await wallet.refresh() }
            catch WalletRPCError.server { } // The fixture intentionally declines the SOCKS connection.
            let requests = try String(contentsOf: attempts, encoding: .utf8).split(separator: "\n")
            try require(!requests.isEmpty && requests.allSatisfy { $0 == expected },
                        "Monero did not request the selected onion from the original proxy")
        }
        try await checkEndpoint(initial)
        let marker = directory.appendingPathComponent("probing")
        func select() async throws -> Backend.TorChoice {
            try Data().write(to: marker)
            defer { try? FileManager.default.removeItem(at: marker) }
            return try await engine.selectReplacement()
        }
        let choice = try await select()
        try require(choice.node != initial && Chain.stage.onions.contains(choice.node), "Unexpected replacement")
        try require(await engine.selectedOnion == initial, "Probes alone switched the active node")
        try await engine.switchTorNode(choice)
        try require(await engine.selectedOnion == choice.node, "Replacement was not recorded")
        try require(wallet.reportedNodeHeight == nil && wallet.lastBatchActivity == nil && !wallet.awaitingBatch,
                    "Stale node metrics survived the switch")
        do {
            try await engine.switchTorNode(choice)
            throw CheckFailure(errorDescription: "Accepted a stale choice twice")
        } catch EngineError.route { }
        try await checkEndpoint(choice.node)
        let stale = try await select()
        try await wallet.startBackgroundSync(watchWallet: watchOnly ? "Watch" : nil)
        do {
            _ = try await engine.selectReplacement()
            throw CheckFailure(errorDescription: "Probed from a locked wallet")
        } catch EngineError.route { }
        if watchOnly {
            try await wallet.resumeWatchWallet(name: "Watch", password: password)
        } else {
            try await wallet.stopBackgroundSync(password: password)
            let signature = try await wallet.sign(message: "after switch")
            try require(try await wallet.verify(message: "after switch", address: address, signature: signature),
                        "Wrong wallet signing authority after switching the node")
        }
        do {
            try await engine.switchTorNode(stale)
            throw CheckFailure(errorDescription: "Choice survived lock and unlock")
        } catch EngineError.route { }
        try await checkEndpoint(choice.node)
    }
}
