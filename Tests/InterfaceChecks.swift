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
            if CommandLine.arguments.contains("--locked-catch-up") {
                try await LockedCatchUp.run(wallet)
                try FileManager.default.removeItem(at: directory)
                if !CommandLine.arguments.contains("--all") { return }
            }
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
        try checkApprovals()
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
              wallet.idleInterval == 300, !wallet.lockOnMinimize, wallet.syncWhenLocked,
              wallet.keepAwake, wallet.paymentApproval == .recentMac,
              WalletModel.longCatchUp(scanned: 1, target: 721),
              !WalletModel.longCatchUp(scanned: 10, target: 729),
              !WalletModel.longCatchUp(scanned: 11, target: 10),
              !WalletModel.longCatchUp(scanned: 1, target: nil) else { throw EngineError.route }
        try await render(wallet, "welcome")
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
            try await render(wallet, page.rawValue)
        }
        if CommandLine.arguments.contains("--preview") {
            // Render deterministic scan progress on an offline, disposable wallet.
            wallet.page = .overview
            let saved = wallet.height
            wallet.route = .tor(Chain.stage.preferredOnion)
            wallet.syncing = true
            let now = ProcessInfo.processInfo.systemUptime
            for i in 0...3 {
                wallet.height = 1_800_000 + UInt64(i * 2000)
                wallet.scanProgress.observe(scanned: wallet.height, head: 1_820_000, now: now - Double(3 - i) * 12)
            }
            try await render(wallet, "progress")
            wallet.route = .offline
            wallet.height = saved
        }
        wallet.handleIdle(seconds: 300)
        guard wallet.screen == .welcome else { throw EngineError.engine }
        await wallet.quit()
        guard wallet.scanProgress.head == nil else { throw EngineError.engine }
        // Exercise the online state machine without a public node. This port
        // is on loopback, and the wallet is a disposable Stagenet fixture.
        wallet.route = .local(1)
        wallet.open("Daily", password: password)
        try await idle()
        guard wallet.backgroundPrepared, let active = wallet.rpc else { throw EngineError.engine }
        wallet.pendingRecipient = "must be cleared"
        wallet.handleIdle(seconds: 299)
        guard wallet.screen == .wallet, active === wallet.rpc else { throw EngineError.engine }
        wallet.handleIdle(seconds: 300)
        try await idle()
        let viewingID = wallet.sessionID
        wallet.handleIdle(seconds: 3600)
        guard wallet.screen == .viewing, wallet.sessionID == viewingID, wallet.rpc == nil,
              wallet.hasSession, !wallet.canSpend, wallet.balance != nil, !wallet.accounts.isEmpty,
              wallet.pendingRecipient.isEmpty, wallet.addresses.isEmpty, wallet.outputs.isEmpty,
              wallet.contacts.isEmpty, wallet.page == .overview else { throw EngineError.engine }
        try await render(wallet, "viewing")
        wallet.navigate(to: .settings)
        guard wallet.page == .settings, wallet.accessPage == nil, wallet.rpc == nil,
              wallet.sessionID == viewingID, !wallet.canSpend else { throw EngineError.engine }
        try await render(wallet, "viewing-settings")
        wallet.navigate(to: .sign)
        guard wallet.page == .sign, wallet.accessPage == nil, wallet.rpc == nil else { throw EngineError.engine }
        wallet.navigate(to: .overview)
        print("OK   Settings and offline signing instructions opened without requesting spending access")
        wallet.navigate(to: .receive)
        wallet.handleIdle(seconds: 300)
        guard wallet.screen == .viewing, wallet.accessPage == nil, wallet.sessionID == viewingID else {
            throw EngineError.engine
        }
        wallet.navigate(to: .send)
        guard wallet.accessPage == .send, wallet.page == .overview else { throw EngineError.engine }
        wallet.resume(password: password)
        try await idle()
        guard wallet.screen == .wallet, active === wallet.rpc, wallet.page == .send,
              wallet.accessPage == nil, wallet.addresses.first?.address == primary else { throw EngineError.engine }
        wallet.handleIdle(seconds: 300)
        try await idle()
        guard wallet.screen == .viewing else { throw EngineError.engine }
        wallet.navigate(to: .receive)
        wallet.lockForPrivacy()
        try await idle()
        guard wallet.accessPage == nil, wallet.sessionID != viewingID else { throw EngineError.engine }
        print("OK   Idle keeps Overview available, protects spending, resumes the intended page and hides on lock")
        guard wallet.screen == .locked, wallet.rpc == nil, wallet.hasSession, !wallet.canSpend,
              wallet.balance == nil, wallet.pendingRecipient.isEmpty, wallet.accounts.isEmpty,
              wallet.addresses.isEmpty, wallet.transfers.isEmpty else { throw EngineError.engine }
        try await render(wallet, "locked")
        wallet.resume(password: "wrong")
        let deadline = clock.now + .seconds(10)
        while wallet.busy && clock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        guard wallet.screen == .locked, wallet.alertMessage == LockedFailure.password.rawValue,
              !wallet.busy else { throw EngineError.engine }
        wallet.failure = "private fixture"
        guard !wallet.alertMessage.contains("private fixture") else { throw EngineError.engine }
        wallet.resume(password: password)
        try await idle()
        guard wallet.screen == .wallet, active === wallet.rpc, wallet.addresses.first?.address == primary else {
            throw EngineError.engine
        }
        wallet.lockForPrivacy()
        try await idle()
        guard wallet.screen == .locked else { throw EngineError.engine }
        wallet.resume(password: password)
        wallet.lockForPrivacy()
        await wallet.quit()
        guard wallet.screen == .welcome, !wallet.hasSession, wallet.rpc == nil else { throw EngineError.engine }
        print("OK   Locked view-only sync, wrong password retry, resume and interrupted unlock")
        wallet.route = .offline
        wallet.open("Daily", password: password, startLocked: true)
        guard wallet.screen == .welcome, !wallet.hasSession, wallet.failure != nil else { throw EngineError.route }
        wallet.failure = nil
        // Screen lock during login must not cancel the connection or show
        // the open wallet even briefly while the engine is starting.
        do {
            let delegate = AppDelegate()
            delegate.wallet = wallet
            wallet.route = .local(1)
            wallet.open("Daily", password: password)
            delegate.lockNow()
            guard wallet.screen == .locked, wallet.busy, wallet.balance == nil else { throw EngineError.engine }
            delegate.lockNow()
            try await idle()
            guard wallet.screen == .locked, wallet.rpc == nil, wallet.balance == nil,
                  wallet.addresses.isEmpty, wallet.preventingIdleSleep else { throw EngineError.engine }
            await wallet.quit()
            guard !wallet.preventingIdleSleep else { throw EngineError.engine }
            print("OK   Screen lock during login opened directly into a hidden scan")
        }
        // A stalled foreground pull used to shut down the wallet after 3s.
        do {
            let node = try SlowNode()
            defer { node.stop() }
            wallet.route = .local(node.port)
            wallet.open("Daily", password: password)
            try await idle()
            guard let original = wallet.rpc else { throw EngineError.engine }
            let until = clock.now + .seconds(20)
            while !node.received && clock.now < until { try await Task.sleep(for: .milliseconds(50)) }
            guard node.received, wallet.syncing else { throw EngineError.route }
            wallet.lockForPrivacy()
            try await Task.sleep(for: .seconds(4))
            guard wallet.screen == .locked, wallet.hasSession, !wallet.canSpend, wallet.balance == nil,
                  wallet.rpc == nil, wallet.preventingIdleSleep else { throw EngineError.engine }
            do {
                _ = try await original.accounts()
                throw EngineError.engine
            } catch WalletRPCError.backgroundLocked {}
            node.release()
            try await idle()
            guard wallet.screen == .locked else { throw EngineError.engine }
            wallet.resume(password: password)
            try await idle()
            guard wallet.screen == .wallet, original === wallet.rpc else { throw EngineError.engine }
            await wallet.quit()
            print("OK   Lock during foreground download hid details, refused reads and kept the engine")
        }
        // Once the spend key has been dropped, hiding a visible Overview
        // must not wait on the network or replace the running engine.
        do {
            let node = try SlowNode()
            defer { node.stop() }
            wallet.route = .local(node.port)
            wallet.syncing = true // delay the first automatic refresh until the idle transition
            wallet.open("Daily", password: password)
            try await idle()
            guard let original = wallet.rpc else { throw EngineError.engine }
            wallet.handleIdle(seconds: 300)
            try await idle()
            let until = clock.now + .seconds(18)
            while !node.received && clock.now < until { try await Task.sleep(for: .milliseconds(50)) }
            guard node.received, wallet.screen == .viewing, wallet.balance != nil else { throw EngineError.route }
            wallet.navigate(to: .send)
            wallet.resume(password: password)
            try await Task.sleep(for: .milliseconds(350))
            guard wallet.canCancelResume else { throw EngineError.engine }
            wallet.lockForPrivacy()
            guard wallet.screen == .locked, wallet.hasSession, !wallet.busy, !wallet.resuming,
                  wallet.rpc == nil, wallet.balance == nil, wallet.accounts.isEmpty,
                  wallet.transfers.isEmpty, wallet.accessPage == nil else { throw EngineError.engine }
            node.release()
            try await Task.sleep(for: .milliseconds(750))
            guard wallet.screen == .locked, wallet.balance == nil, wallet.accounts.isEmpty else { throw EngineError.engine }
            wallet.resume(password: password)
            try await idle()
            guard wallet.screen == .wallet, original === wallet.rpc, wallet.page == .overview else { throw EngineError.engine }
            await wallet.quit()
            print("OK   Hard lock during a slow view-only download cleared the pending unlock without reconnecting")
        }
        // Hold the first background request open across cancellation, an OS
        // lock and a retry. The same wallet process must survive all three.
        do {
            let node = try SlowNode()
            defer { node.stop() }
            wallet.route = .local(node.port)
            wallet.open("Daily", password: password, startLocked: true)
            try await idle()
            guard wallet.screen == .locked, wallet.backgroundPrepared, wallet.rpc == nil,
                  wallet.balance == nil, wallet.addresses.isEmpty, wallet.transfers.isEmpty else { throw EngineError.engine }
            let original = wallet.sessionID
            let until = clock.now + .seconds(18)
            while !node.received && clock.now < until { try await Task.sleep(for: .milliseconds(50)) }
            guard wallet.screen == .locked, node.received, wallet.hasSession else { throw EngineError.route }
            for attempt in 0...2 {
                wallet.resume(password: password)
                try await Task.sleep(for: .milliseconds(350))
                guard wallet.screen == .locked, wallet.resuming, wallet.canCancelResume,
                      !wallet.canSpend, wallet.rpc == nil else { throw EngineError.engine }
                if attempt == 2 { break }
                if attempt == 0 {
                    try await render(wallet, "unlock-wait")
                    wallet.cancelResume()
                } else {
                    wallet.lockForPrivacy()
                }
                let cancelBy = clock.now + .seconds(3)
                try await idle()
                guard clock.now < cancelBy, wallet.screen == .locked, wallet.hasSession,
                      !wallet.canCancelResume, !wallet.resuming, wallet.rpc == nil else { throw EngineError.engine }
            }
            node.release()
            try await idle()
            guard wallet.screen == .wallet, original == wallet.sessionID, wallet.rpc != nil,
                  wallet.addresses.first?.address == primary else { throw EngineError.engine }
            await wallet.quit()
            print("OK   Delayed node, cancellable unlock, repeated lock and same-session resume")
        }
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
        let automatic = CommandLine.arguments.contains("--automatic-tor")
        let startLocked = CommandLine.arguments.contains("--start-locked")
        let macLock = CommandLine.arguments.contains("--mac-lock")
        if automatic || CommandLine.arguments.contains("--onion-restore") {
            // Exercise the actual UI model, including the offline-only restore
            // and re-open, against a second catalog node. Use a recent mainnet
            // checkpoint only for this newly generated, never-funded fixture.
            wallet.chain = .main
            wallet.route = automatic ? .automaticTor : .tor(Chain.main.onions[2])
            wallet.open("Ephemeral", password: password, enrollment: .words(seed, "", 3_836_470))
            try await idle()
            print(automatic ? "Restored offline. Selecting a Tor node automatically." : "Restored offline. Connecting to a fixed Tor node.")
            wallet.open("Ephemeral", password: password, startLocked: startLocked)
            let start = clock.now
            while wallet.busy, start.duration(to: clock.now) < .seconds(150) {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !wallet.busy, startLocked ? wallet.screen == .locked : wallet.showingDashboard else {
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
            if macLock {
                let delegate = AppDelegate()
                delegate.wallet = wallet
                let system = NotificationCenter(), distributed = NotificationCenter()
                delegate.observeSessionLocks(system: system, distributed: distributed)
                if wallet.screen == .viewing {
                    wallet.navigate(to: .settings)
                    try require(wallet.page == .settings && wallet.accessPage == nil, "Settings interrupted scanning")
                }
                distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
                try await idle()
                let current = wallet.sessionID
                let limit = clock.now + .seconds(540)
                var reportedActivity = false
                var logAfter = clock.now + .seconds(45)
                while clock.now < limit {
                    if clock.now > logAfter {
                        print("Test scan advanced to height \(wallet.height), waiting on node: \(wallet.batchPending)")
                        logAfter = clock.now + .seconds(45)
                    }
                    try require(wallet.screen == .locked && wallet.sessionID == current && wallet.hasSession &&
                                wallet.rpc == nil && wallet.balance == nil && wallet.addresses.isEmpty &&
                                wallet.transfers.isEmpty && !wallet.canSpend, "Lock did not preserve a private scan")
                    if wallet.preventingIdleSleep && !reportedActivity {
                        print("OK   Locked wallet catching up over Tor with idle sleep prevented")
                        reportedActivity = true
                        system.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                    }
                    if wallet.height > 3_836_470, wallet.height == wallet.scanProgress.head,
                       !wallet.scanProgress.isEstimate, !wallet.preventingIdleSleep,
                       !wallet.syncing, !wallet.syncError, wallet.lastScan != nil { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
                try require(clock.now < limit && reportedActivity, "Locked restore did not reach a confirmed height")
                withExtendedLifetime(delegate) {}
                print("OK   Reached node height \(wallet.height) while locked and released idle sleep prevention")
                try await render(wallet, "locked-at-tip")
                let resumeAt = clock.now
                wallet.resume(password: password)
                try await idle()
                try require(wallet.screen == .wallet && wallet.connectedOnion == selected && wallet.sessionID == current,
                            "Unlock replaced the active session")
                print("OK   Same-session unlock at tip took \(resumeAt.duration(to: clock.now))")
                let until = clock.now + .seconds(120)
                while !wallet.canSpend && !wallet.syncError && clock.now < until {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try require(wallet.canSpend, "Did not finish validation after unlock")
                print("OK   Explicit post-unlock refresh finished on the same onion")
                await wallet.quit()
                return
            }
            if wallet.screen == .viewing {
                let until = clock.now + .seconds(360)
                while wallet.screen == .viewing && wallet.height <= 3_836_470 && clock.now < until {
                    try await Task.sleep(for: .milliseconds(250))
                }
                guard wallet.screen == .viewing, wallet.height > 3_836_470, wallet.balance != nil,
                      !wallet.canSpend, wallet.rpc == nil, wallet.lastBatchActivity != nil else { throw EngineError.engine }
                print("OK   Automatic view-only catch-up progressed over Tor")
                wallet.navigate(to: .receive)
                wallet.resume(password: password)
                let deadline = clock.now + .seconds(365)
                while wallet.busy && clock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                guard wallet.page == .receive, wallet.screen == .wallet, wallet.connectedOnion == selected else {
                    throw EngineError.engine
                }
                print("OK   Returned to Receive on the same onion")
            }
            if startLocked {
                let session = wallet.sessionID
                // The first download leaves the RPC thread busy. Cancel a
                // queued unlock and require another batch while still locked.
                while wallet.screen == .locked && !wallet.batchPending && start.duration(to: clock.now) < .seconds(240) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard let started = wallet.lastBatchActivity, wallet.batchPending else { throw EngineError.route }
                wallet.resume(password: password)
                try await Task.sleep(for: .milliseconds(75))
                guard wallet.canCancelResume else { throw EngineError.engine }
                wallet.cancelResume()
                try await idle()
                let cancelled = ProcessInfo.processInfo.systemUptime
                while wallet.screen == .locked && ((wallet.lastBatchActivity ?? 0) <= cancelled || wallet.height <= 3_836_470)
                        && start.duration(to: clock.now) < .seconds(360) {
                    try await Task.sleep(for: .milliseconds(300))
                }
                guard wallet.screen == .locked, wallet.height > 3_836_470, started <= cancelled,
                      (wallet.lastBatchActivity ?? 0) > cancelled,
                      !wallet.canSpend, wallet.rpc == nil, wallet.addresses.isEmpty else { throw EngineError.route }
                print("OK   Observed another batch and scan progress over Tor after cancelling unlock")
                wallet.resume(password: password)
                let unlockLimit = clock.now + .seconds(365)
                while wallet.busy && clock.now < unlockLimit { try await Task.sleep(for: .milliseconds(100)) }
                guard !wallet.busy, wallet.screen == .wallet, wallet.sessionID == session,
                      wallet.rpc?.reportedNodeHeight != nil, wallet.connectedOnion == selected else { throw EngineError.engine }
                print("OK   Resumed without replacing the onion session")
                await wallet.quit()
                return
            }
            while wallet.lastScan == nil && !wallet.syncError && start.duration(to: clock.now) < .seconds(240) {
                try await Task.sleep(for: .milliseconds(300))
            }
            guard wallet.lastScan != nil, wallet.height > 3_836_470, wallet.scanProgress.head != nil, wallet.canSpend else { throw EngineError.route }
            print("OK   App completed an onion scan through mainnet block \(wallet.height)")
            guard let running = wallet.rpc else { throw EngineError.engine }
            wallet.lockForPrivacy()
            try await idle()
            guard wallet.screen == .locked else { throw EngineError.engine }
            try await Task.sleep(for: .seconds(16))
            wallet.resume(password: password)
            try await idle()
            guard wallet.screen == .wallet, wallet.rpc === running else { throw EngineError.engine }
            print("OK   Locked and resumed on the same live onion wallet session")
            if automatic && CommandLine.arguments.contains("--switch-node") {
                wallet.applyConnection(chain: .main, route: .automaticTor)
                try await idle()
                guard wallet.screen == .welcome, wallet.connectedOnion == nil else { throw EngineError.route }
                wallet.open("Ephemeral", password: password)
                let limit = clock.now + .seconds(160)
                while wallet.busy && clock.now < limit { try await Task.sleep(for: .milliseconds(100)) }
                guard wallet.screen == .wallet, let replacement = wallet.connectedOnion,
                      Chain.main.onions.contains(replacement), replacement != selected else {
                    throw EngineError.route
                }
                print("OK   Try another node excluded the prior endpoint after reauthentication")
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

    static func checkApprovals() throws {
        let now = ContinuousClock.now
        let session = UUID()
        var approval = PaymentAuthorization()
        for policy in [PaymentApproval.always, .recentMac, .recentUnlock] {
            for mac in [true, false] {
                approval.record(session: session, policy: policy, usedKeychain: mac, authenticatedAt: now)
                let expected = policy == .recentUnlock || (policy == .recentMac && mac)
                try require(approval.consume(for: session, policy: policy, at: now + .seconds(119)) == expected,
                            "Incorrect approval policy")
                try require(!approval.consume(for: session, policy: policy), "Reused an unlock twice")
            }
        }
        for scenario in 0...3 {
            approval.record(session: session, policy: .recentMac, usedKeychain: true, authenticatedAt: now)
            if scenario == 3 { approval.clear() }
            try require(!approval.consume(for: scenario == 0 ? UUID() : session,
                                          policy: scenario == 1 ? .recentUnlock : .recentMac,
                                          at: scenario == 2 ? now + .seconds(120) : now),
                        "Stale, cancelled or mismatched payment approval")
        }
        print("OK   First payment, two-minute limit, policy, lock and session isolation")
    }

    @MainActor static func render(_ wallet: WalletModel, _ name: String) async throws {
        guard CommandLine.arguments.contains("--preview") else { return }
        let content = RootView().environmentObject(wallet).frame(width: 1030, height: 710)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1030, height: 710),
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
