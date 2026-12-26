import Foundation
import WalletKit

enum RPCTests {
    public static func run() async throws {
        try amounts()
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let vault = Vault(root: base.appendingPathComponent(".build/rpc-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let engine = Backend(binaries: base.appendingPathComponent(".cache/runtime/bin"), vault: vault)
        do {
            let rpc = try await engine.start(chain: .stage, route: .offline)
            try transferFiles(in: vault.root)
            try await wallet(rpc, vault: vault)
            await engine.stop()
            do {
                _ = try await rpc.version()
                throw CheckFailure(errorDescription: "Locked session accepted an RPC call")
            } catch is CancellationError { }
        } catch {
            await engine.stop()
            throw error
        }
    }

    private static func amounts() throws {
        for (text, atomic) in [("0", UInt64(0)), ("0.000000000001", 1), ("1.04", 1_040_000_000_000),
                               ("18446744.073709551615", UInt64.max)] {
            try require(XMR.parse(text) == atomic && XMR.format(atomic) == text, "Atomic amount conversion")
        }
        for invalid in ["", ".", "0.0000000000001", "-1", "+1", "0x10", "3,1", "1e4", "１", "1 2", "2.3.4",
                        "18446744.073709551616", "18446745"] {
            try require(XMR.parse(invalid) == nil, "Malformed or overflowing amount accepted")
        }
    }

    private static func transferFiles(in root: URL) throws {
        let path = root.appendingPathComponent("unsigned.tx")
        let alias = root.appendingPathComponent("alias.tx")
        let fixture = Data("Monero unsigned tx set\u{05}fixture".utf8)
        try WalletFile.write(fixture, signed: false, to: path)
        try require(try WalletFile.read(path, signed: false) == fixture, "Offline payment file round trip")
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        try require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Transfer file permissions")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: path)
        do {
            _ = try WalletFile.read(alias, signed: false)
            throw CheckFailure(errorDescription: "Accepted a symbolic link for a payment file")
        } catch WalletRPCError.invalidTransferFile {}
        do {
            _ = try WalletFile.read(path, signed: true)
            throw CheckFailure(errorDescription: "Accepted an unsigned file as a signed one")
        } catch WalletRPCError.invalidTransferFile {}
        do {
            try WalletFile.write(fixture, signed: false, to: path)
            throw CheckFailure(errorDescription: "Overwrote a payment file")
        } catch WalletRPCError.invalidTransferFile {}
    }

    private static func wallet(_ rpc: WalletRPC, vault: Vault) async throws {
        let pin = UUID().uuidString + ": /%é"
        let replacement = "x"
        let name = "Offline test"
        try await rpc.createWallet(name: name, password: pin)
        try require(try await rpc.isViewOnly() == nil, "New wallet should have no view-only marker")
        try await rpc.setViewOnly(false)
        try require(vault.names(.stage) == [name] && vault.names(.main).isEmpty, "Network wallet separation")
        let seed = try await rpc.seed()
        let view = try await rpc.viewKey()
        let spend = try await rpc.spendKey()
        try require(seed.split(separator: " ").count == 25, "Seed length")
        try require(view.count == 64 && spend.count == 64 && view != spend, "Key lengths")
        let accounts = try await rpc.accounts()
        try require(accounts.count == 1 && accounts[0].balance == 0, "New wallet balance")
        let address = accounts[0].baseAddress
        let balance = try await rpc.balance(account: 0)
        try require(balance.unlockedBalance == 0, "New unlocked balance")
        try require(try await rpc.validateAddress(address), "Primary address validation")
        try require(try await !rpc.validateAddress("example.invalid"), "Alias rejection")
        try require(try await rpc.transfers(account: 0).isEmpty, "Empty history")
        try require(try await rpc.outputs(account: 0).isEmpty, "Empty outputs")
        // Simulate an older Plover wallet with a single receiving address.
        let first = try await rpc.createAddress(account: 0, label: "")
        let receiving = try await rpc.receivingAddresses(account: 0)
        try require(receiving.count == 11 && receiving.first?.address == address && receiving.contains(first)
                    && receiving.filter(\.isUnassigned).count == 10 && Set(receiving.map(\.address)).count == 11,
                    "Top up ten distinct non-primary addresses")
        try require(try await rpc.receivingAddresses(account: 0) == receiving, "Repeat refresh generated more addresses")
        let account = try await rpc.createAccount(label: "Extra")
        try await rpc.labelAccount(account: account, label: "Renamed")
        let sub = try await rpc.createAddress(account: account, label: "Test")
        try require(sub.address != address && sub.id == 1, "Subaddress")
        try await rpc.labelAddress(account: account, index: sub.id, label: "Invoice")
        try require(try await rpc.addresses(account: account).last?.label == "Invoice", "Subaddress label")
        let extra = try await rpc.receivingAddresses(account: account)
        try require(extra.count == 12 && extra[1].label == "Invoice" && !extra[1].isUnassigned
                    && extra.filter(\.isUnassigned).count == 10
                    && Set(extra.map(\.address)).isDisjoint(with: receiving.map(\.address)),
                    "Label reservation and account isolation")

        let message = "A signed message\nwith punctuation & spaces."
        let signature = try await rpc.sign(message: message, account: account, index: sub.id)
        try require(try await rpc.verify(message: message, address: sub.address, signature: signature), "Message verification")
        try require(try await !rpc.verify(message: "different", address: sub.address, signature: signature), "Changed message")

        let amount: UInt64 = 9_007_199_254_740_993
        let invoice = try await rpc.makeURI(address: sub.address, amount: amount, description: "Coffee & cake")
        let payment = try await rpc.parseURI(invoice)
        try require(payment.amount == amount && payment.address == sub.address && payment.txDescription == "Coffee & cake",
                    "URI and 64-bit atomic amount round trip")
        do {
            _ = try await rpc.parseURI(invoice + "&unrecognized=1")
            throw CheckFailure(errorDescription: "Unknown payment request field accepted")
        } catch WalletRPCError.invalidURI { }
        let id = try await rpc.addContact(address: sub.address, description: "Draft")
        try await rpc.editContact(id: id, address: sub.address, description: "Saved")
        try require(try await rpc.addressBook().first?.description == "Saved", "Contact update")
        try await rpc.deleteContact(id: id)
        try require(try await rpc.addressBook().isEmpty, "Contact deletion")
        do {
            _ = try await rpc.prepareTransfer(account: 0, destinations: [.init(address: "example.invalid", amount: 1)])
            throw CheckFailure(errorDescription: "Alias accepted in transfer")
        } catch WalletRPCError.invalidAddress { }
        do {
            _ = try await rpc.prepareTransfer(account: 0, destinations: [
                .init(address: address, amount: .max), .init(address: sub.address, amount: 1)
            ])
            throw CheckFailure(errorDescription: "Amount overflow accepted")
        } catch WalletRPCError.invalidAmount { }
        try await rpc.changePassword(old: pin, new: replacement)
        try await rpc.store()
        try await rpc.closeWallet()
        do {
            try await rpc.openWallet(name: name, password: pin)
            throw CheckFailure(errorDescription: "Old password was accepted")
        } catch WalletRPCError.server(-22) { }
        try await rpc.openWallet(name: name, password: replacement)
        try require(try await rpc.isViewOnly() == false, "Full wallet marker persistence")
        try require(try await rpc.accounts().last?.label == "Renamed", "Account label persistence")
        try require(try await rpc.addresses(account: account) == extra, "Receiving address persistence")
        try await rpc.closeWallet()

        try await rpc.restoreWallet(name: "Recovery", password: pin, seed: seed, height: 1)
        try require(try await rpc.accounts().first?.baseAddress == address, "Mnemonic recovery")
        try await rpc.closeWallet()
        let withoutChecksum = seed.split(separator: " ").dropLast().joined(separator: " ")
        try await rpc.restoreWallet(name: "Classic", password: replacement, seed: withoutChecksum, height: 1)
        try require(try await rpc.accounts().first?.baseAddress == address, "24-word recovery")
        try await rpc.closeWallet()
        try await rpc.restoreKeys(name: "Keys", password: pin, address: address, viewKey: view, spendKey: spend, height: 1)
        try require(try await rpc.accounts().first?.baseAddress == address, "Key recovery")
        try await rpc.closeWallet()
        try await rpc.restoreKeys(name: "Watch", password: pin, address: address, viewKey: view, height: 1)
        try require(try await rpc.accounts().first?.baseAddress == address, "Watch wallet recovery")
        try await rpc.setViewOnly(true)
        try await rpc.store()
        try await rpc.closeWallet()
        try await rpc.openWallet(name: "Watch", password: pin)
        try require(try await rpc.isViewOnly() == true, "View-only marker persistence")
        do {
            _ = try await rpc.spendKey()
            throw CheckFailure(errorDescription: "Watch wallet returned a spend key")
        } catch WalletRPCError.server(-29) { }
        try await rpc.closeWallet()

        // Swap two valid but distinct keys from this disposable test wallet.
        // Some RPC versions only detect the mismatch when reopening the file.
        for (label, recipient, viewKey, spendKey) in [
            ("Subaddress", sub.address, view, ""),
            ("Wrong view", address, spend, ""),
            ("Wrong spend", address, view, view)
        ] {
            do {
                try await rpc.restoreKeys(name: label, password: pin, address: recipient,
                                          viewKey: viewKey, spendKey: spendKey, height: 1)
                throw CheckFailure(errorDescription: "Invalid key restoration was accepted")
            } catch WalletRPCError.keyMismatch { }
        }
        try require(!vault.names(.stage).contains("Subaddress"), "Subaddress created a wallet file")
    }
}
