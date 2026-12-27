import Foundation
import WalletKit

/// Spend only freshly generated fakechain outputs between public fixtures.
/// No CLI or environment override can select a wallet folder or node.
enum Regtest {
    static func run() async throws {
        let files = FileManager.default
        let base = URL(fileURLWithPath: files.currentDirectoryPath)
        let root = base.appendingPathComponent(".build/regtest-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        let daemon = FakeChain(directory: root)
        try daemon.launch(binary: base.appendingPathComponent(".cache/testdaemon/monerod"))
        do {
            try await run(daemon, base: base, root: root)
        } catch {
            try daemon.stop()
            throw error
        }
        try daemon.stop()
    }

    private static func run(_ daemon: FakeChain, base: URL, root: URL) async throws {
        try await daemon.waitUntilReady()

        let runtime = base.appendingPathComponent(".cache/runtime/bin")
        try daemon.prepareRuntime(from: runtime)
        let vault = Vault(root: root.appendingPathComponent("Wallets"))
        let wallet = Backend(binaries: root, vault: vault)
        let cold = Backend(binaries: runtime, vault: Vault(root: root.appendingPathComponent("Offline")))
        do {
            // Regtest uses mainnet address prefixes and a separate local chain.
            // The debug-only seam restricts Backend's outbound socket to this loopback port.
            let client = try await wallet.startLoopbackTest(chain: .main, port: daemon.port)
            let offline = try await cold.start(chain: .main, route: .offline)
            try await exercise(client, offline, daemon)
            await cold.stop()
            await wallet.stop()
        } catch {
            await cold.stop()
            await wallet.stop()
            throw error
        }
    }

    private static func exercise(_ client: WalletRPC, _ offline: WalletRPC, _ node: FakeChain) async throws {
        let seed = try Polyseed.recover(PolyseedTests.english).mnemonic
        let password = UUID().uuidString
        try await client.restoreWallet(name: "Recipient", password: password, seed: seed,
                                       height: 0, offset: "offset")
        let recipient = "49JiYcZ4EcWBJehj7DctAb4xGWnePHWPAN5EsnpKSFAfYDH4G8ou7nBKeSR6GwfesRARmtyCg4m41Vs7hUQ7Me7y212Buk2"
        try require(try await client.accounts().first?.baseAddress == recipient, "Polyseed offset mismatch.")
        let invoice = try await client.createAddress(account: 0, label: "Invoice")
        try await client.closeWallet()
        try await client.restoreWallet(name: "Sender", password: password, seed: seed, height: 0)
        let sender = "47AjPj7DVPQVGGXJXbbTMZWcKQDejGHYZChVkeujy8qPLjKkgdsxge4DzvkRMgU4sDUigGLuBN9stKBMowhuXH2HJHWAuRf"
        try require(try await client.accounts().first?.baseAddress == sender, "Polyseed recovery mismatch.")

        // Mature enough coinbase outputs to spend with the normal ring size.
        try node.generate(90, to: sender)
        try await client.refresh()
        try require(try await client.balance(account: 0).unlockedBalance > XMR.scale, "No unlocked test funds.")
        for _ in 0..<20 where client.reportedNodeHeight == nil { try await Task.sleep(for: .milliseconds(50)) }
        try require(client.reportedNodeHeight == 91 && offline.reportedNodeHeight == nil,
                    "The scan did not report the fake chain’s node height.")
        print("OK   Existing block response exposed height 91, offline wallet has no node head")
        let coins = try await client.outputs(account: 0)
        guard let coin = coins.first(where: { $0.unlocked && !$0.spent }) else {
            throw CheckFailure(errorDescription: "Expected an unlocked output.")
        }
        try await client.setFrozen(true, keyImage: coin.keyImage)
        let frozen = try await client.outputs(account: 0)
        try require(frozen.contains { $0.keyImage == coin.keyImage && $0.frozen }, "Output did not freeze.")
        try await client.setFrozen(false, keyImage: coin.keyImage)

        let payment = WalletDestination(address: invoice.address, amount: XMR.scale + 1)
        let preview = try await client.prepareTransfer(account: 0, destinations: [payment], subtractFee: true)
        try require(preview.amount + preview.fee == payment.amount, "Net payment plus fee is incorrect.")
        let draft = try await client.prepareTransfer(account: 0, destinations: [payment], indices: [0])
        try require(draft.amount == payment.amount && draft.fee > 0, "Payment preview mismatch.")
        try node.checkPool(0)
        let id = try await client.relay(draft)
        try node.checkPool(1)
        do {
            try await client.relay(draft)
            throw CheckFailure(errorDescription: "Accepted a reused payment draft.")
        } catch WalletRPCError.invalidDraft {}
        try await client.setNote(txid: id, note: "Regtest")
        try node.generate(11, to: sender)
        try node.checkPool(0)
        try await client.refresh()
        let history = try await client.transfers(account: 0)
        try require(history.contains {
            $0.txid == id && $0.note == "Regtest" && $0.fee == draft.fee &&
            $0.type == "out" && $0.confirmations >= 10
        }, "Confirmed payment not found in history.")
        let proof = try await client.getTxProof(txid: id, address: invoice.address, message: "Receipt")
        let spend = try await client.getSpendProof(txid: id)
        try await client.closeWallet()

        try await client.openWallet(name: "Recipient", password: password)
        try await client.refresh()
        let received = try await client.balance(account: 0)
        try require(received.unlockedBalance == payment.amount, "Recipient amount mismatch.")
        let details = try await client.transfer(txid: id, account: 0)
        try require(details.contains { $0.addressIndex == invoice.addressIndex && $0.amount == payment.amount },
                    "Incorrect destination subaddress.")
        let result = try await client.checkTxProof(txid: id, address: invoice.address,
                                                   message: "Receipt", signature: proof)
        try require(result.good && result.received == payment.amount && !result.inPool, "Invalid payment proof.")
        try require(try await client.checkSpendProof(txid: id, signature: spend), "Invalid spend proof.")
        try await client.closeWallet()
    }
}
