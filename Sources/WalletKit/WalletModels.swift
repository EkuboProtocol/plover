import Foundation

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
    public let label, baseAddress: String
    public let balance, unlockedBalance: UInt64
}

public struct WalletAddress: Decodable, Identifiable, Hashable, Sendable {
    public var id: UInt32 { addressIndex }
    public let addressIndex: UInt32
    public let label, address: String
    public let used: Bool
}

public struct WalletBalance: Decodable, Hashable, Sendable {
    public let balance, unlockedBalance, blocksToUnlock, timeToUnlock: UInt64
}

public struct WalletContact: Decodable, Identifiable, Hashable, Sendable {
    public var id: UInt64 { index }
    public let index: UInt64
    public let address, description: String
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

public struct WalletProof: Decodable, Hashable, Sendable {
    public let good, inPool: Bool
    public let received, confirmations: UInt64
}

public struct WalletIndex: Decodable, Hashable, Sendable {
    public let major, minor: UInt32
}

public struct WalletOutput: Decodable, Identifiable, Hashable, Sendable {
    public var id: String { pubkey }
    public let keyImage, txHash, pubkey: String
    public let blockHeight, amount: UInt64
    public let frozen, unlocked, spent: Bool
    public let subaddrIndex: WalletIndex
    public var addressIndex: UInt32 { subaddrIndex.minor }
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
