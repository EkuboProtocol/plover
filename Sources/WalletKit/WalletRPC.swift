import CryptoKit
import CWalletTransport
import Foundation
import os
import SeedBridge

// MARK: - Models

/// Monero amounts stay in atomic units from text entry through JSON-RPC.
public enum XMR {
    public static let scale: UInt64 = 1_000_000_000_000

    /// An ASCII decimal without signs, grouping, exponents or rounding.
    public static func parse(_ text: String) -> UInt64? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 12, !parts[0].isEmpty || !fraction.isEmpty else { return nil }
        return UInt64(parts[0] + fraction + String(repeating: "0", count: 12 - fraction.count))
    }

    public static func format(_ amount: UInt64) -> String {
        let whole = String(amount / scale)
        let remainder = amount % scale
        guard remainder != 0 else { return whole }
        var fraction = String(String(remainder + scale).dropFirst())
        while fraction.last == "0" { fraction.removeLast() }
        return whole + "." + fraction
    }
}

public struct WalletAccount: Decodable, Identifiable, Hashable, Sendable {
    public var id: UInt32 { accountIndex }
    public let accountIndex: UInt32
    public var label: String
    public let baseAddress: String
    public let balance, unlockedBalance: UInt64
}

public struct WalletAddress: Decodable, Identifiable, Hashable, Sendable {
    public var id: UInt32 { addressIndex }
    public let addressIndex: UInt32
    public var label: String
    public let address: String
    public let used: Bool

    public var isUnassigned: Bool { id != 0 && !used && label.isEmpty }
}

public struct WalletBalance: Decodable, Hashable, Sendable {
    public let balance, unlockedBalance, blocksToUnlock, timeToUnlock: UInt64
}

public struct WalletDestination: Decodable, Hashable, Sendable {
    public let address: String
    public let amount: UInt64

    public init(address: String, amount: UInt64) {
        self.address = address
        self.amount = amount
    }
}

public struct WalletPayment: Decodable, Hashable, Sendable {
    public let address, txDescription, recipientName: String
    public let amount: UInt64
    let paymentId: String
}

public struct WalletIndex: Decodable, Hashable, Sendable {
    public let major, minor: UInt32
}

public struct WalletTransfer: Decodable, Identifiable, Hashable, Sendable {
    // A self-transfer or a payment to multiple subaddresses may have several
    // history entries with the same transaction hash.
    public var id: String { "\(txid)-\(type)-\(subaddrIndex.major)-\(addressIndex)" }
    public let txid, type, address, note, paymentId: String
    public let height, timestamp, amount, fee, unlockTime: UInt64
    public let locked, doubleSpendSeen: Bool
    public let subaddrIndex: WalletIndex
    public var addressIndex: UInt32 { subaddrIndex.minor }
    public var destinations: [WalletDestination] { recipients ?? [] }
    public var confirmations: UInt64 { blocks ?? 0 }
    private let recipients: [WalletDestination]?
    private let blocks: UInt64?

    private enum CodingKeys: String, CodingKey {
        case txid, type, address, note, paymentId, height, timestamp, amount, fee
        case unlockTime, locked, doubleSpendSeen, subaddrIndex
        case recipients = "destinations", blocks = "confirmations"
    }
}

/// A draft is an already-signed transaction. Its opaque RPC metadata stays in
/// memory, is scoped to this session and can only be submitted once.
public final class WalletDraft: Identifiable, @unchecked Sendable {
    public var id: String { txid }
    public let txid: String
    public let amount, fee: UInt64
    public let destinations: [WalletDestination]
    private let sessionID: UUID
    private let lock = NSLock()
    private var metadata: String?

    init(txid: String, amount: UInt64, fee: UInt64, destinations: [WalletDestination],
         sessionID: UUID, metadata: String) {
        self.txid = txid
        self.amount = amount
        self.fee = fee
        self.destinations = destinations
        self.sessionID = sessionID
        self.metadata = metadata
    }

    func consume(sessionID: UUID) throws -> String {
        try lock.withLock {
            guard self.sessionID == sessionID, let metadata else { throw WalletRPCError.invalidDraft }
            self.metadata = nil
            return metadata
        }
    }
}

// MARK: - Recovery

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

/// Recovery for Feather's 16-word format. Keep the original phrase as the
/// backup. The derived mnemonic is only a transport to Monero wallet RPC.
public enum Polyseed {
    public struct Recovery: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let mnemonic: String
        public let birthday: Date

        public var description: String { "<private wallet recovery>" }
        public var debugDescription: String { description }
    }

    public enum Failure: LocalizedError {
        case invalidPhrase, encrypted, derivation

        public var errorDescription: String? {
            switch self {
            case .invalidPhrase:
                return "Check the 16 words and their order. The Polyseed did not pass validation."
            case .encrypted:
                return "Encrypted Polyseeds are unsupported. Recover in the original wallet."
            case .derivation:
                return "The wallet key could not be derived."
            }
        }
    }

    /// Pass any Feather seed offset separately as RPC's seed_offset.
    public static func recover(_ phrase: String) throws -> Recovery {
        guard phrase.utf8.count <= 4096, !phrase.utf8.contains(0) else {
            throw Failure.invalidPhrase
        }
        let words = phrase.split(whereSeparator: \.isWhitespace)
        guard words.count == 16 else { throw Failure.invalidPhrase }
        let input = words.joined(separator: " ").lowercased()
        var birthday: UInt64 = 0
        return try withUnsafeTemporaryAllocation(
            of: CChar.self, capacity: Int(PLOVER_PHRASE_CAPACITY)
        ) { output in
            guard let buffer = output.baseAddress else { throw Failure.derivation }
            defer { plover_wipe(buffer, output.count) }
            switch plover_recovery_phrase(input, buffer, output.count, &birthday) {
            case PLOVER_SEED_VALID:
                return Recovery(mnemonic: String(cString: buffer),
                                birthday: Date(timeIntervalSince1970: Double(birthday)))
            case PLOVER_SEED_ENCRYPTED:
                throw Failure.encrypted
            case PLOVER_SEED_INVALID:
                throw Failure.invalidPhrase
            default:
                throw Failure.derivation
            }
        }
    }
}

// MARK: - Transport

/// A fresh, private TLS identity for one monero-wallet-rpc process. The client pins
/// the certificate generated here, so a different listener cannot receive a wallet
/// password or mnemonic even if it wins a race for the loopback port.
public struct WalletTLS: Sendable {
    private let directory: URL
    let certificate: String
    let pin: String

    public var rpcArguments: [String] {
        ["--rpc-ssl", "enabled",
         "--rpc-ssl-private-key", directory.appendingPathComponent("key.pem").path,
         "--rpc-ssl-certificate", directory.appendingPathComponent("cert.pem").path]
    }

    public static func make(in session: URL) async throws -> WalletTLS {
        try Task.checkCancellation()
        let files = FileManager.default
        let directory = session.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        do {
            let key = directory.appendingPathComponent("key.pem")
            let cert = directory.appendingPathComponent("cert.pem")
            // CryptoKit creates a fresh private key in memory for this process.
            // Monero requires a file and an X.509 certificate at startup.
            let identity = P256.Signing.PrivateKey()
            var encoded = Data(identity.pemRepresentation.utf8)
            defer { encoded.resetBytes(in: encoded.indices) }
            guard files.createFile(atPath: key.path, contents: encoded, attributes: [.posixPermissions: 0o600]) else {
                throw WalletRPCError.identity
            }
            let config = directory.appendingPathComponent("cert.cnf")
            try """
            [req]
            distinguished_name=dn
            x509_extensions=v3
            [dn]
            [v3]
            subjectAltName=IP:127.0.0.1
            basicConstraints=CA:TRUE
            """.write(to: config, atomically: false, encoding: .ascii)

            func openssl(_ arguments: [String]) async throws {
                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
                helper.currentDirectoryURL = directory
                helper.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
                helper.arguments = arguments
                helper.standardInput = FileHandle.nullDevice
                helper.standardOutput = FileHandle.nullDevice
                helper.standardError = FileHandle.nullDevice
                try helper.run()
                // Keep opening a wallet cancellable even if the helper or
                // Foundation's process notifications stop responding.
                defer { if helper.isRunning { helper.terminate() } }
                let deadline = ContinuousClock.now + .seconds(10)
                while helper.isRunning {
                    guard ContinuousClock.now < deadline else { throw WalletRPCError.identity }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard helper.terminationReason == .exit, helper.terminationStatus == 0 else {
                    throw WalletRPCError.identity
                }
            }
            try await openssl(["req", "-x509", "-new", "-sha256", "-days", "1", "-subj", "/CN=127.0.0.1",
                               "-config", config.path, "-key", key.path, "-out", cert.path])
            let pem = try String(contentsOf: cert, encoding: .ascii)
            let publicKey = identity.publicKey.derRepresentation
            let pin = "sha256//" + Data(SHA256.hash(data: publicKey)).base64EncodedString()
            return WalletTLS(directory: directory, certificate: pem, pin: pin)
        } catch {
            try? files.removeItem(at: directory)
            throw WalletRPCError.identity
        }
    }

    /// Safe as soon as version() succeeds. The server loads its key at startup.
    public func removeFiles() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var cancelled: Bool { lock.withLock { flag } }
    func cancel() { lock.withLock { flag = true } }
}

// Access to the response buffer is confined to the transport's serial queue.
// Only the lock-protected cancellation flags are accessed from other threads.
private final class Request: @unchecked Sendable {
    let session: Cancellation
    let access: Cancellation
    let task = Cancellation()
    var data = Data()
    var cancelled: Bool { session.cancelled || access.cancelled || task.cancelled }

    init(session: Cancellation, access: Cancellation) {
        self.session = session
        self.access = access
    }

    static func get(_ context: UnsafeMutableRawPointer?) -> Request {
        Unmanaged<Request>.fromOpaque(context!).takeUnretainedValue()
    }
}

// Drafts cannot cross a wallet change or node change boundary.
private final class WalletGeneration: @unchecked Sendable {
    private enum Phase { case unlocked, switchingNode }
    private let lock = NSLock()
    private var token = UUID()
    private var epoch: UInt64 = 0
    private var phase = Phase.unlocked
    private var replacement: String?
    private var access = Cancellation()

    var id: UUID { lock.withLock { token } }
    var currentEpoch: UInt64 { lock.withLock { epoch } }
    var unlockedID: UUID? { lock.withLock { phase == .unlocked ? token : nil } }
    var unlockedEpoch: UInt64? { lock.withLock { phase == .unlocked ? epoch : nil } }
    @discardableResult
    func rotate() -> UInt64 {
        lock.withLock {
            token = UUID()
            epoch &+= 1
            return epoch
        }
    }

    // Called under lock. Revoke even in-flight and queued requests.
    private func revokeAccess() {
        access.cancel()
        access = Cancellation()
        token = UUID()
        epoch &+= 1
    }

    @discardableResult
    func beginNodeSwitch(_ node: String, expected: UUID) throws -> UInt64 {
        try lock.withLock {
            guard phase == .unlocked, token == expected else { throw EngineError.route }
            revokeAccess()
            replacement = node
            phase = .switchingNode
            return epoch
        }
    }

    func finishNodeSwitch() {
        lock.withLock {
            replacement = nil
            phase = .unlocked
        }
    }

    func authorize(_ method: String, params: [String: Any]) throws -> Cancellation {
        try lock.withLock {
            if method == "set_daemon" {
                guard phase == .switchingNode,
                      let replacement, params["address"] as? String == "http://" + replacement,
                      params["trusted"] as? Bool == false, params["ssl_support"] as? String == "disabled",
                      params.count == 3 else { throw EngineError.route }
                return access
            }
            guard phase == .unlocked else {
                throw EngineError.unavailable
            }
            return access
        }
    }
}

private struct RPCEnvelope<Response: Decodable>: Decodable {
    struct Failure: Decodable {
        let code: Int
        let message: String?
    }
    let jsonrpc: String
    let id: String
    let result: Response?
    let error: Failure?
}

// MARK: - RPC Client

/// Only talks to the local wallet process. The API deliberately has no remote
/// endpoint option. A separate wallet process owns all daemon connections.
public final class WalletRPC: Sendable {
    private let port: UInt16
    private let username: String
    private let password: String
    private let tls: WalletTLS
    private let queue = DispatchQueue(label: "wallet.local.rpc", qos: .userInitiated)
    private let session = Cancellation()
    private let generation = WalletGeneration()
    var sessionID: UUID { generation.id }
    var unlockedGeneration: UUID? { session.cancelled ? nil : generation.unlockedID }

    public init(port: UInt16, username: String, password: String, tls: WalletTLS) {
        self.port = port
        self.username = username
        self.password = password
        self.tls = tls
    }

    private var unlockedEpoch: UInt64? { session.cancelled ? nil : generation.unlockedEpoch }

    // Zero marks a pull attempt. Positive heights mark a batch response.
    // These are display hints only, never evidence that a scan completed.
    private struct HeightState: Sendable {
        var value: UInt64?
        var partial = Data()
        var activity: TimeInterval?
        var awaiting = false
        var epoch: UInt64 = 0
        var closed = false
    }
    private let heights = OSAllocatedUnfairLock(initialState: HeightState())

    private func resetHeights(for epoch: UInt64, closing: Bool = false) {
        heights.withLock { state in
            if closing { state.closed = true }
            guard closing || epoch >= state.epoch else { return }
            if epoch > state.epoch { state.epoch = epoch }
            state.value = nil
            state.activity = nil
            state.awaiting = false
            state.partial.removeAll(keepingCapacity: true)
        }
    }

    public var reportedNodeHeight: UInt64? {
        guard let current = unlockedEpoch else { return nil }
        return heights.withLock { !$0.closed && $0.epoch == current ? $0.value : nil }
    }
    public var lastBatchActivity: TimeInterval? {
        guard let current = unlockedEpoch else { return nil }
        return heights.withLock { !$0.closed && $0.epoch == current ? $0.activity : nil }
    }
    public var awaitingBatch: Bool {
        guard let current = unlockedEpoch else { return false }
        return heights.withLock { !$0.closed && $0.epoch == current ? $0.awaiting : false }
    }

    func receiveHeights(_ chunk: Data) {
        guard let current = unlockedEpoch else { return }
        heights.withLock { state in
            guard !state.closed, current >= state.epoch else { return }
            if current > state.epoch {
                state.epoch = current
                state.value = nil
                state.activity = nil
                state.awaiting = false
                state.partial.removeAll(keepingCapacity: true)
            }
            for byte in chunk {
                if byte == 10 {
                    if state.partial.count <= 9, state.partial.allSatisfy({ (48...57).contains($0) }),
                       state.partial.count == 1 || state.partial.first != 48,
                       let height = UInt64(String(decoding: state.partial, as: UTF8.self)), height <= 500_000_000 {
                        state.activity = ProcessInfo.processInfo.systemUptime
                        state.awaiting = height == 0
                        if height > 0 { state.value = height }
                    }
                    state.partial.removeAll(keepingCapacity: true)
                } else if state.partial.count <= 9 { state.partial.append(byte) }
            }
        }
    }

    public func invalidate() {
        session.cancel()
        resetHeights(for: generation.currentEpoch, closing: true)
    }

    // A queued pause must never run in a later generation.
    func pauseForSwitch(generation: UUID) async throws {
        let _: Empty = try await call("auto_refresh", ["enable": false, "period": 0],
                                      timeout: 360, expected: generation)
        let _: Empty = try await call("store", expected: generation)
    }

    func replaceTorNode(_ node: String, generation expected: UUID) async throws {
        guard Route.validOnion(node) else { throw EngineError.route }
        let nextEpoch = try generation.beginNodeSwitch(node, expected: expected)
        resetHeights(for: nextEpoch)
        try await applySelectedNode(node)
        generation.finishNodeSwitch()
    }

    // Monero 0.18.5.5 keeps the launch-time --proxy across set_daemon
    // calls and rejects a separate per-daemon proxy when one is configured.
    // The engine sandbox still permits only that Tor SOCKS listener.
    func applySelectedNode(_ node: String) async throws {
        try await perform("set_daemon", ["address": "http://" + node, "trusted": false, "ssl_support": "disabled"])
        resetHeights(for: generation.currentEpoch)
    }

    private func post(_ body: Data, access: Cancellation, timeout: Int, rotate: Bool, expected: UUID?) async throws -> Data {
        let request = Request(session: session, access: access)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !request.cancelled else { return continuation.resume(throwing: CancellationError()) }
                    if let expected, expected != sessionID {
                        return continuation.resume(throwing: WalletRPCError.invalidDraft)
                    }
                    if rotate {
                        let nextEpoch = generation.rotate()
                        resetHeights(for: nextEpoch)
                    }
                    let success = body.withUnsafeBytes { bytes in
                        wallet_transport_post(
                            port, username, password, tls.pin, tls.certificate,
                            bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, timeout,
                            { Request.get($0).cancelled },
                            { context, bytes, count in
                                let request = Request.get(context)
                                guard let bytes, count <= 64 * 1024 * 1024 - request.data.count else { return false }
                                request.data.append(bytes, count: count)
                                return true
                            },
                            Unmanaged.passUnretained(request).toOpaque()
                        )
                    }
                    if request.cancelled { continuation.resume(throwing: CancellationError()) }
                    else if success { continuation.resume(returning: request.data) }
                    else { continuation.resume(throwing: WalletRPCError.connection) }
                }
            }
        } onCancel: {
            request.task.cancel()
        }
    }

    func call<Response: Decodable>(_ method: String, _ params: [String: Any] = [:],
                                   timeout: Int = 120, expected: UUID? = nil) async throws -> Response {
        try Task.checkCancellation()
        let access = try generation.authorize(method, params: params)
        let id = UUID().uuidString
        let body = try JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params],
            options: [.withoutEscapingSlashes]
        )
        let rotate = ["create_wallet", "open_wallet", "close_wallet",
                      "restore_deterministic_wallet", "stop_wallet"].contains(method)
        let data = try await post(body, access: access, timeout: timeout, rotate: rotate, expected: expected)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let envelope = try? decoder.decode(RPCEnvelope<Response>.self, from: data),
              envelope.jsonrpc == "2.0", envelope.id == id else { throw WalletRPCError.response }
        guard !access.cancelled, !session.cancelled else { throw CancellationError() }
        if let failure = envelope.error {
            // on_open_wallet replaces the specific password code with -1.
            // Recognize only this fixed upstream string. Never display server text.
            if method == "open_wallet", failure.code == -1,
               failure.message == "Failed to open wallet : Invalid password." {
                throw WalletRPCError.server(-22)
            }
            throw WalletRPCError.server(failure.code)
        }
        guard let result = envelope.result else { throw WalletRPCError.response }
        return result
    }

    private struct Empty: Decodable {}
    func perform(_ method: String, _ params: [String: Any] = [:],
                 timeout: Int = 120) async throws {
        let _: Empty = try await call(method, params, timeout: timeout)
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

    // MARK: - Payment requests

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

    // MARK: - History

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
}

// MARK: - Errors

/// Intentionally omit RPC error messages. Some include user input, wallet
/// filenames, transaction details, or text supplied by the remote node.
public enum WalletRPCError: LocalizedError, Equatable, Sendable {
    case identity, connection, response, invalidName, invalidPassword, badSeed
    case invalidAddress, invalidURI, invalidAmount, invalidDraft, relayUnknown
    case server(Int)

    public var errorDescription: String? {
        switch self {
        case .identity: return "Couldn’t prepare the local wallet’s secure connection."
        case .connection: return "The local wallet service is unavailable. Check the connection and try again."
        case .response: return "Unexpected response from the local wallet service."
        case .invalidName: return "Choose a wallet name without path separators or a file extension."
        case .invalidPassword: return "Enter a nonempty password without null characters."
        case .badSeed: return "Check the recovery words, their order and the restore height."
        case .invalidAddress, .server(-2): return "Enter a valid Monero address for this network. Aliases are disabled."
        case .invalidURI, .server(-11): return "This Monero payment request is invalid or contains unsupported fields."
        case .invalidAmount, .server(-20), .server(-46): return "Enter a positive amount with up to 12 decimal places."
        case .invalidDraft: return "This transaction is no longer available. Review a new transaction."
        case .relayUnknown: return "The network may have received this payment. Check your history before sending again."
        case .server(-3): return "The node is busy. Try again shortly."
        case .server(-4), .server(-16): return "Couldn’t prepare the payment. Check synchronization, unlocked funds and the node."
        case .server(-5): return "Use an integrated address for payments that need a payment ID."
        case .server(-8): return "Check the transaction ID."
        case .server(-12), .server(-14), .server(-15): return "The selected account or address is no longer available."
        case .server(-13): return "Open a wallet first."
        case .server(-17), .server(-37): return "Insufficient unlocked funds to cover the payment and fee."
        case .server(-18): return "This payment is too large for one transaction. Try a smaller amount."
        case .server(-19): return "The node couldn’t provide enough decoys. Try another node."
        case .server(-21): return "A wallet with this name already exists."
        case .server(-22): return "The wallet password is incorrect."
        case .server(-24), .server(-25): return "The requested key is missing or invalid."
        case .server(-29): return "This operation requires a wallet with a spend key."
        case .server(-38): return "The wallet couldn’t reach its node."
        case .server(-43): return "This wallet does not have a deterministic recovery phrase."
        case .server(let code): return "The local wallet couldn’t complete this operation (code \(code))."
        }
    }
}
