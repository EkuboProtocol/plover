import AppKit
import IOKit
import IOKit.pwr_mgt
import WalletKit

/// Exercise the actual Mac lock handler and the packaged wallet engine on a
/// private fake chain. This never locks the test machine or touches a real vault.
@MainActor enum LockedCatchUp {
    static func run(_ fixture: WalletModel) async throws {
        let root = fixture.vault.root
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let node = FakeChain(directory: root)
        try node.prepareRuntime(from: fixture.binaries)
        let wallet = WalletModel(storage: root.appendingPathComponent("Vault"), runtime: root)
        try node.launch(binary: base.appendingPathComponent(".cache/testdaemon/monerod"))
        do {
            try await node.waitUntilReady()
            try await exercise(wallet, node)
        } catch {
            await wallet.quit()
            try node.stop()
            throw error
        }
        await wallet.quit()
        try node.stop()
        try require(!wallet.preventingIdleSleep, "Closing the wallet left a sleep assertion.")
    }

    private static func exercise(_ wallet: WalletModel, _ node: FakeChain) async throws {
        let password = UUID().uuidString
        let owner = "47AjPj7DVPQVGGXJXbbTMZWcKQDejGHYZChVkeujy8qPLjKkgdsxge4DzvkRMgU4sDUigGLuBN9stKBMowhuXH2HJHWAuRf"
        wallet.chain = .main // fakechain uses mainnet addresses
        wallet.route = .local(node.port)
        wallet.open("CatchUp", password: password, enrollment: .words(PolyseedTests.english, "", 0))
        try await wait("offline restore") { !wallet.busy }
        try require(wallet.screen == .welcome && !wallet.hasSession && !wallet.preventingIdleSleep,
                    "Offline restore failed or prevented sleep.")
        try node.generate(90, to: owner)
        wallet.open("CatchUp", password: password)
        try await wait("online unlock") { !wallet.busy }
        guard wallet.screen == .wallet, let original = wallet.rpc, wallet.backgroundPrepared,
              wallet.height < 91, wallet.addresses.first?.address == owner else {
            throw CheckFailure(errorDescription: "Expected an open wallet behind the isolated node.")
        }
        let delegate = AppDelegate()
        delegate.wallet = wallet
        let system = NotificationCenter(), distributed = NotificationCenter()
        delegate.observeSessionLocks(system: system, distributed: distributed)
        try await node.whilePaused {
            distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
            try assertHidden(wallet)
            try await wait("idle sleep prevention") { wallet.preventingIdleSleep }
            try await checkPower(active: true)
            system.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            try assertHidden(wallet)
            withExtendedLifetime(delegate) {}
            print("OK   Mac lock hid the wallet and macOS confirmed idle system sleep prevention only")
        }
        try await wait("locked catch-up") { atTip(wallet, 91) }
        try assertHidden(wallet)
        try await checkPower(active: false)
        do {
            _ = try await original.balance(account: 0)
            throw CheckFailure(errorDescription: "Locked wallet exposed its balance.")
        } catch WalletRPCError.backgroundLocked {}
        do {
            let payment = WalletDestination(address: owner, amount: XMR.scale)
            _ = try await original.prepareTransfer(account: 0, destinations: [payment])
            throw CheckFailure(errorDescription: "Locked wallet prepared a payment.")
        } catch WalletRPCError.backgroundLocked {}
        print("OK   Locked wallet reached 91, released the power assertion and refused reads and spends")

        // The app should still scan later payments after releasing its assertion.
        try node.generate(2, to: owner)
        try await wait("new blocks while locked") { atTip(wallet, 93) }
        try assertHidden(wallet)
        try await checkPower(active: false)
        wallet.resume(password: password)
        try await wait("same-session resume") { !wallet.busy }
        try require(wallet.screen == .wallet && original === wallet.rpc && wallet.height == 93 &&
                    (wallet.balance?.unlockedBalance ?? 0) > XMR.scale,
                    "Unlock lost the original session or missed the test funds.")
        try node.checkPool(0)
        print("OK   Locked scan continued to 93 and unlock recovered the funds on the same engine")

        let viewKey = try await original.viewKey()
        await wallet.quit()
        wallet.open("Watch", password: password, enrollment: .keys(owner, viewKey, "", 0))
        try await wait("watch import") { !wallet.busy }
        try require(wallet.screen == .welcome && wallet.failure == nil, "Failed to import disposable watch wallet")
        wallet.open("Watch", password: password, startLocked: true)
        try await wait("watch start") { !wallet.busy }
        try assertHidden(wallet)
        try require(wallet.watchOnly, "Watch wallet missing view-only marker")
        try await wait("watch catch-up") { atTip(wallet, 93) }
        wallet.resume(password: "wrong")
        try await wait("watch password check") { !wallet.busy }
        try assertHidden(wallet)
        try require(wallet.failure == LockedFailure.password.rawValue, "Wrong password accepted")
        try node.generate(2, to: owner)
        try await wait("watch update") { atTip(wallet, 95) }
        wallet.resume(password: password)
        try await wait("watch resume") { !wallet.busy }
        try require(wallet.screen == .wallet && wallet.watchOnly && !wallet.canSpend && wallet.height == 95 &&
                    (wallet.balance?.balance ?? 0) > XMR.scale, "Watch wallet missed funds or gained spending access")
        print("OK   Imported watch wallet synced through block 95 across a rejected unlock")
    }

    private static func assertHidden(_ wallet: WalletModel) throws {
        try require(wallet.screen == .locked && wallet.hasSession && wallet.rpc == nil && !wallet.canSpend &&
                    wallet.backup.isEmpty && !wallet.networkSheet && wallet.accessPage == nil &&
                    wallet.balance == nil && wallet.accounts.isEmpty && wallet.addresses.isEmpty &&
                    wallet.transfers.isEmpty && wallet.outputs.isEmpty && wallet.contacts.isEmpty,
                    "Wallet lock left visible data or shut down the scanner.")
    }

    private static func atTip(_ wallet: WalletModel, _ target: UInt64) -> Bool {
        wallet.height == target && wallet.scanProgress.head == target && !wallet.scanProgress.isEstimate &&
        !wallet.busy && !wallet.syncing && !wallet.syncError && !wallet.preventingIdleSleep
    }

    // Inspect only this test process, independently of the model's token.
    private static func checkPower(active: Bool) async throws {
        try await wait("macOS idle sleep assertion", timeout: .seconds(5)) {
            var result: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess else {
                throw CheckFailure(errorDescription: "Cannot read macOS power assertions.")
            }
            // A successful query returns nil on a quiet Mac with no assertions.
            guard let result else { return !active }
            let assertions = result.takeRetainedValue() as NSDictionary
            let ours = assertions[NSNumber(value: getpid())] as? [[String: Any]] ?? []
            let types = ours.compactMap { $0["AssertType"] as? String }
            try require(!types.contains("PreventUserIdleDisplaySleep"), "The test inhibited display sleep.")
            return types.filter { $0 == "PreventUserIdleSystemSleep" }.count == (active ? 1 : 0)
        }
    }

    private static func wait(_ event: String, timeout: Duration = .seconds(45),
                             until ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while try !ready() {
            try require(ContinuousClock.now < deadline, "Timed out waiting for \(event).")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
