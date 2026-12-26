import Foundation

public enum Chain: String, CaseIterable, Sendable {
    case main = "Mainnet", stage = "Stagenet"

    public var onions: [String] { self == .main ? Snapshot.mainOnions : Snapshot.stageOnions }
    // Starting point for the manual node editor and fixed-node tests.
    public var preferredOnion: String {
        if self == .stage, let stage = onions.first(where: { $0.hasPrefix("plowsoffjexmxalw") }) { return stage }
        return onions[0]
    }
    public var localPort: UInt16 { self == .main ? 18081 : 38081 }
    /// A display-only fallback during header download. Ignore old catalogs
    /// and implausible clocks. Never use this to set recovery or spend heights.
    public func estimatedHead(on date: Date = Date()) -> UInt64? {
        let pairs = self == .main ? Snapshot.mainCheckpoints : Snapshot.stageCheckpoints
        guard pairs.count >= 2 else { return nil }
        let age = date.timeIntervalSince1970 - Double(pairs[pairs.count - 2])
        guard age >= 0, age < 365 * 86_400 else { return nil }
        return pairs[pairs.count - 1] + UInt64(age / 120)
    }

    /// Round down and add a week of headroom. Never extrapolate beyond a
    /// checkpoint, even if the local clock is wrong.
    public func restoreHeight(on date: Date) -> UInt64 {
        let pairs = self == .main ? Snapshot.mainCheckpoints : Snapshot.stageCheckpoints
        for i in stride(from: pairs.count - 2, through: 0, by: -2) {
            if Double(pairs[i]) + 604800 < date.timeIntervalSince1970 { return pairs[i + 1] }
        }
        return 0
    }
}

public enum Route: Equatable, Sendable {
    case offline, local(UInt16), tor(String), automaticTor

    public var usesTor: Bool {
        switch self {
        case .tor, .automaticTor: return true
        case .offline, .local: return false
        }
    }

    public static func validOnion(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 62, parts[0].hasSuffix(".onion"),
              let port = UInt16(parts[1]), port > 0, String(port) == parts[1] else { return false }
        return parts[0].utf8.prefix(56).allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
    }

    func daemon(proxy: UInt16?) throws -> (arguments: [String], outgoing: UInt16?) {
        switch self {
        case .offline:
            return (["--offline"], nil)
        case .local(let port) where port > 0:
            return (["--daemon-address", "http://127.0.0.1:\(port)"], port)
        case .tor(let node) where Self.validOnion(node):
            guard let proxy, proxy > 0 else { throw EngineError.route }
            return (["--daemon-address", "http://\(node)", "--proxy", "127.0.0.1:\(proxy)"], proxy)
        default: throw EngineError.route
        }
    }

    public var title: String {
        switch self {
        case .offline: return "Offline"
        case .local: return "Local node"
        case .tor, .automaticTor: return "Tor"
        }
    }
}

public enum EngineError: LocalizedError {
    case route, noTorNode, engine, files, invalidName, duplicate, unavailable
    public var errorDescription: String? {
        switch self {
        case .route: return "Choose a v3 onion address and port, or your own local node."
        case .noTorNode: return "No synced node responded over Tor. Retry to check another selection, choose a node manually or open offline."
        case .engine: return "The private wallet service could not start. Check the app bundle and try again."
        case .files: return "The wallet folder is unavailable or has unsafe permissions."
        case .invalidName: return "Use 1–40 letters, numbers, spaces, hyphens or underscores."
        case .duplicate: return "This wallet name is already in use. Choose another."
        case .unavailable: return "Wallet unavailable. Lock and open it again."
        }
    }
}

public struct Vault: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40 && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || " -_".unicodeScalars.contains($0) }
    }

    public func folder(_ chain: Chain) -> URL { root.appendingPathComponent(chain.rawValue + "/Wallets") }

    public func names(_ chain: Chain) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder(chain).path)) ?? []
        return files.filter { $0.hasSuffix(".keys") }.map { String($0.dropLast(5)) }
            .filter(Self.validName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func validate(_ name: String, chain: Chain, creating: Bool) throws {
        guard Self.validName(name) else { throw EngineError.invalidName }
        let base = folder(chain).appendingPathComponent(name)
        for path in [base, base.appendingPathExtension("keys")] {
            if let attr = try? FileManager.default.attributesOfItem(atPath: path.path) {
                if creating { throw EngineError.duplicate }
                guard attr[.type] as? FileAttributeType == .typeRegular else { throw EngineError.files }
            }
        }
        if !creating && !names(chain).contains(name) { throw EngineError.unavailable }
    }

    /// Enroll in a fresh directory. Publish only a validated, closed pair.
    /// Neither a failed recovery nor regtest address sidecars enter the live vault.
    public func adopt(_ name: String, chain: Chain, from stage: Vault) throws {
        try validate(name, chain: chain, creating: true)
        try stage.validate(name, chain: chain, creating: false)
        let files = FileManager.default
        try files.createDirectory(at: folder(chain), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let source = stage.folder(chain).appendingPathComponent(name)
        let destination = folder(chain).appendingPathComponent(name)
        try files.linkItem(at: source, to: destination)
        do {
            try files.linkItem(at: source.appendingPathExtension("keys"), to: destination.appendingPathExtension("keys"))
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
    }
}
