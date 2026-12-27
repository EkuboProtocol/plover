import Foundation
import CryptoKit
import CWalletTransport
import os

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

// Drafts cannot cross a wallet change, node change or lock/unlock boundary.
private final class WalletGeneration: @unchecked Sendable {
    private enum Phase { case unlocked, locking, locked, unlocking, switchingNode }
    private let lock = NSLock()
    private var token = UUID()
    private var phase = Phase.unlocked
    private var watchWallet: String?
    private var replacement: String?
    private var access = Cancellation()

    var id: UUID { lock.withLock { token } }
    var unlockedID: UUID? { lock.withLock { phase == .unlocked ? token : nil } }
    var selectedReplacement: String? { lock.withLock { replacement } }
    func rotate() { lock.withLock { token = UUID() } }

    // Called under lock. Revoke even in-flight and queued requests.
    private func revokeAccess() {
        access.cancel()
        access = Cancellation()
        token = UUID()
    }

    func beginTransition(locking: Bool, watchWallet: String?) throws {
        try lock.withLock {
            guard (locking && phase == .unlocked) ||
                    (!locking && phase == .locked && self.watchWallet == watchWallet) else {
                throw WalletRPCError.backgroundLocked
            }
            self.watchWallet = watchWallet
            revokeAccess()
            phase = locking ? .locking : .unlocking
        }
    }

    func finishTransition(locked: Bool) {
        lock.withLock {
            if !locked { watchWallet = nil }
            phase = locked ? .locked : .unlocked
        }
    }

    func beginNodeSwitch(_ node: String, expected: UUID) throws {
        try lock.withLock {
            guard phase == .unlocked, token == expected else { throw WalletRPCError.backgroundLocked }
            revokeAccess()
            replacement = node
            phase = .switchingNode
        }
    }

    func authorize(_ method: String, params: [String: Any]) throws -> Cancellation {
        try lock.withLock {
            if method == "set_daemon" {
                guard phase == .switchingNode || (phase == .unlocking && watchWallet != nil),
                      let replacement, params["address"] as? String == "http://" + replacement,
                      params["trusted"] as? Bool == false, params["ssl_support"] as? String == "disabled",
                      params.count == 3 else { throw WalletRPCError.backgroundLocked }
                return access
            }
            switch phase {
            case .unlocked:
                guard method != "start_background_sync", method != "stop_background_sync" else {
                    throw WalletRPCError.backgroundLocked
                }
            case .locking:
                guard method == "start_background_sync" else { throw WalletRPCError.backgroundLocked }
            case .locked:
                let scanner = ["get_height", "auto_refresh", "refresh", "store", "stop_wallet", "close_wallet"]
                guard scanner.contains(method) else { throw WalletRPCError.backgroundLocked }
            case .switchingNode:
                throw WalletRPCError.backgroundLocked
            case .unlocking:
                if let watchWallet {
                    guard method == "open_wallet", params["filename"] as? String == watchWallet else {
                        throw WalletRPCError.backgroundLocked
                    }
                } else {
                    guard method == "stop_background_sync" else { throw WalletRPCError.backgroundLocked }
                }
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

/// Only talks to the local wallet process. The API deliberately has no remote
/// endpoint option. A separate wallet process owns all daemon connections.
public final class WalletRPC: Sendable {
    private let port: UInt16
    private let username: String
    private let password: String
    private let tls: WalletTLS
    private let queue = DispatchQueue(label: "wallet.local.rpc", qos: .userInitiated)
    private let session = Cancellation()
    let signingAllowed: Bool
    private let generation = WalletGeneration()
    var sessionID: UUID { generation.id }
    var unlockedGeneration: UUID? { session.cancelled ? nil : generation.unlockedID }

    public init(port: UInt16, username: String, password: String, tls: WalletTLS, signingAllowed: Bool = false) {
        self.port = port
        self.username = username
        self.password = password
        self.tls = tls
        self.signingAllowed = signingAllowed
    }

    // Zero marks a pull attempt. Positive heights mark a batch response.
    // These are display hints only, never evidence that a scan completed.
    private let heights = OSAllocatedUnfairLock(initialState: (
        value: UInt64?.none, partial: Data(), activity: TimeInterval?.none, awaiting: false
    ))
    public var reportedNodeHeight: UInt64? { heights.withLock { $0.value } }
    public var lastBatchActivity: TimeInterval? { heights.withLock { $0.activity } }
    public var awaitingBatch: Bool { heights.withLock { $0.awaiting } }

    func receiveHeights(_ chunk: Data) {
        heights.withLock { state in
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

    public func invalidate() { session.cancel() }

    // A queued pause must never run in a later (e.g. locked) generation.
    func pauseForSwitch(generation: UUID) async throws {
        let _: Empty = try await call("auto_refresh", ["enable": false, "period": 0],
                                      timeout: 360, expected: generation)
        let _: Empty = try await call("store", expected: generation)
    }

    func replaceTorNode(_ node: String, generation expected: UUID) async throws {
        guard Route.validOnion(node) else { throw EngineError.route }
        try generation.beginNodeSwitch(node, expected: expected)
        try await applySelectedNode()
        generation.finishTransition(locked: false)
    }

    // Monero 0.18.5.5 keeps the launch-time --proxy across set_daemon
    // calls and rejects a separate per-daemon proxy when one is configured.
    // The engine sandbox still permits only that Tor SOCKS listener.
    func applySelectedNode() async throws {
        guard let node = generation.selectedReplacement else { return }
        try await perform("set_daemon", ["address": "http://" + node, "trusted": false, "ssl_support": "disabled"])
        heights.withLock { state in
            state.value = nil
            state.activity = nil
            state.awaiting = false
            state.partial = Data()
        }
    }

    func transitionBackground(locking: Bool, watchWallet: String? = nil,
                              operation: () async throws -> Void) async throws {
        do {
            try generation.beginTransition(locking: locking, watchWallet: watchWallet)
            try await operation()
            try Task.checkCancellation()
            guard !session.cancelled else { throw CancellationError() }
            generation.finishTransition(locked: locking)
        } catch WalletRPCError.server(-22) where !locking {
            // wallet2 verifies the password before recovering spend authority.
            generation.finishTransition(locked: true)
            throw WalletRPCError.server(-22)
        } catch {
            // Any other failure leaves the engine's state uncertain. The owner
            // must shut down the engine and start a new session.
            invalidate()
            throw error
        }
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
                    if rotate { generation.rotate() }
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
        let rotate = ["create_wallet", "open_wallet", "close_wallet", "generate_from_keys",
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

/// Intentionally omit RPC error messages. Some include user input, wallet
/// filenames, transaction details, or text supplied by the remote node.
public enum WalletRPCError: LocalizedError, Equatable, Sendable {
    case identity, connection, response, invalidName, invalidPassword, badSeed, keyMismatch
    case invalidAddress, invalidURI, invalidAmount, invalidDraft, relayUnknown
    case offlineOnly, invalidTransferFile, fingerprintMismatch, backgroundLocked
    case server(Int)

    public var errorDescription: String? {
        switch self {
        case .identity: return "Couldn’t prepare the local wallet’s secure connection."
        case .connection: return "The local wallet service is unavailable. Check the connection and try again."
        case .response: return "Unexpected response from the local wallet service."
        case .invalidName: return "Choose a wallet name without path separators or a file extension."
        case .invalidPassword: return "Enter a nonempty password without null characters."
        case .badSeed: return "Check the recovery words, their order and the restore height."
        case .keyMismatch: return "Check that the primary address and private keys belong to the same wallet and network."
        case .invalidAddress, .server(-2): return "Enter a valid Monero address for this network. Aliases are disabled."
        case .invalidURI, .server(-11): return "This Monero payment request is invalid or contains unsupported fields."
        case .invalidAmount, .server(-20), .server(-46): return "Enter a positive amount with up to 12 decimal places."
        case .invalidDraft: return "This transaction is no longer available. Review a new transaction."
        case .relayUnknown: return "The network may have received this payment. Check your history before sending again."
        case .offlineOnly: return "Open the wallet in Offline mode to sign a file."
        case .backgroundLocked: return "Unlock the wallet to use this operation."
        case .invalidTransferFile, .server(-39), .server(-40):
            return "Check the file and wallet. Choose an encrypted Monero file for a single payment."
        case .fingerprintMismatch: return "The file fingerprint does not match the offline signer."
        case .server(-42): return "Couldn’t sign this transfer. Check the source wallet and file."
        case .server(-3): return "The node is busy. Try again shortly."
        case .server(-4), .server(-16): return "Couldn’t prepare the payment. Check synchronization, unlocked funds and the node."
        case .server(-5): return "Use an integrated address for payments that need a payment ID."
        case .server(-8): return "Check the transaction ID."
        case .server(-9): return "Check the signature."
        case .server(-10): return "This output has no usable key image."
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
