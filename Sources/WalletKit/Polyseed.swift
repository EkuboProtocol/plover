import Foundation
import SeedBridge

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
