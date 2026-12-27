import CWalletTransport
import Foundation
import os
import Security

// MARK: - Network and Vault

public enum Chain: String, CaseIterable, Sendable {
    case main = "Mainnet", stage = "Stagenet"

    public var onions: [String] { self == .main ? Snapshot.mainOnions : Snapshot.stageOnions }
    // Starting point for the manual node editor and fixed-node tests.
    public var preferredOnion: String {
        if self == .stage, let stage = onions.first(where: { $0.hasPrefix("plowsoffjexmxalw") }) { return stage }
        return onions[0]
    }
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
    case offline, tor(String), automaticTor

    public var usesTor: Bool {
        switch self {
        case .tor, .automaticTor: return true
        case .offline: return false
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
        case .tor(let node) where Self.validOnion(node):
            guard let proxy, proxy > 0 else { throw EngineError.route }
            return (["--daemon-address", "http://\(node)", "--proxy", "127.0.0.1:\(proxy)"], proxy)
        default: throw EngineError.route
        }
    }

    public var title: String {
        switch self {
        case .offline: return "Offline"
        case .tor, .automaticTor: return "Tor"
        }
    }
}

public enum EngineError: LocalizedError {
    case route, noTorNode, engine, files, invalidName, duplicate, unavailable
    public var errorDescription: String? {
        switch self {
        case .route: return "Choose a v3 onion address and port."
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

// MARK: - Tor Service

/// Runs one private Tor client for the lifetime of an unlocked session.
/// The app reuses its Tor data directory so Tor can retain its entry guards.
public actor TorService {
    public enum Failure: LocalizedError {
        case busy, directory, launch, disconnected, timedOut

        public var errorDescription: String? {
            switch self {
            case .busy: return "Tor is already starting or stopping."
            case .directory: return "Could not secure the Tor data folder."
            case .launch: return "Could not launch the bundled Tor client."
            case .disconnected: return "Tor stopped before connecting."
            case .timedOut: return "Tor could not connect in time. Check your connection and retry."
            }
        }
    }

    private let executable: URL
    private let dataDirectory: URL
    private var child: Process?
    private var shutdown: Task<Void, Never>?

    public init(executable: URL, dataDirectory: URL) {
        self.executable = executable
        self.dataDirectory = dataDirectory
    }

    public var isRunning: Bool { child?.isRunning == true && shutdown == nil }

    /// The port is assigned by the OS to the bundled client itself. Never
    /// adopt a preexisting SOCKS service on a known or guessed port.
    public func start(progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> UInt16 {
        try Task.checkCancellation()
        guard !isRunning, shutdown == nil else { throw Failure.busy }
        try prepareDirectory()

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = dataDirectory
        process.environment = ["HOME": dataDirectory.path, "LC_ALL": "C"]
        process.arguments = Self.arguments(directory: dataDirectory)
        // Read both configuration files from an empty stdin. Never inherit
        // a system torrc, user proxies, controller, exit policy or log target.
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let status = OSAllocatedUnfairLock(initialState: TorBootstrap())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            status.withLock { $0.consume(chunk) }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw Failure.launch
        }
        child = process
        let deadline = ContinuousClock.now + .seconds(120)
        var lastProgress = -1
        do {
            while .now < deadline {
                try Task.checkCancellation()
                guard child === process, isRunning else { throw Failure.disconnected }
                let (percent, port) = status.withLock { ($0.percent, $0.port) }
                if percent != lastProgress {
                    progress(percent)
                    lastProgress = percent
                }
                if percent == 100, let port { return port }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.timedOut
        } catch {
            if child === process { await stop() }
            throw error
        }
    }

    public func stop() async {
        if let shutdown { return await shutdown.value }
        guard let process = child else { return }
        child = nil
        // Cleanup must also complete if the calling task was cancelled.
        let task = Task.detached {
            guard process.isRunning else { return }
            process.terminate()
            for _ in 0..<40 {
                if !process.isRunning { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            for _ in 0..<20 {
                if !process.isRunning { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        shutdown = task
        await task.value
        shutdown = nil
    }

    deinit {
        if let child, child.isRunning { child.terminate() }
    }

    private func prepareDirectory() throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let attributes = try manager.attributesOfItem(atPath: dataDirectory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700
            else { throw Failure.directory }
        } catch {
            throw Failure.directory
        }
    }

    static func arguments(directory: URL) -> [String] {
        [
            "--defaults-torrc", "-", "-f", "-",
            "--ClientOnly", "1", "--DataDirectory", directory.path,
            "--SocksPort", "127.0.0.1:auto OnionTrafficOnly IsolateDestAddr IsolateDestPort IsolateSOCKSAuth",
            "--SafeSocks", "1", "--SafeLogging", "1", "--Log", "notice stdout",
            "--AvoidDiskWrites", "1",
            "--__OwningControllerProcess", String(getpid())
        ]
    }
}

/// Retain only the numeric bootstrap state and at most one partial notice.
/// Keep draining the pipe after bootstrap so Tor never blocks on a log write.
struct TorBootstrap {
    private var partial = Data()
    private(set) var port: UInt16?
    private(set) var percent = 0

    mutating func consume(_ chunk: Data) {
        guard percent != 100 || port == nil else { return }
        partial.append(chunk)
        while let end = partial.firstIndex(of: 10) {
            let line = String(decoding: partial[..<end], as: UTF8.self)
            partial.removeSubrange(...end)
            if let range = line.range(of: "[notice] Opened Socks listener connection (ready) on 127.0.0.1:"),
               let value = UInt16(line[range.upperBound...]), value > 0 {
                port = value
            } else if let range = line.range(of: "[notice] Bootstrapped "),
                      let end = line[range.upperBound...].firstIndex(of: "%"),
                      let value = Int(line[range.upperBound..<end]), value > percent, value <= 100 {
                percent = value
            }
        }
        if partial.count > 4096 || (percent == 100 && port != nil) { partial.removeAll() }
    }
}

// MARK: - Tor Node Selection

/// A node's public status is a hint for choosing a connection and displaying
/// progress. Only wallet2 processes blocks and establishes scan completion.
package enum TorNodeSelection {
    private static let sampleLimit = 3

    private struct Info: Decodable {
        let status: String
        let nettype: String
        let height: UInt64
        let target_height: UInt64
        let synchronized: Bool
        let offline: Bool?
        let busy_syncing: Bool?
        let untrusted: Bool?
    }

    package static func candidates(_ chain: Chain, skipping: String?) -> [String] {
        // Do not keep network activity, node histories or timing profiles on disk.
        Array(Set(chain.onions).filter { $0 != skipping && Route.validOnion($0) }.shuffled().prefix(sampleLimit))
    }

    private struct Reply: Sendable {
        let node: String
        let height: UInt64?
        let elapsed: Duration
    }

    private struct Sample {
        let node: String
        var height: UInt64
        let first: Duration
        var repeatTime: Duration?
    }

    private static func validHeight(_ response: Data?, chain: Chain) -> UInt64? {
        guard let response, response.count <= 16_384,
              let info = try? JSONDecoder().decode(Info.self, from: response),
              info.status == "OK", info.nettype == chain.rawValue.lowercased(),
              info.synchronized, info.offline != true, info.busy_syncing != true, info.untrusted != true,
              (1...500_000_000).contains(info.height), info.height >= chain.restoreHeight(on: Date()),
              info.target_height <= info.height + 2 else { return nil }
        return info.height
    }

    private static func fastest(_ samples: [Sample]) -> Sample? {
        var choices = samples.sorted { $0.height < $1.height }
        if choices.count == 3 {
            // Prefer a pair that agrees to within two blocks over a lone
            // outlier. Agreement is a routing hint, never proof of the tip.
            let middle = choices[1].height
            let lowMatches = middle - choices[0].height <= 2
            let highMatches = choices[2].height - middle <= 2
            if lowMatches != highMatches { choices.remove(at: lowMatches ? 2 : 0) }
        }
        return choices.min { a, b in
            // The first request includes Tor circuit setup. A repeat request
            // better approximates the route's latency during a long scan.
            if let x = a.repeatTime, let y = b.repeatTime, x != y { return x < y }
            if (a.repeatTime == nil) != (b.repeatTime == nil) { return a.repeatTime != nil }
            return a.first < b.first
        }
    }

    package static func select(chain: Chain, candidates: [String],
                               fetch: @escaping @Sendable (String) async throws -> Data?)
        async throws -> (node: String, height: UInt64) {
        try Task.checkCancellation()
        let catalog = Set(chain.onions)
        var seen = Set<String>()
        let eligible = candidates.filter {
            catalog.contains($0) && Route.validOnion($0) && seen.insert($0).inserted
        }.prefix(sampleLimit)
        guard !eligible.isEmpty else { throw EngineError.noTorNode }
        let probe: @Sendable (String) async throws -> Reply = { node in
            try Task.checkCancellation()
            let start = ContinuousClock.now
            let data: Data?
            do { data = try await fetch(node) }
            catch is CancellationError { throw CancellationError() }
            catch { data = nil }
            let elapsed = start.duration(to: .now)
            try Task.checkCancellation()
            return Reply(node: node, height: validHeight(data, chain: chain), elapsed: elapsed)
        }

        let selection = try await withThrowingTaskGroup(of: Reply?.self) { group in
            // Both rounds share one deadline. Stop early once every node has
            // finished, or two seconds after the first usable status. A nil
            // event is a deadline, not a failed request.
            defer { group.cancelAll() }
            let limit = ContinuousClock.now + .seconds(10)
            var deadline = limit
            group.addTask { try await Task.sleep(until: limit, clock: .continuous); return nil }
            for node in eligible {
                try Task.checkCancellation()
                group.addTask { try await probe(node) }
            }
            var pending = eligible.count
            var samples = [String: Sample]()
            while pending > 0, let event = try await group.next(), let reply = event {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { break }
                pending -= 1
                let node = reply.node
                guard let height = reply.height else {
                    // An explicit failure on the repeat invalidates the first
                    // response. A repeat still pending at cutoff can fall back.
                    samples.removeValue(forKey: node)
                    continue
                }
                if samples[node] != nil {
                    samples[node]?.height = height
                    samples[node]?.repeatTime = reply.elapsed
                    continue
                }
                samples[node] = Sample(node: node, height: height, first: reply.elapsed)
                guard eligible.count > 1 else { break }
                if deadline == limit {
                    let cutoff = ContinuousClock.now + .seconds(2)
                    if cutoff < limit {
                        deadline = cutoff
                        group.addTask { try await Task.sleep(until: cutoff, clock: .continuous); return nil }
                    }
                }
                pending += 1
                group.addTask { try await probe(node) }
            }
            return fastest(Array(samples.values))
        }
        try Task.checkCancellation()
        guard let selection else { throw EngineError.noTorNode }
        return (selection.node, selection.height)
    }
}

/// The only outgoing socket permitted for this fixed public status request
/// connects to the current session's Tor listener on loopback.
package final class TorStatusRequest: @unchecked Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    // Accessed only by the synchronous libcurl callback on the worker thread.
    private var data = Data()
    private init() {}

    package static func fetch(node: String, proxy: UInt16) async throws -> Data? {
        guard proxy > 0, Route.validOnion(node) else { throw EngineError.route }
        let request = TorStatusRequest()
        let result: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let ok = wallet_node_info(proxy, node, 10, { opaque in
                        guard let opaque else { return true }
                        return Unmanaged<TorStatusRequest>.fromOpaque(opaque).takeUnretainedValue()
                            .cancelled.withLock { $0 }
                    }, { opaque, bytes, count in
                        guard let opaque, let bytes else { return false }
                        let probe = Unmanaged<TorStatusRequest>.fromOpaque(opaque).takeUnretainedValue()
                        guard count >= 0, count <= 16_384 - probe.data.count else { return false }
                        probe.data.append(bytes, count: count)
                        return true
                    }, Unmanaged.passUnretained(request).toOpaque())
                    continuation.resume(returning: ok ? request.data : nil)
                }
            }
        } onCancel: {
            request.cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return result
    }
}

// MARK: - Backend

/// An instance can start exactly one session. Full close revokes the RPC client and
/// closes its supervisor pipe, even if a refresh is currently blocked on Tor.
public actor Backend {
    private let binaries: URL
    private let vault: Vault
    public private(set) var selectedOnion: String?
    public private(set) var initialNodeHeight: UInt64?
    private var tor: TorService?
    private var torSession: (chain: Chain, port: UInt16)?
    private var choosing = false
    private var guardian: Process?
    private var lifeline: FileHandle?
    private var rpc: WalletRPC?
    private var started = false
    private var closed = false
    private let session: URL

    public init(binaries: URL, vault: Vault) {
        self.binaries = binaries
        self.vault = vault
        session = vault.root.appendingPathComponent("Sessions/\(UUID().uuidString)")
    }

    public func start(chain: Chain, route: Route, skippingOnion: String? = nil,
                      progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> WalletRPC {
        try await start(chain: chain, route: route, loopbackPort: nil, skippingOnion: skippingOnion, progress: progress)
    }

    #if DEBUG
    /// Debug/test-only seam for isolated fakechain regtest. Public Route has no local node option.
    package func startLoopbackTest(chain: Chain = .main, port: UInt16) async throws -> WalletRPC {
        guard port > 0 else { throw EngineError.route }
        return try await start(chain: chain, route: .offline, loopbackPort: port, skippingOnion: nil, progress: { _ in })
    }
    #endif

    private func start(chain: Chain, route: Route, loopbackPort: UInt16?, skippingOnion: String?,
                       progress: @escaping @Sendable (Int) -> Void) async throws -> WalletRPC {
        guard !started, !closed else { throw EngineError.unavailable }
        started = true
        do {
            let ringDB = vault.root.appendingPathComponent("Rings")
            let folder = vault.folder(chain)
            let files = FileManager.default
            for dir in [vault.root, folder, ringDB, session] {
                try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let attr = try files.attributesOfItem(atPath: dir.path)
                guard attr[.type] as? FileAttributeType == .typeDirectory,
                      (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw EngineError.files }
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
            var resolvedDaemon: (arguments: [String], outgoing: UInt16?)?
            var debugHeights = route != .offline
            #if DEBUG
            if let loopbackPort {
                resolvedDaemon = (["--daemon-address", "http://127.0.0.1:\(loopbackPort)"], loopbackPort)
                debugHeights = true
            }
            #endif
            if resolvedDaemon == nil {
                var proxy: UInt16?
                var resolved = route
                if route.usesTor {
                    if case .tor(let node) = route, !Route.validOnion(node) { throw EngineError.route }
                    let client = TorService(executable: binaries.appendingPathComponent("tor"),
                                            dataDirectory: vault.root.appendingPathComponent("Tor"))
                    tor = client
                    let port = try await client.start(progress: progress)
                    proxy = port
                    if route == .automaticTor {
                        let candidates = TorNodeSelection.candidates(chain, skipping: skippingOnion)
                        let selection = try await TorNodeSelection.select(chain: chain, candidates: candidates) { node in
                            try await TorStatusRequest.fetch(node: node, proxy: port)
                        }
                        resolved = .tor(selection.node)
                        initialNodeHeight = selection.height
                    }
                    guard await client.isRunning, case .tor(let selected) = resolved else { throw EngineError.route }
                    selectedOnion = selected
                    torSession = (chain, port)
                }
                try Task.checkCancellation()
                guard !closed else { throw CancellationError() }
                resolvedDaemon = try resolved.daemon(proxy: proxy)
            }
            guard let daemon = resolvedDaemon else { throw EngineError.route }
            let tls = try await WalletTLS.make(in: session)
            defer { tls.removeFiles() }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            let port = try Self.availablePort()
            // One ephemeral login per engine. Never persist it or pass it in argv.
            var random = Data(count: 32)
            defer { random.resetBytes(in: random.indices) }
            let status = random.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
            }
            guard status == errSecSuccess else { throw WalletRPCError.identity }
            let password = random.map { String(format: "%02x", $0) }.joined()
            let process = Process()
            process.executableURL = binaries.appendingPathComponent("guardian")
            process.currentDirectoryURL = session
            process.environment = ["HOME": session.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.arguments = ["-p", Self.profile(port: port, outgoing: daemon.outgoing),
                                 binaries.appendingPathComponent("monero-wallet-rpc").path,
                                 "--wallet-dir", folder.path, "--rpc-bind-ip", "127.0.0.1",
                                 "--rpc-bind-port", String(port), "--config-file", "/dev/stdin",
                                 "--daemon-ssl", "disabled", "--untrusted-daemon", "--no-dns",
                                 "--no-initial-sync", "--non-interactive", "--log-file", "/dev/null",
                                 "--max-concurrency", String(min(8, ProcessInfo.processInfo.activeProcessorCount)),
                                 "--shared-ringdb-dir", ringDB.path] + tls.rpcArguments
                + daemon.arguments + (chain == .stage ? ["--stagenet"] : [])
                + (debugHeights ? ["--log-level", "wallet.wallet2:DEBUG"] : [])
            let client = WalletRPC(port: port, username: "plover", password: password, tls: tls)
            let heights = Pipe()
            heights.fileHandleForReading.readabilityHandler = { [weak client] handle in
                let chunk = handle.availableData
                if chunk.isEmpty { handle.readabilityHandler = nil }
                else { client?.receiveHeights(chunk) }
            }
            let input = Pipe()
            process.standardInput = input
            process.standardOutput = heights
            process.standardError = FileHandle.nullDevice
            try process.run()
            guardian = process
            lifeline = input.fileHandleForWriting
            try input.fileHandleForWriting.write(contentsOf: Data("rpc-login=plover:\(password)\n".utf8))
            rpc = client
            for _ in 0..<100 {
                try Task.checkCancellation()
                guard !closed, process.isRunning else { throw EngineError.engine }
                if let _ = try? await client.version() {
                    try await client.autoRefresh(false)
                    guard !closed else { throw CancellationError() }
                    return client
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw EngineError.engine
        } catch {
            await stop()
            throw error
        }
    }

    /// Only this backend can issue a choice. Lock, wallet change and a
    /// successful node switch all invalidate the previous RPC generation.
    public struct TorChoice: Sendable {
        public let node: String
        public let height: UInt64
        fileprivate let generation: UUID
    }

    /// Compare a fresh sample without pausing the active download or touching
    /// the wallet. The current onion is excluded even for manual connections.
    public func selectReplacement() async throws -> TorChoice {
        guard !choosing, !closed, let torSession, let selectedOnion,
              let rpc, let generation = rpc.unlockedGeneration else { throw EngineError.route }
        choosing = true
        defer { choosing = false }
        guard await isRunning, !closed else { throw EngineError.engine }
        let candidates = TorNodeSelection.candidates(torSession.chain, skipping: selectedOnion)
        let selection = try await TorNodeSelection.select(chain: torSession.chain, candidates: candidates) { node in
            try await TorStatusRequest.fetch(node: node, proxy: torSession.port)
        }
        try Task.checkCancellation()
        guard !closed, rpc.unlockedGeneration == generation else { throw CancellationError() }
        return TorChoice(node: selection.node, height: selection.height, generation: generation)
    }

    /// The caller suspends foreground wallet work during this operation and
    /// resumes its refresh timer afterwards, including on pre-switch failure.
    public func switchTorNode(_ choice: TorChoice) async throws {
        guard !choosing, !closed, let torSession, let rpc, let current = selectedOnion,
              current != choice.node, rpc.unlockedGeneration == choice.generation,
              Route.validOnion(choice.node), torSession.chain.onions.contains(choice.node)
        else { throw EngineError.route }
        choosing = true
        defer { choosing = false }
        guard await isRunning, !closed else { throw EngineError.engine }
        try await rpc.pauseForSwitch(generation: choice.generation)
        guard await isRunning, !closed else { throw EngineError.engine }
        try Task.checkCancellation()
        guard rpc.unlockedGeneration == choice.generation else { throw CancellationError() }
        do {
            try await rpc.replaceTorNode(choice.node, generation: choice.generation)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            selectedOnion = choice.node
            initialNodeHeight = choice.height
        } catch {
            // A lost response may mean the daemon already changed. Never
            // show the previous route or continue an ambiguous session.
            await stop()
            throw EngineError.engine
        }
    }

    // Ask the kernel for a free port immediately before launch. The transport
    // still pins the new key in case another listener binds it before us.
    private static func availablePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw EngineError.engine }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let ok = withUnsafeMutablePointer(to: &address) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard ok, address.sin_port != 0 else { throw EngineError.engine }
        return UInt16(bigEndian: address.sin_port)
    }

    public static func profile(port: UInt16, outgoing: UInt16?) -> String {
        // Only numeric UInt16 values are interpolated. Fail closed on systems
        // where sandbox-exec is missing or this profile cannot be applied.
        var profile = """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-bind (local ip "localhost:\(port)"))
        (allow network-inbound (local ip "localhost:\(port)"))
        """
        if let outgoing { profile += "\n(allow network-outbound (remote ip \"localhost:\(outgoing)\"))" }
        return profile
    }

    public var isRunning: Bool {
        get async {
            guard !closed, guardian?.isRunning == true else { return false }
            if let tor { return await tor.isRunning }
            return true
        }
    }

    public func stop() async {
        if closed { return }
        closed = true
        torSession = nil
        rpc?.invalidate()
        rpc = nil
        try? lifeline?.close()
        lifeline = nil
        await tor?.stop()
        if let process = guardian {
            // The supervisor enforces a three-second grace period from EOF.
            // Foundation's waitUntilExit can block on a stale run-loop source
            // even after the child exited. Never hold the lock UI on it.
            await Task.detached {
                for _ in 0..<85 {
                    guard process.isRunning else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }.value
        }
        guardian = nil
        try? FileManager.default.removeItem(at: session)
    }
}
