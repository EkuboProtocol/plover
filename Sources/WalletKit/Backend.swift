import Foundation
import Security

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
