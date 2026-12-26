import Foundation
import WalletKit

struct CheckFailure: LocalizedError {
    let errorDescription: String?
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(errorDescription: message) }
}

// Avoid an unbounded Foundation run-loop wait even after a child exits.
func waitForTestProcess(_ process: Process, timeout: Duration = .seconds(5)) throws {
    let deadline = ContinuousClock.now + timeout
    while process.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    guard process.isRunning else { return }
    let name = process.executableURL?.lastPathComponent ?? "child process"
    kill(process.processIdentifier, SIGKILL)
    let limit = ContinuousClock.now + .seconds(2)
    while process.isRunning && ContinuousClock.now < limit { Thread.sleep(forTimeInterval: 0.01) }
    try require(!process.isRunning, "Could not stop \(name) after timeout.")
    throw CheckFailure(errorDescription: "Timed out waiting for \(name) to exit.")
}

@main struct Checks {
    static func main() async {
        setbuf(stdout, nil)
        do {
            umask(0o077)
            try policies()
            print("OK   Endpoint restrictions, wallet paths and restore checkpoints")
            try syncPreferences()
            print("OK   Per-wallet automatic Tor preference and offline defaults")
            try ScanProgressTests.run()
            print("OK   Scan estimates, rollbacks and stale progress")
            try await PolicyTests.run()
            print("OK   macOS sandbox blocks unselected and offline connections")
            try PolyseedTests.run()
            print("OK   Feather Polyseed recovery")
            try await TorTests.run()
            print("OK   Tor configuration and bootstrap parser")
            try await TorNodeSelectionTests.run()
            print("OK   Simulated onion selection, probe limit and cancellation")
            try await RPCTests.run()
            print("OK   Wallet operations")
            try await BackgroundSyncTests.run()
            print("OK   Locked RPC access, password unlock and background wallet restart")
            if CommandLine.arguments.contains("--regtest") {
                try await Regtest.run()
                print("OK   Isolated regtest payments")
            }
            if CommandLine.arguments.contains("--tor") {
                try await onion()
                print("OK   Live Tor wallet sync")
            }
        } catch {
            print("FAILED   \(error.localizedDescription)")
            exit(1)
        }
    }

    static func policies() throws {
        for chain in Chain.allCases {
            try require(!chain.onions.isEmpty && chain.onions.allSatisfy(Route.validOnion), "Invalid catalog")
            try require(chain.restoreHeight(on: Date(timeIntervalSince1970: 0)) == 0, "Pre-genesis")
            try require(chain.restoreHeight(on: Date()) > 0, "Restore index")
        }
        let node = Chain.main.onions[0]
        for bad in ["localhost:1", "a.onion:80", node + "/../", node + "\n", "http://" + node, node + ":12",
                    "127.0.0.1:18081", String(repeating: "0", count: 56) + ".onion:443"] {
            try require(!Route.validOnion(bad), "Unsafe endpoint accepted")
        }
        for bad in ["", ".keys", "../wallet", "test\n", " / ", "test.keys", "My/wallet", String(repeating: "x", count: 41)] {
            try require(!Vault.validName(bad), "Invalid wallet name accepted")
        }
        try require(Vault.validName("Savings 01"), "Valid name refused")
    }

    static func syncPreferences() throws {
        let files = FileManager.default
        let base = URL(fileURLWithPath: files.currentDirectoryPath)
        let vault = Vault(root: base.appendingPathComponent(".build/preferences-\(UUID())"))
        defer { try? files.removeItem(at: vault.root) }
        let preferences = vault.root.appendingPathComponent(".sync")
        let name = "Test Savings"
        let keys = vault.folder(.main).appendingPathComponent(name + ".keys")
        let fixture = Data("test fixture".utf8)
        for chain in Chain.allCases {
            try files.createDirectory(at: vault.folder(chain), withIntermediateDirectories: true)
            try fixture.write(to: vault.folder(chain).appendingPathComponent(name + ".keys"))
        }
        try fixture.write(to: vault.folder(.main).appendingPathComponent("Other.keys"))
        try vault.rememberAutomaticTor(false, for: name, chain: .main)
        try require(vault.preferredRoute(for: name, chain: .main) == .offline &&
                    !files.fileExists(atPath: preferences.path), "Offline default wrote a preference")

        try vault.rememberAutomaticTor(true, for: name, chain: .main)
        let reopened = Vault(root: vault.root)
        try require(reopened.preferredRoute(for: name, chain: .main) == .automaticTor &&
                    reopened.preferredRoute(for: name, chain: .stage) == .offline &&
                    reopened.preferredRoute(for: "Other", chain: .main) == .offline,
                    "Tor preference not isolated by wallet and network")
        let entries = try files.contentsOfDirectory(at: preferences, includingPropertiesForKeys: nil)
        guard entries.count == 1, let marker = entries.first else { throw EngineError.files }
        let data = try Data(contentsOf: marker)
        try require(!marker.lastPathComponent.contains(name) && data.count == 32 &&
                    data.range(of: Data(name.utf8)) == nil, "Unexpected preference metadata")
        try Data(repeating: 0, count: data.count).write(to: marker)
        try require(vault.preferredRoute(for: name, chain: .main) == .offline, "Corrupt preference accepted")

        try vault.rememberAutomaticTor(true, for: name, chain: .main)
        try fixture.write(to: keys, options: .atomic)
        try require(vault.preferredRoute(for: name, chain: .main) == .offline, "Replacement inherited Tor")
        try vault.rememberAutomaticTor(true, for: name, chain: .main)
        let handle = try FileHandle(forWritingTo: keys)
        try handle.truncate(atOffset: 1)
        try handle.close()
        try require(vault.preferredRoute(for: name, chain: .main) == .offline, "Modified file inherited Tor")
        try vault.rememberAutomaticTor(true, for: name, chain: .main)
        try files.removeItem(at: keys)
        try require(vault.preferredRoute(for: name, chain: .main) == .offline, "Missing keys allowed Tor")
        try vault.rememberAutomaticTor(false, for: name, chain: .main)
        try vault.rememberAutomaticTor(false, for: name, chain: .main)
        try require(!files.fileExists(atPath: marker.path), "Tor preference survived clearing")
    }

    static func onion() async throws {
        // No key material is shared with another test or the user's wallet.
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let vault = Vault(root: base.appendingPathComponent(".build/onion-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let engine = Backend(binaries: base.appendingPathComponent(".cache/runtime/bin"), vault: vault)
        do {
            let client = try await engine.start(chain: .main, route: .tor(Chain.main.onions[0]))
            try await client.createWallet(name: "Discard", password: UUID().uuidString)
            _ = try await client.refresh()
            let height = try await client.height()
            try require(height > 3_000_000, "No usable mainnet height")
            print("Scanned through block \(height)")
            try await client.closeWallet()
            await engine.stop()
        } catch {
            await engine.stop()
            throw error
        }
    }
}
