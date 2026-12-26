import Foundation
import CryptoKit

/// Native Monero binary files. No plaintext address or amount is added to
/// either file. The unsigned set carries outputs and the signed set carries
/// key images so this flow never enables the trusted-daemon RPC methods.
public struct WalletUnsigned: Sendable {
    public let file: Data
    public let amount, fee: UInt64
}

public struct WalletSigningRequest: Sendable {
    public let destination: WalletDestination
    public let fee, changeAmount: UInt64
    public let changeAddress: String
    public let ringSize: UInt32
    fileprivate let file: Data
    fileprivate let owner: UUID
}

public struct WalletSigned: Sendable {
    public let file: Data
    public let txid: String
    public var fingerprint: String { WalletFile.fingerprint(of: file) }
}

public enum WalletFile {
    public static let maxSize = 16 * 1024 * 1024

    public static func fingerprint(of data: Data) -> String {
        hex(Data(SHA256.hash(data: data)))
    }

    public static func validate(_ file: Data, signed: Bool) throws {
        // Only the current encrypted v5 format is supported.
        let magic = signed ? "Monero signed tx set\u{05}" : "Monero unsigned tx set\u{05}"
        guard file.count <= maxSize, file.count > magic.utf8.count, file.starts(with: magic.utf8) else {
            throw WalletRPCError.invalidTransferFile
        }
    }

    static func hex(_ data: Data) -> String {
        let alphabet = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count * 2)
        for byte in data {
            bytes.append(alphabet[Int(byte >> 4)])
            bytes.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func binary(_ hex: String, signed: Bool) throws -> Data {
        guard hex.utf8.count <= 2 * maxSize, hex.utf8.count.isMultiple(of: 2) else {
            throw WalletRPCError.invalidTransferFile
        }
        var output = Data(capacity: hex.utf8.count / 2)
        var high: UInt8?
        for digit in hex.utf8 {
            let nibble: UInt8
            switch digit {
            case 48...57: nibble = digit - 48
            case 97...102: nibble = digit - 87
            default: throw WalletRPCError.invalidTransferFile
            }
            if let first = high {
                output.append((first << 4) | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        try validate(output, signed: signed)
        return output
    }
}

extension WalletRPC {
    public func prepareUnsignedTransfer(account: UInt32, destination: WalletDestination) async throws -> WalletUnsigned {
        let owner = sessionID
        guard destination.amount > 0 else { throw WalletRPCError.invalidAmount }
        try await requireAddress(destination.address)
        struct Result: Decodable { let unsignedTxset: String; let amount, fee: UInt64 }
        let recipients: [[String: Any]] = [["address": destination.address, "amount": destination.amount]]
        let result: Result = try await call("transfer", [
            "account_index": account, "destinations": recipients, "do_not_relay": true
        ], expected: owner)
        guard result.amount == destination.amount, result.fee > 0,
              !result.amount.addingReportingOverflow(result.fee).overflow else { throw WalletRPCError.response }
        let file = try WalletFile.binary(result.unsignedTxset, signed: false)
        return WalletUnsigned(file: file, amount: result.amount, fee: result.fee)
    }

    public func describeTransfer(_ file: Data) async throws -> WalletSigningRequest {
        guard signingAllowed else { throw WalletRPCError.offlineOnly }
        let owner = sessionID
        try WalletFile.validate(file, signed: false)
        struct Description: Decodable {
            let recipients: [WalletDestination]
            let fee, amountIn, amountOut, changeAmount, unlockTime: UInt64
            let changeAddress: String
            let ringSize: UInt32
        }
        struct Result: Decodable { let desc: [Description] }
        let result: Result = try await call("describe_transfer", ["unsigned_txset": WalletFile.hex(file)], expected: owner)
        guard result.desc.count == 1, let tx = result.desc.first,
              tx.recipients.count == 1, let recipient = tx.recipients.first,
              tx.ringSize == 16, tx.unlockTime == 0,
              tx.fee > 0, tx.amountIn >= tx.amountOut, tx.fee == tx.amountIn - tx.amountOut,
              tx.amountOut > tx.changeAmount, tx.amountOut - tx.changeAmount == recipient.amount else {
            throw WalletRPCError.invalidTransferFile
        }
        try await requireAddress(recipient.address)
        if tx.changeAmount > 0 {
            // Require change to a known account in the signing wallet.
            let mine = try await accounts()
            guard mine.contains(where: { $0.baseAddress == tx.changeAddress }) else {
                throw WalletRPCError.invalidTransferFile
            }
        }
        return WalletSigningRequest(destination: recipient, fee: tx.fee, changeAmount: tx.changeAmount,
                                    changeAddress: tx.changeAddress, ringSize: tx.ringSize, file: file, owner: owner)
    }

    public func signTransfer(_ request: WalletSigningRequest) async throws -> WalletSigned {
        guard signingAllowed else { throw WalletRPCError.offlineOnly }
        struct Result: Decodable { let signedTxset: String; let txHashList: [String] }
        let result: Result = try await call("sign_transfer", [
            "unsigned_txset": WalletFile.hex(request.file), "export_raw": false, "get_tx_keys": false
        ], expected: request.owner)
        guard result.txHashList.count == 1, let txid = result.txHashList.first,
              Self.isKey(txid) else { throw WalletRPCError.response }
        let file = try WalletFile.binary(result.signedTxset, signed: true)
        return WalletSigned(file: file, txid: txid)
    }

    /// describe_transfer supports unsigned files only. Require the SHA-256
    /// displayed on the signer, and submit exactly the bytes that were checked.
    public func submitTransfer(_ file: Data, expectedFingerprint: String) async throws -> String {
        try WalletFile.validate(file, signed: true)
        guard WalletFile.fingerprint(of: file) == expectedFingerprint.lowercased() else {
            throw WalletRPCError.fingerprintMismatch
        }
        struct Result: Decodable { let txHashList: [String] }
        do {
            let result: Result = try await call("submit_transfer", ["tx_data_hex": WalletFile.hex(file)])
            guard result.txHashList.count == 1, let txid = result.txHashList.first,
                  Self.isKey(txid) else { throw WalletRPCError.relayUnknown }
            return txid
        } catch WalletRPCError.server(-40) {
            throw WalletRPCError.invalidTransferFile
        } catch {
            throw WalletRPCError.relayUnknown
        }
    }
}

extension WalletFile {
    private static func check(_ url: URL) throws {
        guard url.isFileURL else { throw WalletRPCError.invalidTransferFile }
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .isUbiquitousItemKey]
        let values = try url.resourceValues(forKeys: keys)
        guard values.volumeIsLocal == true, values.isUbiquitousItem != true else {
            throw WalletRPCError.invalidTransferFile
        }
    }

    public static func read(_ url: URL, signed: Bool) throws -> Data {
        try check(url)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WalletRPCError.invalidTransferFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size > 0, attributes.st_size <= WalletFile.maxSize,
              let data = try handle.read(upToCount: WalletFile.maxSize + 1), data.count == attributes.st_size else {
            throw WalletRPCError.invalidTransferFile
        }
        try validate(data, signed: signed)
        return data
    }

    public static func write(_ data: Data, signed: Bool, to url: URL) throws {
        try validate(data, signed: signed)
        try check(url.deletingLastPathComponent())
        let descriptor = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw WalletRPCError.invalidTransferFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
}
