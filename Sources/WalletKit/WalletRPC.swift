import Foundation

extension WalletAddress {
    public var isUnassigned: Bool { id != 0 && !used && label.isEmpty }
}

public enum RecoveryFormat {
    public static func accepts(wordCount: Int) -> Bool {
        wordCount == 16 || isMonero(wordCount: wordCount)
    }

    // The bundled RPC accepts full-length Monero phrases with or without
    // the checksum word. Plover converts Polyseed before calling it.
    fileprivate static func isMonero(wordCount: Int) -> Bool {
        wordCount == 24 || wordCount == 25
    }
}

// The wire format follows monero-project/monero's wallet_rpc_server_commands_defs.h.
// RPC fields that can trigger DNS alias resolution are always validated first.
extension WalletRPC {
    public func version() async throws -> UInt32 {
        struct Result: Decodable { let version: UInt32 }
        let result: Result = try await call("get_version", timeout: 3)
        return result.version
    }

    private func credentials(_ name: String, _ password: String, creating: Bool = true) throws {
        guard Vault.validName(name) else { throw WalletRPCError.invalidName }
        guard !password.contains("\0"), !creating || !password.isEmpty else { throw WalletRPCError.invalidPassword }
    }

    public func createWallet(name: String, password: String) async throws {
        try credentials(name, password)
        try await perform("create_wallet", ["filename": name, "password": password, "language": "English"])
    }

    public func openWallet(name: String, password: String) async throws {
        try credentials(name, password, creating: false)
        try await perform("open_wallet", ["filename": name, "password": password, "autosave_current": true])
    }

    public func restoreWallet(name: String, password: String, seed: String,
                              height: UInt64, offset: String = "") async throws {
        try credentials(name, password)
        let words = seed.split(whereSeparator: \.isWhitespace)
        guard RecoveryFormat.isMonero(wordCount: words.count), !seed.contains("\0"), !offset.contains("\0") else {
            throw WalletRPCError.badSeed
        }
        do {
            try await perform("restore_deterministic_wallet", [
                "filename": name, "password": password, "seed": words.joined(separator: " "),
                "seed_offset": offset, "restore_height": height, "language": "English", "autosave_current": true
            ])
        } catch WalletRPCError.server(-1) {
            throw WalletRPCError.badSeed
        }
    }

    public func restoreKeys(name: String, password: String, address: String, viewKey: String,
                            spendKey: String = "", height: UInt64) async throws {
        try credentials(name, password)
        guard address.utf8.count == 95, Self.addressShape(address),
              Self.isKey(viewKey), spendKey.isEmpty || Self.isKey(spendKey) else {
            throw WalletRPCError.keyMismatch
        }
        // any_net_type allows local address parsing before a wallet is open.
        // generate_from_keys then enforces this process's selected network.
        struct Address: Decodable { let valid, subaddress, integrated: Bool }
        let parsed: Address = try await call("validate_address", [
            "address": address, "allow_openalias": false, "any_net_type": true
        ])
        guard parsed.valid, !parsed.subaddress, !parsed.integrated else { throw WalletRPCError.keyMismatch }
        do {
            try await perform("generate_from_keys", [
                "filename": name, "password": password, "address": address, "viewkey": viewKey,
                "spendkey": spendKey, "restore_height": height, "language": "English", "autosave_current": true
            ])
            // Monero validates the private keys against the public address on
            // load. Generation alone can succeed for mismatched key material.
            try await closeWallet()
            try await openWallet(name: name, password: password)
            guard try await accounts().first(where: { $0.id == 0 })?.baseAddress == address else {
                try? await closeWallet()
                throw WalletRPCError.keyMismatch
            }
        } catch WalletRPCError.server(-1), WalletRPCError.server(-22), WalletRPCError.server(-25) {
            throw WalletRPCError.keyMismatch
        }
    }

    private static let viewOnlyAttribute = "plover.viewOnly"

    public func setViewOnly(_ value: Bool) async throws {
        try await perform("set_attribute", ["key": Self.viewOnlyAttribute, "value": value ? "1" : "0"])
    }

    public func isViewOnly() async throws -> Bool? {
        struct Result: Decodable { let value: String }
        do {
            let result: Result = try await call("get_attribute", ["key": Self.viewOnlyAttribute])
            switch result.value {
            case "1": return true
            case "0": return false
            default: throw WalletRPCError.response
            }
        } catch WalletRPCError.server(-45) {
            return nil
        }
    }

    public func changePassword(old: String, new: String) async throws {
        guard !new.isEmpty, !new.contains("\0"), !old.contains("\0") else { throw WalletRPCError.invalidPassword }
        try await perform("change_wallet_password", ["old_password": old, "new_password": new])
    }

    public func closeWallet() async throws { try await perform("close_wallet", ["autosave_current": true]) }
    public func store() async throws { try await perform("store") }
    public func stop() async throws { try await perform("stop_wallet", timeout: 10) }

    public func height() async throws -> UInt64 {
        struct Result: Decodable { let height: UInt64 }
        // The engine serves read-only height requests between batches. Over Tor
        // the end of a header download can occupy the RPC thread for minutes.
        // The transport still cancels immediately when the wallet locks.
        let result: Result = try await call("get_height", timeout: 360)
        return result.height
    }

    @discardableResult
    public func refresh() async throws -> UInt64 {
        struct Result: Decodable { let blocksFetched: UInt64 }
        let result: Result = try await call("refresh", timeout: 86_400)
        return result.blocksFetched
    }

    public func autoRefresh(_ enabled: Bool, period: UInt32 = 60, timeout: Int = 120) async throws {
        try await perform("auto_refresh", ["enable": enabled, "period": period], timeout: timeout)
    }

    public func rescanBlockchain() async throws {
        try await perform("rescan_blockchain", ["hard": false], timeout: 86_400)
    }

    private func queryKey(_ type: String) async throws -> String {
        struct Result: Decodable { let key: String }
        let result: Result = try await call("query_key", ["key_type": type])
        return result.key
    }

    public func seed() async throws -> String { try await queryKey("mnemonic") }
    public func viewKey() async throws -> String { try await queryKey("view_key") }
    public func spendKey() async throws -> String { try await queryKey("spend_key") }

    // MARK: - Accounts and subaddresses

    public func accounts() async throws -> [WalletAccount] {
        struct Result: Decodable { let subaddressAccounts: [WalletAccount] }
        let result: Result = try await call("get_accounts")
        return result.subaddressAccounts
    }

    public func balance(account: UInt32) async throws -> WalletBalance {
        try await call("get_balance", ["account_index": account])
    }

    @discardableResult
    public func createAccount(label: String) async throws -> UInt32 {
        struct Result: Decodable { let accountIndex: UInt32 }
        let result: Result = try await call("create_account", ["label": label])
        return result.accountIndex
    }

    public func labelAccount(account: UInt32, label: String) async throws {
        try await perform("label_account", ["account_index": account, "label": label])
    }

    public func addresses(account: UInt32) async throws -> [WalletAddress] {
        struct Result: Decodable { let addresses: [WalletAddress] }
        let result: Result = try await call("get_address", ["account_index": account])
        return result.addresses
    }

    /// Keep ten receiving choices in each account, including older wallets
    /// that started with only one. A label may reserve an address for a payer
    /// before a payment arrives. Never count those or index zero as fresh.
    public func receivingAddresses(account: UInt32) async throws -> [WalletAddress] {
        let list = try await addresses(account: account)
        let available = list.lazy.filter(\.isUnassigned).prefix(10).count
        guard available < 10 else { return list }
        // wallet2 derives the entire batch locally, even while offline.
        try await perform("create_address", ["account_index": account, "count": 10 - available, "label": ""])
        try await store()
        return try await addresses(account: account)
    }

    @discardableResult
    public func createAddress(account: UInt32, label: String) async throws -> WalletAddress {
        struct Result: Decodable { let addressIndex: UInt32; let address: String }
        let result: Result = try await call("create_address", ["account_index": account, "label": label])
        return WalletAddress(addressIndex: result.addressIndex, label: label, address: result.address, used: false)
    }

    public func labelAddress(account: UInt32, index: UInt32, label: String) async throws {
        try await perform("label_address", ["index": ["major": account, "minor": index], "label": label])
    }

    // The count and alphabet check is a fast local reject. Only Monero's
    // validate_address decides the checksum and network.
    private static func addressShape(_ address: String) -> Bool {
        let base58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8
        return [95, 106].contains(address.utf8.count) && address.utf8.allSatisfy { base58.contains($0) }
    }

    static func isKey(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { "0123456789abcdefABCDEF".utf8.contains($0) }
    }

    public func validateAddress(_ address: String) async throws -> Bool {
        guard Self.addressShape(address) else { return false }
        struct Result: Decodable { let valid: Bool }
        let result: Result = try await call("validate_address", [
            "address": address, "allow_openalias": false, "any_net_type": false
        ])
        return result.valid
    }

    func requireAddress(_ address: String) async throws {
        guard try await validateAddress(address) else { throw WalletRPCError.invalidAddress }
    }

    // MARK: - Contacts and payment requests

    public func addressBook() async throws -> [WalletContact] {
        struct Result: Decodable { let entries: [WalletContact]? }
        let result: Result = try await call("get_address_book")
        return result.entries ?? []
    }

    @discardableResult
    public func addContact(address: String, description: String) async throws -> UInt64 {
        try await requireAddress(address)
        struct Result: Decodable { let index: UInt64 }
        let result: Result = try await call("add_address_book", ["address": address, "description": description])
        return result.index
    }

    public func editContact(id: UInt64, address: String, description: String) async throws {
        try await requireAddress(address)
        try await perform("edit_address_book", [
            "index": id, "address": address, "description": description, "set_address": true, "set_description": true
        ])
    }

    public func deleteContact(id: UInt64) async throws {
        try await perform("delete_address_book", ["index": id])
    }

    public func makeURI(address: String, amount: UInt64 = 0, description: String = "") async throws -> String {
        try await requireAddress(address)
        struct Result: Decodable { let uri: String }
        let result: Result = try await call("make_uri", ["address": address, "amount": amount, "tx_description": description])
        return result.uri
    }

    public func parseURI(_ uri: String) async throws -> WalletPayment {
        guard uri.hasPrefix("monero:"), uri.utf8.count <= 8192, !uri.contains("\0"),
              let address = uri.dropFirst(7).split(separator: "?", omittingEmptySubsequences: false).first,
              Self.addressShape(String(address)) else { throw WalletRPCError.invalidURI }
        struct Result: Decodable { let uri: WalletPayment; let unknownParameters: [String]? }
        let result: Result = try await call("parse_uri", ["uri": uri])
        guard result.uri.address == address, result.uri.paymentId.isEmpty,
              result.unknownParameters?.isEmpty != false else { throw WalletRPCError.invalidURI }
        try await requireAddress(result.uri.address)
        return result.uri
    }

    // MARK: - History and outputs

    /// The pool option asks the daemon to update state. Keep it off during
    /// offline reads and when simply switching between accounts.
    public func transfers(account: UInt32, includePool: Bool = false) async throws -> [WalletTransfer] {
        struct Result: Decodable { let `in`, out, pending, failed, pool: [WalletTransfer]? }
        let result: Result = try await call("get_transfers", [
            "account_index": account, "in": true, "out": true,
            "pending": true, "failed": true, "pool": includePool
        ])
        return [result.in, result.out, result.pending, result.failed, result.pool]
            .compactMap { $0 }.flatMap { $0 }.sorted {
                if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
                return $0.id < $1.id
            }
    }

    public func transfer(txid: String, account: UInt32) async throws -> [WalletTransfer] {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        struct Result: Decodable { let transfer: WalletTransfer; let transfers: [WalletTransfer]? }
        let result: Result = try await call("get_transfer_by_txid", ["account_index": account, "txid": txid])
        return result.transfers ?? [result.transfer]
    }

    public func setNote(txid: String, note: String) async throws {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        try await perform("set_tx_notes", ["txids": [txid], "notes": [note]])
    }

    public func outputs(account: UInt32) async throws -> [WalletOutput] {
        struct Result: Decodable { let transfers: [WalletOutput]? }
        let result: Result = try await call("incoming_transfers", ["transfer_type": "available", "account_index": account])
        return result.transfers ?? []
    }

    public func setFrozen(_ frozen: Bool, keyImage: String) async throws {
        guard Self.isKey(keyImage) else { throw WalletRPCError.server(-10) }
        try await perform(frozen ? "freeze" : "thaw", ["key_image": keyImage])
    }

    // MARK: - Transaction review and submission

    public func prepareTransfer(account: UInt32, destinations: [WalletDestination],
                                priority: UInt32 = 0, indices: [UInt32] = [],
                                subtractFee: Bool = false) async throws -> WalletDraft {
        let owner = sessionID
        guard !destinations.isEmpty, !subtractFee || destinations.count == 1,
              priority <= 4 else { throw WalletRPCError.invalidAmount }
        var total: UInt64 = 0
        for destination in destinations {
            let sum = total.addingReportingOverflow(destination.amount)
            guard destination.amount > 0, !sum.overflow else { throw WalletRPCError.invalidAmount }
            total = sum.partialValue
            try await requireAddress(destination.address)
        }
        let params: [[String: Any]] = destinations.map { ["address": $0.address, "amount": $0.amount] }
        struct Result: Decodable {
            let amount, fee: UInt64
            let txHash, txMetadata: String
            let unsignedTxset, multisigTxset: String?
        }
        let result: Result = try await call("transfer", [
            "account_index": account, "destinations": params, "priority": priority, "subaddr_indices": indices,
            "subtract_fee_from_outputs": subtractFee ? [0] : [], "do_not_relay": true, "get_tx_metadata": true
        ], expected: owner)
        guard result.unsignedTxset?.isEmpty != false else { throw WalletRPCError.server(-29) }
        let paid = result.amount.addingReportingOverflow(result.fee)
        guard !paid.overflow, result.amount > 0, result.fee > 0,
              (subtractFee ? paid.partialValue : result.amount) == total,
              result.multisigTxset?.isEmpty != false, Self.isKey(result.txHash),
              !result.txMetadata.isEmpty else { throw WalletRPCError.response }
        let actual = subtractFee ? [WalletDestination(address: destinations[0].address, amount: result.amount)] : destinations
        return WalletDraft(txid: result.txHash, amount: result.amount, fee: result.fee,
                           destinations: actual, sessionID: owner, metadata: result.txMetadata)
    }

    @discardableResult
    public func relay(_ draft: WalletDraft) async throws -> String {
        try Task.checkCancellation()
        let owner = sessionID
        let metadata = try draft.consume(sessionID: owner)
        struct Result: Decodable { let txHash: String }
        do {
            let result: Result = try await call("relay_tx", ["hex": metadata], expected: owner)
            guard draft.txid == result.txHash else { throw WalletRPCError.relayUnknown }
            return result.txHash
        } catch {
            // After submission even a timeout or disconnect can mean success.
            // Never retry or build a replacement payment automatically.
            throw WalletRPCError.relayUnknown
        }
    }

    // MARK: - Message signatures and proofs

    private struct Signature: Decodable { let signature: String }
    private struct Verification: Decodable { let good: Bool }

    public func sign(message: String, account: UInt32 = 0, index: UInt32 = 0) async throws -> String {
        let result: Signature = try await call("sign", [
            "data": message, "account_index": account, "address_index": index, "signature_type": "spend"
        ])
        return result.signature
    }

    public func verify(message: String, address: String, signature: String) async throws -> Bool {
        try await requireAddress(address)
        let result: Verification = try await call("verify", ["data": message, "address": address, "signature": signature])
        return result.good
    }

    public func getTxProof(txid: String, address: String, message: String = "") async throws -> String {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        try await requireAddress(address)
        let result: Signature = try await call("get_tx_proof", ["txid": txid, "address": address, "message": message])
        return result.signature
    }

    public func checkTxProof(txid: String, address: String, message: String = "",
                             signature: String) async throws -> WalletProof {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        try await requireAddress(address)
        return try await call("check_tx_proof", ["txid": txid, "address": address, "message": message, "signature": signature])
    }

    public func getSpendProof(txid: String, message: String = "") async throws -> String {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        let result: Signature = try await call("get_spend_proof", ["txid": txid, "message": message])
        return result.signature
    }

    public func checkSpendProof(txid: String, message: String = "", signature: String) async throws -> Bool {
        guard Self.isKey(txid) else { throw WalletRPCError.server(-8) }
        let result: Verification = try await call("check_spend_proof", ["txid": txid, "message": message, "signature": signature])
        return result.good
    }
}
