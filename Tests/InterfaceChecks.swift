import AppKit
import SwiftUI
import WalletKit

// Run only from scripts/check-interface.sh. Tests use generated stagenet keys,
// a private scratch vault and the helpers inside the actual packaged app.
@main struct InterfaceChecks {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        umask(0o077)
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let directory = base.appendingPathComponent(".build/check-\(UUID())")
        let bundle = ProcessInfo.processInfo.environment["PLOVER_TEST_BUNDLE"] ?? "dist/Plover.app"
        let runtime = URL(fileURLWithPath: bundle, relativeTo: base).appendingPathComponent("Contents/Resources/runtime/bin")
        let wallet = WalletModel(storage: directory, runtime: runtime)
        do {
            try await exercise(wallet)
            await wallet.quit()
            try FileManager.default.removeItem(at: directory)
            print("OK   Packaged helpers, backup, restore, unlock, ten fresh subaddresses and locking")
        } catch {
            await wallet.quit()
            try? FileManager.default.removeItem(at: directory)
            print("FAILED   \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor static func exercise(_ wallet: WalletModel) async throws {
        let clock = ContinuousClock()
        func idle() async throws {
            let deadline = clock.now + .seconds(30)
            while wallet.busy, clock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            if wallet.busy { throw EngineError.engine }
            if let failure = wallet.failure {
                print(failure)
                throw EngineError.unavailable
            }
        }
        guard wallet.chain == .stage, wallet.route == .automaticTor, wallet.idleMinutes == 0,
              wallet.keepAwake else { throw EngineError.route }
        try await render(wallet, "welcome")
        if CommandLine.arguments.contains("--preview") {
            wallet.screen = .create
            try await render(wallet, "create")
            wallet.screen = .recover
            try await render(wallet, "restore")
            wallet.screen = .welcome
        }
        wallet.chain = .stage
        wallet.route = .offline
        let password = "x"
        guard passwordIssue(password, confirmation: password) == nil,
              passwordIssue("", confirmation: "") != nil,
              passwordIssue(password, confirmation: "y") != nil,
              passwordIssue("é", confirmation: "e\u{301}") != nil else { throw WalletRPCError.invalidPassword }
        guard (0...30).filter({ RecoveryFormat.accepts(wordCount: $0) }) == [16, 24, 25] else {
            throw WalletRPCError.badSeed
        }
        wallet.open("Daily", password: password, enrollment: .new)
        try await idle()
        let seed = wallet.backup
        guard wallet.screen == .backup, seed.split(separator: " ").count == 25 else { throw EngineError.files }
        await wallet.quit()
        guard wallet.backup.isEmpty, wallet.rpc == nil else { throw EngineError.engine }
        try await render(wallet, "unlock")
        wallet.applyConnection(chain: .stage, route: .tor(Chain.stage.preferredOnion))
        wallet.toggleTor(false)
        guard wallet.route == .offline else { throw EngineError.route }
        wallet.toggleTor(true)
        guard wallet.route == .tor(Chain.stage.preferredOnion) else { throw EngineError.route }
        wallet.applyConnection(chain: .stage, route: .offline)
        wallet.toggleTor(true)
        guard wallet.route == .automaticTor else { throw EngineError.route }
        try await render(wallet, "automatic")
        wallet.toggleTor(false)
        let first = clock.now
        wallet.open("Daily", password: password)
        try await idle()
        print("Offline unlock including process launch, TLS and first account read took \(first.duration(to: clock.now))")
        let receiving = wallet.addresses.filter(\.isUnassigned)
        guard wallet.screen == .wallet, !wallet.watchOnly, let primary = wallet.addresses.first(where: { $0.id == 0 })?.address,
              wallet.addresses.count == 11, receiving.count == 10,
              Set(receiving.map(\.id)) == Set(UInt32(1)...10),
              Set(wallet.addresses.map(\.address)).count == 11 else { throw EngineError.files }
        for page in Page.allCases {
            wallet.page = page
            // Preview the Send form without initiating any network traffic.
            if page == .send { wallet.route = .automaticTor }
            try await render(wallet, page.rawValue)
            wallet.route = .offline
        }
        if CommandLine.arguments.contains("--preview") {
            // Render deterministic scan progress on an offline, disposable wallet.
            wallet.page = .overview
            let saved = wallet.height
            wallet.route = .automaticTor
            wallet.syncing = true
            let now = ProcessInfo.processInfo.systemUptime
            for i in 0...3 {
                wallet.height = 1_800_000 + UInt64(i * 2000)
                wallet.scanProgress.observe(scanned: wallet.height, head: 1_820_000, now: now - Double(3 - i) * 12)
            }
            try await render(wallet, "progress")
            try await snapshot(PasswordEditor().environmentObject(wallet), "password", 440, 390)
            let sample = Array(repeating: "example", count: 25).joined(separator: " ")
            try await snapshot(SecretView(item: RevealedSecret(kind: .phrase, value: sample)), "phrase", 680, 440)
            wallet.route = .offline
            wallet.height = saved
            wallet.syncing = false
        }
        // Renaming is synchronous for the user, while the only RPC writes
        // run in order. Reopen the disposable wallet to test persistence.
        wallet.rename("First", address: 1)
        wallet.rename("Invoice", address: 1)
        wallet.rename("Daily account")
        guard wallet.addresses.first(where: { $0.id == 1 })?.label == "Invoice",
              wallet.selectedAccount?.label == "Daily account", wallet.addresses.count == 11,
              !wallet.busy else { throw EngineError.engine }
        wallet.navigate(to: .settings)
        guard wallet.page == .settings else { throw EngineError.engine }
        await wallet.labelSave?.value
        try await idle()
        wallet.handleIdle(seconds: 3600)
        guard wallet.screen == .wallet else { throw EngineError.engine }
        await wallet.quit()
        guard wallet.scanProgress.head == nil else { throw EngineError.engine }
        // Reopen the disposable wallet offline to test label persistence.
        wallet.open("Daily", password: password)
        try await idle()
        guard let active = wallet.rpc else { throw EngineError.engine }
        try require(wallet.addresses.first(where: { $0.id == 1 })?.label == "Invoice" &&
                    wallet.selectedAccount?.label == "Daily account", "Label did not persist after reopening")
        print("OK   Address and account edits appeared immediately, allowed navigation and survived reopening")
        let unlocked = wallet.sessionID
        wallet.handleIdle(seconds: 3600)
        for page in Page.allCases {
            wallet.navigate(to: page)
            guard wallet.page == page, wallet.screen == .wallet, wallet.sessionID == unlocked,
                  active === wallet.rpc, wallet.addresses.first?.address == primary else { throw EngineError.engine }
        }
        print("OK   One unlock opens all pages, Never preserves the full session")
        wallet.idleMinutes = 1
        wallet.handleIdle(seconds: 59)
        let beforeLock = wallet.screen
        wallet.handleIdle(seconds: 60)
        wallet.idleMinutes = 0
        try await idle()
        guard beforeLock == .wallet, wallet.sessionID != unlocked,
              wallet.screen == .welcome, wallet.rpc == nil, !wallet.hasSession,
              wallet.balance == nil, wallet.accounts.isEmpty, wallet.addresses.isEmpty,
              wallet.transfers.isEmpty, wallet.outputs.isEmpty else { throw EngineError.engine }
        print("OK   Inactivity timer locks and closes the wallet")
        wallet.route = .offline
        wallet.open("Restored", password: password, enrollment: .words(seed, "", nil))
        try await idle()
        wallet.open("Restored", password: password)
        try await idle()
        guard wallet.addresses.first(where: { $0.id == 0 })?.address == primary, !wallet.watchOnly,
              wallet.addresses.filter(\.isUnassigned).map(\.address) == receiving.map(\.address) else {
            throw EngineError.files
        }
        await wallet.quit()
        let files = try FileManager.default.contentsOfDirectory(atPath: wallet.vault.folder(.stage).path)
        guard !files.contains(where: { $0.hasSuffix(".address.txt") }) else { throw EngineError.files }
        let next = WalletModel(storage: wallet.vault.root, runtime: wallet.binaries)
        guard next.chain == .stage, next.route == .offline, next.names.count == 2 else { throw EngineError.files }
        func restore(_ name: String, _ words: String, offset: String = "") async throws -> (address: String, backup: String) {
            wallet.open(name, password: password, enrollment: .words(words, offset, nil))
            try await idle()
            wallet.open(name, password: password)
            try await idle()
            guard wallet.screen == .wallet, !wallet.watchOnly, let client = wallet.rpc,
                  let address = wallet.addresses.first(where: { $0.id == 0 })?.address else {
                throw EngineError.files
            }
            let backup = try await client.seed()
            await wallet.quit()
            return (address, backup)
        }
        // The RPC transport phrase carries the full Polyseed output. A backup
        // encodes Monero's reduced spend key, including any applied seed offset.
        let plain = try await restore("Feather", PolyseedTests.english)
        guard plain.backup == PolyseedTests.englishCanonical else { throw WalletRPCError.badSeed }
        let offset = try await restore("Offset", PolyseedTests.english, offset: "fixture")
        guard plain.address != offset.address else { throw WalletRPCError.badSeed }
        let exported = try await restore("Exported", offset.backup)
        guard exported.address == offset.address else { throw WalletRPCError.badSeed }
        print("OK   One-character password, confirmation, 16-word Polyseed and offset backup recovery")
        try await keychainWallet(wallet, seed: seed, idle: idle)
        let automatic = CommandLine.arguments.contains("--automatic-tor")
        if automatic || CommandLine.arguments.contains("--onion-restore") {
            // Exercise the actual UI model, including the offline-only restore
            // and re-open, against a second catalog node. Use a recent mainnet
            // checkpoint only for this newly generated, never-funded fixture.
            wallet.chain = .main
            wallet.route = automatic ? .automaticTor : .tor(Chain.main.onions[2])
            wallet.open("Ephemeral", password: password, enrollment: .words(seed, "", 3_836_470))
            try await idle()
            print(automatic ? "Restored offline. Selecting a Tor node automatically." : "Restored offline. Connecting to a fixed Tor node.")
            wallet.open("Ephemeral", password: password)
            let start = clock.now
            while wallet.busy, start.duration(to: clock.now) < .seconds(150) {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !wallet.busy, wallet.showingDashboard else {
                print(wallet.failure ?? wallet.notice ?? "Unexpected screen while connecting to the disposable wallet")
                throw EngineError.engine
            }
            guard let selected = wallet.connectedOnion, Chain.main.onions.contains(selected),
                  automatic ? wallet.scanProgress.head != nil : selected == Chain.main.onions[2] else {
                throw EngineError.route
            }
            print("Opened wallet with Tor in \(start.duration(to: clock.now))")
            let expected: Route = automatic ? .automaticTor : .offline
            guard wallet.vault.preferredRoute(for: "Ephemeral", chain: .main) == expected else { throw EngineError.route }
            let current = wallet.sessionID
            wallet.handleIdle(seconds: 3600)
            for page in Page.allCases {
                wallet.navigate(to: page)
                try require(wallet.page == page && wallet.screen == .wallet && wallet.sessionID == current &&
                            wallet.rpc != nil && wallet.connectedOnion == selected, "Navigation interrupted catch-up")
            }
            print("OK   All screens available during Tor catch-up")
            while wallet.lastScan == nil && !wallet.syncError && start.duration(to: clock.now) < .seconds(540) {
                try await Task.sleep(for: .milliseconds(300))
            }
            guard wallet.lastScan != nil, wallet.height > 3_836_470, wallet.scanProgress.head != nil, wallet.canSpend else { throw EngineError.route }
            print("OK   App completed an onion scan through mainnet block \(wallet.height)")
            guard let running = wallet.rpc else { throw EngineError.engine }
            if automatic && CommandLine.arguments.contains("--switch-node") {
                wallet.switchNode()
                wallet.navigate(to: .settings)
                guard wallet.changingNode, wallet.page == .settings, !wallet.canSpend else { throw EngineError.route }
                let limit = clock.now + .seconds(365)
                while wallet.busy && clock.now < limit { try await Task.sleep(for: .milliseconds(100)) }
                guard !wallet.busy, wallet.screen == .wallet, running === wallet.rpc, wallet.route == .automaticTor,
                      let replacement = wallet.connectedOnion, Chain.main.onions.contains(replacement),
                      replacement != selected else { throw EngineError.route }
                let rescan = clock.now + .seconds(360)
                while !wallet.canSpend && !wallet.syncError && clock.now < rescan {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard wallet.canSpend, wallet.lastScan != nil, !wallet.syncing, wallet.connectedOnion == replacement,
                      wallet.height > 3_836_470, running === wallet.rpc else { throw EngineError.route }
                print("OK   Switched nodes and rechecked block \(wallet.height) without another login")
            }
            await wallet.quit()
            if automatic && !CommandLine.arguments.contains("--switch-node") {
                let reopened = WalletModel(storage: wallet.vault.root, runtime: wallet.binaries)
                guard reopened.route == .automaticTor, reopened.name == "Ephemeral", !reopened.hasSession else {
                    throw EngineError.route
                }
                reopened.toggleTor(false)
                guard wallet.vault.preferredRoute(for: "Ephemeral", chain: .main) == .offline else { throw EngineError.route }
                print("OK   Wallet remembered automatic Tor across relaunch and cleared it on Offline")
            }
        }
        if CommandLine.arguments.contains("--tor") || CommandLine.arguments.contains("--stage-tor") {
            let chain: Chain = CommandLine.arguments.contains("--stage-tor") ? .stage : .main
            let network = Backend(binaries: wallet.binaries, vault: wallet.vault)
            let timeout = Task {
                try await Task.sleep(for: .seconds(540))
                await network.stop()
            }
            defer { timeout.cancel() }
            do {
                print("Starting packaged Tor and Monero helpers")
                let client = try await network.start(chain: chain, route: .tor(chain.preferredOnion))
                print("Creating disposable wallet with live node height")
                try await client.createWallet(name: "Disposable", password: UUID().uuidString)
                print("Starting chunked refresh")
                try await client.autoRefresh(true, period: 12)
                for _ in 0..<200 {
                    try await Task.sleep(for: .seconds(2))
                    let scanned = try await client.height()
                    if let head = client.reportedNodeHeight {
                        print("Test scan at \(scanned) of \(head)")
                        if scanned >= head { break }
                    } else {
                        print("Test scan at \(scanned), waiting for a node head")
                    }
                }
                print("Ending chunked refresh")
                try await client.autoRefresh(false)
                print("Confirming current height")
                try await client.refresh()
                guard try await client.height() > 1_000_000, let head = client.reportedNodeHeight else { throw EngineError.route }
                print("OK   \(chain.rawValue) node reported height \(head)")
                print("Closing wallet")
                try await client.closeWallet()
                await network.stop()
                print("OK   Signed Tor and wallet helpers synced a disposable wallet")
            } catch {
                await network.stop()
                throw error
            }
        }
    }

    // Only this process's disposable vault. Never use anyone's login or real seed.
    @MainActor static func keychainWallet(_ wallet: WalletModel, seed: String,
                                           idle: () async throws -> Void) async throws {
        for name in ["Generated", "Recovered"] {
            let item = WalletKeychain(vault: wallet.vault, chain: .stage, name: name)
            guard await item.kind() == nil else { throw EngineError.duplicate }
            do {
                let creating = name == "Generated"
                wallet.open(name, password: nil, enrollment: creating ? .new : .words(seed, "", nil))
                try await idle()
                guard wallet.screen == (creating ? .backup : .welcome) else { throw EngineError.engine }
                await wallet.quit()
                await wallet.checkSavedPassword()
                try await wallet.forgetPassword()
                try require(wallet.credential == .generated, "Wallet did not find its generated Keychain password")
                try require(await item.kind() == .generated, "The generated Keychain password was removed")
                if creating { try await render(wallet, "keychain") }
                let password = try await item.password(kind: .generated) { /* simulated Mac authorization */ }
                wallet.open(name, password: password)
                try await idle()
                guard wallet.screen == .wallet, let client = wallet.rpc else { throw EngineError.engine }
                if !creating { try require(try await client.seed() == seed, "Unexpected recovery phrase") }
                if creating {
                    if CommandLine.arguments.contains("--preview") {
                        try await snapshot(PasswordEditor().environmentObject(wallet), "set-password", 440, 390)
                    }
                    let original = try await client.seed()
                    do {
                        try await wallet.changePassword(client, current: "wrong", new: "a")
                        throw CheckFailure(errorDescription: "Wrong password accepted")
                    } catch is WalletRPCError {}
                    try require(await item.kind() == .generated, "Rejected password change removed the Keychain item")
                    try await wallet.changePassword(client, current: password, new: "a")
                    try require(await item.kind() == nil && wallet.credential == nil, "Custom password left a stale Keychain item")
                    await wallet.quit()
                    wallet.open(name, password: "a")
                    try await idle()
                    guard let reopened = wallet.rpc else { throw EngineError.engine }
                    try require(try await reopened.seed() == original, "Password change altered recovery")
                    print("OK   Rejected a wrong password, switched to a custom password and verified the same wallet")
                }
                await wallet.quit()
            } catch {
                await wallet.quit()
                try? await item.forget(kind: .generated)
                throw error
            }
            try await item.forget(kind: .generated)
        }
        print("OK   Keychain-only creation, restore, forget protection and unlock with simulated authentication")
    }

    @MainActor static func render(_ wallet: WalletModel, _ name: String) async throws {
        guard CommandLine.arguments.contains("--preview") else { return }
        let root = RootView().environmentObject(wallet)
        try await snapshot(root, name, 1030, 710)
        if ["Receive", "Send", "Settings", "restore", "create"].contains(name) {
            try await snapshot(root, name + "-small", 920, 660)
        }
        if name == "Settings" { try await snapshot(root, "settings-all", 920, 1270) }
    }

    @MainActor static func snapshot(_ view: some View, _ name: String, _ width: CGFloat, _ height: CGFloat) async throws {
        let content = view.frame(width: width, height: height).background(Color.paper)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: image)
        let data = image.representation(using: .png, properties: [:])!
        try data.write(to: URL(fileURLWithPath: ".build/\(name).png"))
    }
}
