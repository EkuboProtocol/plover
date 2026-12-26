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
        let files = FileManager.default
        try await daemon.waitUntilReady()

        // Fakechain starts the latest fork at block 1. As in Monero's own
        // functional tests, allow this fork schedule only in the isolated
        // test fixture. No such option exists in the production backend.
        let runtime = base.appendingPathComponent(".cache/runtime/bin")
        try files.createSymbolicLink(at: root.appendingPathComponent("guardian"),
                                     withDestinationURL: runtime.appendingPathComponent("guardian"))
        try files.createSymbolicLink(at: root.appendingPathComponent("engine"),
                                     withDestinationURL: runtime.appendingPathComponent("monero-wallet-rpc"))
        let wrapper = root.appendingPathComponent("monero-wallet-rpc")
        try """
        #!/bin/sh
        exec "${0%/*}/engine" --allow-mismatched-daemon-version "$@"
        """.write(to: wrapper, atomically: false, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let vault = Vault(root: root.appendingPathComponent("Wallets"))
        let wallet = Backend(binaries: root, vault: vault)
        let cold = Backend(binaries: runtime, vault: Vault(root: root.appendingPathComponent("Offline")))
        do {
            // Regtest uses mainnet address prefixes and a separate local chain.
            // The only outbound socket allowed by Backend is this loopback port.
            let client = try await wallet.start(chain: .main, route: .local(daemon.port))
            let signer = try await cold.start(chain: .main, route: .offline)
            try await exercise(client, signer, daemon, directory: vault.folder(.main))
            await cold.stop()
            await wallet.stop()
        } catch {
            await cold.stop()
            await wallet.stop()
            throw error
        }
    }

    private final class FakeChain {
        let port = UInt16.random(in: 49152...65535)
        let directory: URL
        private let server = Process()

        init(directory: URL) { self.directory = directory }

        func launch(binary: URL) throws {
            try require(FileManager.default.isExecutableFile(atPath: binary.path),
                        "Run scripts/prepare-monero.sh --test-daemon first.")
            let profile = """
            (version 1)
            (allow default)
            (deny network*)
            (allow network-bind (local ip "localhost:\(port)"))
            (allow network-inbound (local ip "localhost:\(port)"))
            """
            server.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            server.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            server.currentDirectoryURL = directory
            server.arguments = [
                "-p", profile, binary.path, "--regtest", "--offline", "--fixed-difficulty", "1",
                "--disable-dns-checkpoints", "--check-updates", "disabled", "--no-zmq",
                "--max-concurrency", "2", "--data-dir", directory.path, "--non-interactive",
                "--rpc-bind-ip", "127.0.0.1", "--rpc-bind-port", String(port), "--rpc-ssl", "disabled",
                "--log-file", "/dev/null"
            ]
            server.standardInput = FileHandle.nullDevice
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            try server.run()
        }

        func stop() throws {
            if server.isRunning { server.terminate() }
            try waitForTestProcess(server, timeout: .seconds(10))
        }

        private func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
            try require(server.isRunning, "The isolated node stopped.")
            let rpc = Process()
            rpc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            rpc.environment = ["HOME": directory.path]
            rpc.arguments = ["-qfsS", "--noproxy", "*", "--max-time", "60", "--connect-timeout", "1",
                             "-H", "Content-Type: application/json", "--data-binary", "@-",
                             "http://127.0.0.1:\(port)/json_rpc"]
            let input = Pipe(), output = Pipe()
            rpc.standardInput = input
            rpc.standardOutput = output
            rpc.standardError = FileHandle.nullDevice
            let body = try JSONSerialization.data(withJSONObject:
                ["jsonrpc": "2.0", "id": "regtest", "method": method, "params": params])
            try rpc.run()
            try input.fileHandleForWriting.write(contentsOf: body)
            try input.fileHandleForWriting.close()
            let response = output.fileHandleForReading.readDataToEndOfFile()
            try waitForTestProcess(rpc)
            guard rpc.terminationStatus == 0,
                  let json = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  result["status"] as? String == "OK" else {
                throw CheckFailure(errorDescription: "Regtest RPC failed for \(method).")
            }
            return result
        }

        func waitUntilReady() async throws {
            for _ in 0..<100 {
                try require(server.isRunning, "The isolated node failed to launch.")
                if let info = try? call("get_info") {
                    try require(info["height"] as? Int == 1 && info["difficulty"] as? Int == 1,
                                "Regtest must start with a fresh chain at difficulty one.")
                    try checkPool(0)
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CheckFailure(errorDescription: "Regtest did not become ready.")
        }

        func checkPool(_ size: Int) throws {
            let info = try call("get_info")
            try require(info["offline"] as? Bool == true && info["nettype"] as? String == "fakechain" &&
                        info["outgoing_connections_count"] as? Int == 0 &&
                        info["incoming_connections_count"] as? Int == 0,
                        "Refusing to use a networked or non-regtest daemon.")
            try require(info["tx_pool_size"] as? Int == size, "Unexpected simulated transaction pool size.")
        }

        func generate(_ count: Int, to address: String) throws {
            let result = try call("generateblocks", ["amount_of_blocks": count, "wallet_address": address])
            try require((result["blocks"] as? [String])?.count == count, "Incomplete regtest generation.")
        }
    }

    private static func exercise(_ client: WalletRPC, _ signer: WalletRPC, _ node: FakeChain,
                                 directory: URL) async throws {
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
        try require(client.reportedNodeHeight == 91 && signer.reportedNodeHeight == nil,
                    "The scan did not report the fake chain’s node height.")
        print("OK   Existing block response exposed height 91, offline signer has no node head")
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
        try await backgroundScan(client, node, directory: directory, password: password, sender: sender,
                                 payment: payment, preview: preview)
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
        try await viewPayment(client, directory: directory, password: password, id: id,
                              index: invoice.addressIndex, payment: payment)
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
        try await offlineRoundTrip(client, signer: signer, node: node, password: password,
                                   recipient: recipient, sender: sender)
    }

    // The recipient hasn't scanned since the sender paid its subaddress.
    // Verify a real confirmed payment is visible before password recovery.
    private static func viewPayment(_ client: WalletRPC, directory: URL, password: String, id: String,
                                    index: UInt32, payment: WalletDestination) async throws {
        try await client.setupBackgroundSync(name: "Recipient", directory: directory, password: password)
        try await client.startBackgroundSync(allowViewing: true)
        try require(try await client.balance(account: 0).balance == 0, "Recipient was already refreshed")
        try await client.refresh()
        try require(try await client.balance(account: 0).balance == payment.amount,
                    "Background view missed the confirmed balance")
        try require(try await client.accounts().first?.balance == payment.amount,
                    "Background account summary missed the payment")
        let history = try await client.transfers(account: 0, includePool: false)
        try require(history.contains {
            $0.txid == id && $0.type == "in" && $0.addressIndex == index &&
            $0.amount == payment.amount && $0.confirmations >= 10
        }, "Background activity missed the confirmed subaddress payment")
        do {
            _ = try await client.prepareTransfer(account: 0, destinations: [payment])
            throw CheckFailure(errorDescription: "Background view prepared a funded transfer")
        } catch WalletRPCError.backgroundLocked { }
        try await client.stopBackgroundSync(password: password)
        print("OK   Background view showed a confirmed subaddress payment before unlock")
    }

    private static func backgroundScan(_ client: WalletRPC, _ node: FakeChain, directory: URL,
                                       password: String, sender: String, payment: WalletDestination,
                                       preview: WalletDraft) async throws {
        let startingBalance = try await client.balance(account: 0).balance
        let target = try await client.height() + 2
        try await client.setupBackgroundSync(name: "Sender", directory: directory, password: password)
        try await client.startBackgroundSync()
        try await client.autoRefresh(true, period: 1)
        try node.generate(2, to: sender)
        for _ in 0..<50 {
            if try await client.height() == target { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        try await client.autoRefresh(false)
        try require(try await client.height() == target, "Background sync did not scan new blocks")
        try await client.store()
        do {
            _ = try await client.prepareTransfer(account: 0, destinations: [payment])
            throw CheckFailure(errorDescription: "Locked wallet prepared a funded transfer")
        } catch WalletRPCError.backgroundLocked { }
        try await client.stopBackgroundSync(password: password)
        try require(try await client.balance(account: 0).balance > startingBalance,
                    "Unlock did not process background payments")
        do {
            try await client.relay(preview)
            throw CheckFailure(errorDescription: "Lock preserved a signed payment draft")
        } catch WalletRPCError.invalidDraft { }
        try node.checkPool(0)
        print("OK   Locked wallet scanned new blocks, recovered funds and invalidated its previous draft")
    }

    // Spend the recipient's single output using a freshly restored, separately
    // sandboxed signer. The wallet online for this step has only the view key.
    private static func offlineRoundTrip(_ client: WalletRPC, signer: WalletRPC,
                                         node: FakeChain, password: String,
                                         recipient: String, sender: String) async throws {
        let mnemonic = try Polyseed.recover(PolyseedTests.english).mnemonic
        try await signer.restoreWallet(name: "Signer", password: password, seed: mnemonic,
                                       height: 0, offset: "offset")
        let viewKey = try await signer.viewKey()
        try await client.restoreKeys(name: "View", password: password, address: recipient,
                                     viewKey: viewKey, height: 0)
        try await client.refresh()
        try require(try await client.balance(account: 0).unlockedBalance == XMR.scale + 1,
                    "The view-only wallet missed its subaddress payment.")
        let payment = WalletDestination(address: sender, amount: XMR.scale / 2)
        let unsigned = try await client.prepareUnsignedTransfer(account: 0, destination: payment)
        do {
            _ = try await client.describeTransfer(unsigned.file)
            throw CheckFailure(errorDescription: "The online backend accepted a signing request.")
        } catch WalletRPCError.offlineOnly {}
        let request = try await signer.describeTransfer(unsigned.file)
        try require(request.destination == payment && request.fee == unsigned.fee,
                    "Offline payment review does not match the original request.")
        let signed = try await signer.signTransfer(request)
        try node.checkPool(0)
        try await signer.closeWallet()
        do {
            _ = try await client.submitTransfer(signed.file, expectedFingerprint: String(repeating: "0", count: 64))
            throw CheckFailure(errorDescription: "The broadcaster accepted the wrong fingerprint.")
        } catch WalletRPCError.fingerprintMismatch {}
        try node.checkPool(0)
        let id = try await client.submitTransfer(signed.file, expectedFingerprint: signed.fingerprint)
        try require(id == signed.txid, "Submitted payment ID differs from signed ID.")
        try node.checkPool(1)
        try node.generate(11, to: sender)
        try node.checkPool(0)
        try await client.refresh()
        let change = try await client.balance(account: 0)
        try require(change.unlockedBalance == request.changeAmount &&
                    change.balance == XMR.scale + 1 - payment.amount - request.fee,
                    "Returned change or spent outputs are inconsistent after offline signing.")
        try await client.closeWallet()
        try await client.openWallet(name: "Sender", password: password)
        try await client.refresh()
        let received = try await client.transfer(txid: id, account: 0)
        try require(received.contains { $0.amount == payment.amount && $0.type == "in" },
                    "The offline-signed transfer did not arrive.")
        try await client.closeWallet()
    }
}
