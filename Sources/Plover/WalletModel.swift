import AppKit
import SwiftUI
import WalletKit
import LocalAuthentication

enum Screen { case welcome, create, recover, backup, wallet, locked }
// Only fixed messages can appear while the wallet is locked.
enum LockedFailure: String {
    case keychain = "Couldn’t save the password to Keychain. Keep the wallet password for your next unlock."
    case authentication = "Mac authentication didn’t complete. Try again."
    case scanner = "The node is taking too long. Scanning continues. Try unlocking again in a moment."
    case password = "The wallet password wasn’t accepted. Try again."
}

enum Page: String, CaseIterable {
    case overview = "Overview", send = "Send", receive = "Receive"
    case coins = "Outputs", sign = "Offline signing", tools = "Proofs", settings = "Settings"
    var symbol: String {
        switch self {
        case .overview: return "rectangle.grid.2x2"
        case .send: return "arrow.up.right"
        case .receive: return "arrow.down.left"
        case .coins: return "square.stack.3d.up"
        case .sign: return "doc.badge.gearshape"
        case .tools: return "signature"
        case .settings: return "gearshape"
        }
    }
}

enum Enrollment {
    case new
    case words(String, String, UInt64?)
    case keys(String, String, String, UInt64)
}

@MainActor final class WalletModel: ObservableObject {
    @Published var screen: Screen = .welcome
    @Published var page: Page = .overview
    @Published private(set) var changingNode = false
    @Published var chain: Chain = .main
    @Published var route: Route = .automaticTor {
        didSet {
            // Keep a manual choice through an Offline → Tor toggle on this
            // welcome screen. Never carry it over to a different wallet.
            if route != .offline { manualOnion = nil }
        }
    }
    private var manualOnion: String?
    @Published private(set) var connectedOnion: String?
    private var initialNodeHeight: UInt64?
    @Published var name = ""
    @Published var failure: String?
    @Published var busy = false
    @Published var progress = ""
    @Published var notice: String?
    @Published var hidden = false
    @Published var syncing = false
    @Published var scanProgress = ScanProgress()
    @Published var lastScan: Date?
    @Published var syncError = false
    @Published var backup = ""
    @Published var account: UInt32 = 0
    @Published var accounts = [WalletAccount]()
    @Published var addresses = [WalletAddress]()
    @Published var transfers = [WalletTransfer]()
    @Published var outputs = [WalletOutput]()
    @Published var balance: WalletBalance?
    @Published var height: UInt64 = 0 {
        didSet {
            if height > oldValue { lastAdvance = .now }
        }
    }
    @Published var watchOnly = false
    @Published var sessionID = UUID()
    @Published var networkSheet = false
    @Published private(set) var credential: WalletKeychain.Kind?
    @Published private(set) var resuming = false
    @Published private(set) var canCancelResume = false
    private var automaticScanActive = false
    private var savedScanHeight: UInt64 = 0
    private var lastCheckpoint = ContinuousClock.now
    private var openingOnline = false
    private var securing = false
    var hidingDuringTransition: Bool { openingOnline || securing || (resuming && !canCancelResume) }
    private let scanActivity = ScanActivity()
    private var powerMonitor: Task<Void, Never>?
    private var lastAdvance = ContinuousClock.now
    var preventingIdleSleep: Bool { scanActivity.isActive }

    // These are the only diagnostics visible on the lock screen. Read them
    // on the UI timeline even when a height request is waiting behind Tor.
    var batchPending: Bool { (lockedRPC ?? rpc)?.awaitingBatch ?? false }
    var lastBatchActivity: TimeInterval? { (lockedRPC ?? rpc)?.lastBatchActivity }
    @Published private(set) var backgroundPrepared = false
    @AppStorage("syncWhenLocked") var syncWhenLocked = true
    @AppStorage("keepAwake") var keepAwake = true {
        didSet { updateScanActivity() }
    }
    @AppStorage("idleMinutes") var idleMinutes = 0
    @AppStorage("concealOnOpen") var concealOnOpen = false
    private(set) var rpc: WalletRPC?
    private(set) var labelSave: Task<Void, Never>?
    private var editedLabels = [String: (current: String, applied: String)]()
    private var lockedRPC: WalletRPC?
    private var backend: Backend?
    private var work: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var scan: Task<Void, Never>?
    private var shutdown: Task<Void, Never>?
    private var notification: Task<Void, Never>?
    private var pasteCount: Int?
    private var context: LAContext?
    let vault: Vault
    let binaries: URL

    init(storage: URL? = nil, runtime: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        vault = Vault(root: storage ?? support.appendingPathComponent("Plover.noindex"))
        binaries = runtime ?? Bundle.main.resourceURL!.appendingPathComponent("runtime/bin")
        // Start the alpha with test funds on a new Mac. Preserve existing mainnet wallets.
        if vault.names(.main).isEmpty { chain = .stage }
        name = vault.names(chain).first ?? ""
        route = name.isEmpty ? .automaticTor : vault.preferredRoute(for: name, chain: chain)
    }

    var names: [String] { vault.names(chain) }
    var showingDashboard: Bool { screen == .wallet }
    var selectedAccount: WalletAccount? { accounts.first { $0.id == account } }
    var canSpend: Bool { showingDashboard && !watchOnly && !changingNode && route != .offline && lastScan != nil && !syncError }
    var hasSession: Bool { backend != nil || shutdown != nil || context != nil || busy }
    var alertMessage: String {
        guard screen == .locked else { return failure ?? "" }
        return failure.flatMap(LockedFailure.init(rawValue:))?.rawValue ?? "The wallet is still locked. Try again."
    }

    func errorText(_ error: Error) -> String {
        switch error {
        case is EngineError, is WalletKeychain.Failure, is Polyseed.Failure, is WalletRPCError, is TorService.Failure:
            return error.localizedDescription
        case is LAError: return "Mac authentication was cancelled or unavailable."
        default: return "This operation could not be completed. Check the app and wallet folder."
        }
    }

    var keychain: WalletKeychain { WalletKeychain(vault: vault, chain: chain, name: name) }

    func checkSavedPassword() async {
        credential = nil
        guard !name.isEmpty else { return }
        let item = keychain
        let saved = await item.kind()
        if !Task.isCancelled, item == keychain { credential = saved }
    }

    func forgetPassword() async throws {
        // Never remove the only copy of a generated password here.
        guard credential == .saved else { return }
        let item = keychain
        try await item.forget()
        if item == keychain { credential = nil }
    }

    func changePassword(_ rpc: WalletRPC, current: String, new: String) async throws {
        let item = keychain
        let previous = credential
        try Task.checkCancellation()
        guard self.rpc === rpc, screen == .wallet else { throw CancellationError() }
        try await rpc.changePassword(old: current, new: new)
        // Monero rewrites the keys on success. The old credential is now stale.
        if let previous {
            do { try await Task { try await item.forget(kind: previous) }.value }
            catch {
                if self.rpc === rpc { failure = "Password changed. Remove the old entry in Keychain Access." }
            }
            if self.rpc === rpc { credential = nil }
        }
        try Task.checkCancellation()
        do { try await rpc.store() }
        catch {
            if self.rpc === rpc { failure = "Password changed. The wallet cache couldn’t be saved." }
        }
    }

    func unlockFromKeychain(startLocked: Bool = false) {
        guard let credential, !busy, !hasSession, screen == .welcome else { return }
        let item = keychain
        let session = sessionID
        let connection = route
        busy = true
        progress = "Unlocking…"
        work = Task {
            do {
                let password = try await item.password(kind: credential) {
                    try await self.authenticate("Unlock your Plover wallet")
                }
                try Task.checkCancellation()
                guard session == sessionID else { return }
                busy = false
                progress = ""
                guard item == keychain, connection == route, screen == .welcome else { return }
                open(name, password: password, startLocked: startLocked)
            } catch {
                guard session == sessionID else { return }
                busy = false
                progress = ""
                if !(error is CancellationError) { failure = errorText(error) }
            }
        }
    }

    func toggleTor(_ enabled: Bool) {
        guard screen == .welcome, !busy else { return }
        if enabled {
            if route == .offline { route = manualOnion.map(Route.tor) ?? .automaticTor }
        } else {
            if case .tor(let node) = route { manualOnion = node }
            route = .offline
            rememberAutomaticTor(false)
        }
    }

    func selectWallet(_ wallet: String) {
        guard !busy, screen == .welcome, name != wallet else { return }
        name = wallet
        manualOnion = nil
        route = vault.preferredRoute(for: wallet, chain: chain)
    }

    private func rememberAutomaticTor(_ enabled: Bool) {
        guard !name.isEmpty else { return }
        do { try vault.rememberAutomaticTor(enabled, for: name, chain: chain) }
        catch { failure = "Couldn’t save your connection choice. Check the selected connection next time you open this wallet." }
    }

    func applyConnection(chain nextChain: Chain, route nextRoute: Route) {
        guard !busy, screen != .locked else { return }
        if showingDashboard, chain == nextChain, nextRoute == .automaticTor, connectedOnion != nil {
            switchNode()
            return
        }
        if showingDashboard { lock() }
        manualOnion = nil
        chain = nextChain
        route = nextRoute
        if !names.contains(name) { name = names.first ?? "" }
        if nextRoute != .automaticTor { rememberAutomaticTor(false) }
    }

    /// The current node keeps scanning during the comparison. Only the
    /// handoff needs a quiet wallet. Never carry a reviewed transaction
    /// or a successful sync check from one node to another.
    func switchNode() {
        guard showingDashboard, route.usesTor, connectedOnion != nil,
              !busy, let backend, let rpc else { return }
        changingNode = true
        busy = true
        networkSheet = false
        work = Task {
            var paused = false
            defer {
                if self.rpc === rpc, changingNode {
                    busy = false
                    changingNode = false
                    if paused { startTimer() }
                }
            }
            do {
                let choice = try await backend.selectReplacement()
                await labelSave?.value
                try Task.checkCancellation()
                guard self.rpc === rpc, screen == .wallet else { return }
                ticker?.cancel()
                scan?.cancel()
                paused = true
                sessionID = UUID()
                automaticScanActive = false
                syncing = false
                lastScan = nil
                outputs = []
                try await backend.switchTorNode(choice)
                try Task.checkCancellation()
                guard self.rpc === rpc, screen == .wallet else { return }
                connectedOnion = choice.node
                initialNodeHeight = choice.height
                if route != .automaticTor {
                    route = .automaticTor
                    rememberAutomaticTor(true)
                }
                syncError = false
                scanProgress = ScanProgress()
                scanProgress.observe(scanned: height, head: choice.height)
                toast("Connected to another Tor node")
            } catch {
                guard self.rpc === rpc, !Task.isCancelled else { return }
                if case EngineError.engine = error {
                    lock()
                    failure = "Connection lost. Open your wallet to reconnect."
                } else {
                    toast("No other node available. Still using your current node.")
                }
            }
        }
    }

    func open(_ wallet: String, password supplied: String?, enrollment: Enrollment? = nil,
              remember: Bool = false, startLocked: Bool = false) {
        guard !busy, !hasSession else { return }
        guard enrollment != nil || supplied != nil else { return }
        let password = supplied ?? WalletKeychain.generatePassword()
        if startLocked && (enrollment != nil || route == .offline || !syncWhenLocked) {
            failure = "Choose an online connection and enable Keep syncing while locked first."
            return
        }
        do { try vault.validate(wallet, chain: chain, creating: enrollment != nil) }
        catch { failure = errorText(error); return }
        let scope = enrollment == nil ? vault : Vault(root: vault.root.appendingPathComponent("Enroll-\(UUID())"))
        let engine = Backend(binaries: binaries, vault: scope)
        backend = engine
        let session = sessionID
        let active: Route = enrollment == nil ? route : .offline
        openingOnline = active != .offline && syncWhenLocked
        if active != .offline { startPowerMonitor() }
        busy = true
        progress = enrollment == nil ? (active.usesTor ? "Connecting…" : "Unlocking…") : "Preparing wallet…"
        work = Task { [self] in
            defer {
                if enrollment != nil { try? FileManager.default.removeItem(at: scope.root) }
            }
            do {
                let client = try await engine.start(chain: chain, route: active)
                try Task.checkCancellation()
                let chosen = await engine.selectedOnion
                let initialHeight = await engine.initialNodeHeight
                try Task.checkCancellation()
                if enrollment == nil { progress = "Unlocking…" }
                rpc = client
                var isView = false
                switch enrollment {
                case .none:
                    try await client.openWallet(name: wallet, password: password)
                case .new:
                    try await client.createWallet(name: wallet, password: password)
                case .words(let phrase, let offset, let height):
                    var restore = height ?? 0
                    var mnemonic = phrase
                    if phrase.split(separator: " ").count == 16 {
                        let seed = try Polyseed.recover(phrase)
                        mnemonic = seed.mnemonic
                        restore = height ?? chain.restoreHeight(on: seed.birthday)
                    }
                    try await client.restoreWallet(name: wallet, password: password, seed: mnemonic,
                                                   height: restore, offset: offset)
                case .keys(let address, let view, let spend, let height):
                    try await client.restoreKeys(name: wallet, password: password, address: address,
                                                 viewKey: view, spendKey: spend, height: height)
                    isView = spend.isEmpty
                }
                try Task.checkCancellation()
                if let enrollment {
                    try await client.setViewOnly(isView)
                    try await client.store()
                    var words: String?
                    if case .new = enrollment { words = try await client.seed() }
                    try await client.closeWallet()
                    await engine.stop()
                    try Task.checkCancellation()
                    // Publish the encrypted files only after the local credential exists.
                    // Use the destination identity, never the staging directory.
                    let item = WalletKeychain(vault: vault, chain: chain, name: wallet)
                    if supplied == nil { try await item.remember(password, kind: .generated) }
                    do {
                        try Task.checkCancellation()
                        try vault.adopt(wallet, chain: chain, from: scope)
                    } catch {
                        if supplied == nil {
                            // The enrolment task may already be cancelled.
                            await Task { try? await item.forget(kind: .generated) }.value
                        }
                        throw error
                    }
                    name = wallet
                    rpc = nil
                    if let words {
                        backup = words
                        screen = .backup
                    } else {
                        lock()
                        toast("Wallet restored. Unlock it to start scanning.")
                        return
                    }
                } else {
                    let importedWatch = try await client.isViewOnly()
                    try Task.checkCancellation()
                    watchOnly = importedWatch ?? true
                    name = wallet
                    connectedOnion = chosen
                    initialNodeHeight = initialHeight
                    if startLocked || screen == .locked {
                        // Don't request balances, addresses or history on the
                        // way to the lock screen. Start the scan only after the
                        // wallet has confirmed it dropped spending authority.
                        let scanned = try await client.height()
                        try Task.checkCancellation()
                        height = scanned
                        scanProgress = ScanProgress(estimatedHead: chain.estimatedHead())
                        scanProgress.observe(scanned: height, head: initialHeight)
                    } else {
                        try await reload(client)
                    }
                    try Task.checkCancellation()
                    if active != .offline && syncWhenLocked && importedWatch == true {
                        // The marker only selects an attempt. Monero must
                        // confirm this is a watch-only wallet on every lock.
                        backgroundPrepared = true
                    } else if active != .offline && !watchOnly && syncWhenLocked {
                        // Configure once while we have the verified password. Never
                        // keep a copy for the lock timer or for later unlocking.
                        do {
                            try await client.setupBackgroundSync(name: wallet, directory: vault.folder(chain),
                                                                 password: password)
                            try Task.checkCancellation()
                            backgroundPrepared = true
                        } catch {
                            try Task.checkCancellation()
                            backgroundPrepared = false
                            toast("View-only sync unavailable. Locking will close this wallet.")
                        }
                    }
                    if (startLocked || screen == .locked) && (!backgroundPrepared || !syncWhenLocked) {
                        lock()
                        failure = "This wallet couldn’t start view-only sync. The wallet was closed."
                        return
                    }
                    if remember {
                        do {
                            try await keychain.remember(password)
                            try Task.checkCancellation()
                            credential = .saved
                        } catch {
                            try Task.checkCancellation()
                            if startLocked || screen == .locked {
                                openingOnline = false
                                rememberAutomaticTor(active == .automaticTor)
                                beginLockedSync(client)
                                failure = LockedFailure.keychain.rawValue
                                return
                            }
                            failure = "Wallet unlocked, but the password couldn’t be saved to Keychain. Keep your wallet password."
                        }
                    }
                    rememberAutomaticTor(active == .automaticTor)
                    openingOnline = false
                    if startLocked || screen == .locked {
                        guard backgroundPrepared, syncWhenLocked else { lock(); return }
                        beginLockedSync(client)
                        return
                    }
                    hidden = concealOnOpen
                    screen = .wallet
                    startTimer()
                }
                busy = false
                progress = ""
            } catch {
                await engine.stop()
                guard session == sessionID else { return }
                openingOnline = false
                stopPowerMonitor()
                if screen == .locked { screen = .welcome }
                backend = nil
                connectedOnion = nil
                initialNodeHeight = nil
                rpc = nil
                busy = false
                progress = ""
                if case WalletRPCError.server(-22) = error, credential == .generated {
                    // A user-set password may have been written just before a
                    // crash or a failure to remove the old Keychain item.
                    credential = nil
                    failure = "The Keychain password no longer opens this wallet. Enter your wallet password or restore from backup."
                } else if !(error is CancellationError) { failure = errorText(error) }
            }
        }
    }

    // The assertion spans UI locks and wallet2 handoffs. Keep the watchdog
    // independent of RPC waits so a silent node cannot block sleep forever.
    private func startPowerMonitor() {
        lastAdvance = .now
        powerMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.updateScanActivity()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        updateScanActivity()
    }

    private func updateScanActivity() {
        let catchingUp = scanProgress.remaining.map { $0 > 0 } ?? (lastScan == nil)
        scanActivity.setActive(powerMonitor != nil && keepAwake && backend != nil && route != .offline
                               && catchingUp && lastAdvance.duration(to: .now) < .seconds(600))
    }

    private func stopPowerMonitor() {
        powerMonitor?.cancel()
        powerMonitor = nil
        scanActivity.setActive(false)
    }

    private func clearSessionUI() {
        sessionID = UUID()
        labelSave?.cancel()
        labelSave = nil
        editedLabels.removeAll()
        changingNode = false
        resuming = false
        canCancelResume = false
        notification?.cancel()
        notice = nil
        context?.invalidate()
        context = nil
        work?.cancel()
        scan?.cancel()
        ticker?.cancel()
        work = nil
        scan = nil
        ticker = nil
        clearPaste()
        backup = ""
        failure = nil
        progress = ""
        balance = nil
        accounts = []
        transfers = []
        account = 0
        lastScan = nil
        syncError = false
        syncing = false
        addresses = []
        outputs = []
        networkSheet = false
        page = .overview
    }

    func lock() {
        guard shutdown == nil else { return }
        stopPowerMonitor()
        openingOnline = false
        securing = false
        // A cancelled enrollment must finish rolling back a newly created
        // Keychain item before the app quits or the name can be used again.
        let enrollment = (screen == .create || screen == .recover) ? work : nil
        let engine = backend
        backend = nil
        connectedOnion = nil
        initialNodeHeight = nil
        automaticScanActive = false
        savedScanHeight = 0
        lastCheckpoint = .now
        manualOnion = nil
        rpc?.invalidate()
        lockedRPC?.invalidate()
        rpc = nil
        lockedRPC = nil
        clearSessionUI()
        height = 0
        scanProgress = ScanProgress()
        credential = nil
        backgroundPrepared = false
        watchOnly = false
        screen = .welcome
        if !names.contains(name) { name = names.first ?? ""; route = .offline }
        guard let engine else { busy = false; return }
        busy = true
        shutdown = Task {
            await engine.stop()
            await enrollment?.value
            busy = false
            shutdown = nil
        }
    }

    func navigate(to destination: Page) {
        guard showingDashboard, !busy || changingNode else { return }
        page = destination
    }

    // Never leaves an open session intact. The five-minute fallback
    // clears unattended setup and password screens.
    var idleInterval: TimeInterval { idleMinutes > 0 ? Double(idleMinutes) * 60 : 300 }

    func handleIdle(seconds: TimeInterval) {
        guard seconds >= idleInterval, screen != .wallet || idleMinutes > 0 else { return }
        if screen == .welcome && !hasSession {
            sessionID = UUID() // discard any password entry
        } else {
            lockForPrivacy()
        }
    }

    /// Keep the current route only when wallet2 can drop spending authority.
    /// Any ambiguous transition goes through the normal process shutdown.
    func lockForPrivacy() {
        if screen == .welcome && openingOnline && syncWhenLocked {
            // If the user walks away immediately after submitting a password,
            // finish opening straight into the scanner. Never show the wallet.
            screen = .locked
            networkSheet = false
            balance = nil
            accounts = []
            transfers = []
            addresses = []
            progress = "Starting locked sync…"
            return
        }
        if screen == .locked {
            // A repeated system lock must cancel a queued unlock, but the
            // scanner is already view-only until the password RPC begins.
            if canCancelResume { cancelResume() }
            else if resuming { lock() }
            return
        }
        guard screen == .wallet, syncWhenLocked, !busy || changingNode, backgroundPrepared,
              route != .offline, let client = rpc else { lock(); return }
        beginLockedSync(client)
    }

    private func beginLockedSync(_ client: WalletRPC) {
        let previousScan = lastScan
        let activeRefresh = syncing || batchPending || changingNode
        let switching = changingNode ? backend : nil
        clearSessionUI()
        lastScan = previousScan
        rpc = nil
        lockedRPC = client
        screen = .locked
        let session = sessionID
        securing = true
        busy = true
        progress = "Locking…"
        work = Task {
            do {
                try await client.startBackgroundSync(refreshing: activeRefresh,
                                                     watchWallet: watchOnly ? name : nil)
                guard session == sessionID else { return }
                // A switch may have completed just as the screen locked.
                if let switching {
                    let selected = await switching.selectedOnion
                    let head = await switching.initialNodeHeight
                    guard session == sessionID else { return }
                    if let selected, selected != connectedOnion {
                        connectedOnion = selected
                        initialNodeHeight = head
                        route = .automaticTor
                        rememberAutomaticTor(true)
                        scanProgress = ScanProgress()
                        scanProgress.observe(scanned: height, head: head)
                    }
                    automaticScanActive = false
                }
                securing = false
                // Monero keeps its existing automatic refresh timer through
                // this transition. Resetting it queues behind the next batch.
                progress = ""
                busy = false
                monitorBackground(client, enable: !automaticScanActive)
            } catch {
                guard session == sessionID else { return }
                lock()
                toast("Sync stopped. Wallet fully closed.")
            }
        }
    }

    private func monitorBackground(_ client: WalletRPC, enable: Bool) {
        let session = sessionID
        syncing = scanProgress.remaining != 0
        ticker = Task {
            var needsTimer = enable
            while !Task.isCancelled {
                do {
                    guard let backend, await backend.isRunning else { throw EngineError.engine }
                    try Task.checkCancellation()
                    if needsTimer {
                        try await client.autoRefresh(true, period: 12)
                        try Task.checkCancellation()
                        automaticScanActive = true
                        needsTimer = false
                    }
                    let next = try await client.height()
                    try Task.checkCancellation()
                    guard session == sessionID else { return }
                    observeBatch(next, after: height, from: client)
                    if height != next { lastScan = Date() }
                    height = next
                    updateScanActivity()
                    syncError = false
                    syncing = scanProgress.remaining != 0
                    try await checkpointScan(client, at: next)
                } catch WalletRPCError.connection {
                    // A single local RPC timeout is not evidence the scanner
                    // stopped. The server handles RPCs only between batches.
                    guard !Task.isCancelled, session == sessionID else { return }
                    syncError = true
                    syncing = true
                } catch {
                    guard !Task.isCancelled, session == sessionID else { return }
                    lock()
                    toast("Background sync stopped. Wallet closed.")
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func selectAccount(_ index: UInt32) {
        guard !busy, account != index else { return }
        run { try await self.reload($0, account: index) }
    }

    private func observeBatch(_ next: UInt64, after previous: UInt64, from client: WalletRPC) {
        let reported = client.reportedNodeHeight
        if previous <= 1 && next > 10_000 && reported != nil {
            // The jump to a restore birthday isn't measured scanning work.
            scanProgress = ScanProgress()
        }
        scanProgress.observe(scanned: next, head: reported ?? initialNodeHeight)
    }

    private func checkpointScan(_ client: WalletRPC, at next: UInt64) async throws {
        guard next != savedScanHeight, lastCheckpoint.duration(to: .now) >= .seconds(30) else { return }
        try await client.store()
        try Task.checkCancellation()
        savedScanHeight = next
        lastCheckpoint = .now
    }

    func cancelResume() {
        guard screen == .locked, canCancelResume else { return }
        context?.invalidate()
        work?.cancel()
        // Only the task which owns this operation restores the timer. Keep the
        // cancellation gate set until it exits, including on repeated locks.
        progress = "Keeping sync active…"
    }

    func resume(password: String) {
        guard !password.isEmpty else { return }
        resume { password }
    }

    func resumeFromKeychain() {
        guard let credential else { return }
        let item = keychain
        resume {
            try await item.password(kind: credential) {
                try await self.authenticate("Unlock your Plover wallet")
            }
        }
    }

    private func resume(using credential: @escaping @MainActor () async throws -> String) {
        guard screen == .locked, !busy, let client = lockedRPC else { return }
        let session = sessionID
        busy = true
        resuming = true
        canCancelResume = true
        progress = "Unlocking…"
        failure = nil
        work = Task {
            defer {
                if session == sessionID {
                    busy = false
                    resuming = false
                    canCancelResume = false
                    progress = ""
                }
            }
            let password: String
            do {
                try Task.checkCancellation()
                password = try await credential()
                try Task.checkCancellation()
            } catch {
                if session == sessionID && !Task.isCancelled && !(error is CancellationError) {
                    failure = LockedFailure.authentication.rawValue
                }
                return
            }
            guard session == sessionID else { return }
            ticker?.cancel()
            // Pause at a safe boundary *before* submitting a credential to
            // wallet2. No second download can race password verification,
            // the view-only cache merge or the reads to rebuild the UI.
            automaticScanActive = false
            do {
                try await client.autoRefresh(false, timeout: 360)
                try Task.checkCancellation()
            } catch {
                guard session == sessionID else { return }
                // Even if the pause reached the server, the spend key is
                // still absent. Restore scanning after cancellation/timeout.
                monitorBackground(client, enable: true)
                if !Task.isCancelled {
                    failure = LockedFailure.scanner.rawValue
                }
                return
            }
            guard session == sessionID else { return }
            canCancelResume = false
            do {
                do {
                    if watchOnly {
                        try await client.resumeWatchWallet(name: name, password: password)
                        guard try await client.isViewOnly() == true else { throw EngineError.engine }
                    } else {
                        try await client.stopBackgroundSync(password: password)
                    }
                } catch WalletRPCError.server(-22) {
                    guard session == sessionID else { return }
                    failure = LockedFailure.password.rawValue
                    monitorBackground(client, enable: true)
                    return
                }
                try Task.checkCancellation()
                guard session == sessionID else { return }
                rpc = client
                lockedRPC = nil
                try await reload(client)
                try Task.checkCancellation()
                guard session == sessionID else { return }
                lastScan = nil
                syncing = false
                syncError = false
                hidden = concealOnOpen
                screen = .wallet
                page = .overview
                startTimer()
            } catch {
                guard session == sessionID else { return }
                lock()
                failure = "Sync stopped. Reopen the wallet to continue."
            }
        }
    }

    func quit() async {
        lock()
        await shutdown?.value
    }

    func run(_ body: @escaping @MainActor (WalletRPC) async throws -> Void) {
        guard screen == .wallet, !busy, let rpc else { return }
        let session = sessionID
        busy = true
        work = Task {
            defer { if sessionID == session { busy = false } }
            do {
                try Task.checkCancellation()
                guard session == sessionID, self.rpc === rpc, screen == .wallet else { return }
                try await body(rpc)
            }
            catch is CancellationError { }
            catch { if sessionID == session { failure = errorText(error) } }
        }
    }

    func reload(_ client: WalletRPC, account index: UInt32? = nil, pool: Bool = false) async throws {
        let id = index ?? account
        let summary = try await client.accounts()
        let total = try await client.balance(account: id)
        var list = try await client.receivingAddresses(account: id)
        var history = try await client.transfers(account: id, includePool: pool)
        let current = try await client.height()
        try Task.checkCancellation()
        guard rpc === client, index != nil || account == id else { return }
        if screen == .locked && openingOnline {
            height = current
            scanProgress.observe(scanned: current, head: initialNodeHeight)
            return
        }
        if !pool && account == id {
            let confirmed = Set(history.map(\.txid))
            history += transfers.filter { $0.type == "pool" && !confirmed.contains($0.txid) }
        }
        // A new address may have been created while the scan read history.
        if account == id && list.count < addresses.count {
            let received = Set(list.map(\.id))
            list += addresses.filter { !received.contains($0.id) }
        }
        if account != id { outputs = []; page = .overview }
        account = id
        accounts = summary
        balance = total
        addresses = list
        // Remove acknowledged edits once both local lists reflect them.
        for (key, edit) in editedLabels {
            if edit.current == edit.applied,
               addresses.contains(where: { $0.address == key && $0.label == edit.current }),
               !accounts.contains(where: { $0.baseAddress == key && $0.label != edit.current }) {
                editedLabels[key] = nil
            } else { displayLabel(edit.current, for: key) }
        }
        transfers = history
        height = current
        if route != .offline { scanProgress.observe(scanned: current, head: client.reportedNodeHeight ?? initialNodeHeight) }
    }

    func storeAndReload(_ rpc: WalletRPC, account: UInt32? = nil) async throws {
        try await rpc.store()
        try await reload(rpc, account: account)
    }

    private func startTimer() {
        ticker = Task {
            var nextRefresh = ContinuousClock.now
            while !Task.isCancelled {
                guard let backend, await backend.isRunning else {
                    if !Task.isCancelled { lock(); failure = "Connection lost. The wallet has been locked." }
                    break
                }
                guard !Task.isCancelled else { return }
                if syncing, let reported = rpc?.reportedNodeHeight,
                   scanProgress.isEstimate || scanProgress.head != reported {
                    scanProgress.observe(scanned: height, head: reported)
                }
                if !busy && !syncing && ContinuousClock.now >= nextRefresh {
                    refresh()
                    nextRefresh = .now + .seconds(45)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func refresh() {
        guard screen == .wallet, !syncing, !busy, route != .offline, let rpc else { return }
        syncing = true
        scanProgress = ScanProgress(estimatedHead: lastScan == nil ? chain.estimatedHead() : nil)
        scanProgress.observe(scanned: height, head: rpc.reportedNodeHeight ?? initialNodeHeight)
        let session = sessionID
        scan = Task {
            defer {
                if session == sessionID {
                    scanProgress.discardEstimate()
                    syncing = false
                }
            }
            do {
                // wallet2's automatic refresh yields between block batches.
                // Checkpoint long restores, then explicitly confirm the tip.
                // When the scanner has just reached the reported tip, go
                // straight to an explicit refresh. Never grant spending
                // access on the basis of a height report.
                let hint = rpc.reportedNodeHeight ?? initialNodeHeight
                let atReportedHead = height > 0 && height == hint
                if lastScan == nil && !atReportedHead {
                    try await rpc.autoRefresh(true, period: 12)
                    try Task.checkCancellation()
                    automaticScanActive = true
                    var previous = height
                    var unchangedSince = ContinuousClock.now
                    while true {
                        try await Task.sleep(for: .seconds(2))
                        let next = try await rpc.height()
                        try Task.checkCancellation()
                        // A reported tip is a scheduling hint only. Always
                        // run an explicit refresh before enabling payments.
                        observeBatch(next, after: previous, from: rpc)
                        if rpc.reportedNodeHeight == next {
                            height = next
                            break
                        }
                        if next == previous {
                            // Let wallet2 yield between batches. A single
                            // blocking refresh can monopolize its RPC thread
                            // for the entire restore on a slow connection.
                            let quiet = unchangedSince.duration(to: .now)
                            let head = rpc.reportedNodeHeight ?? initialNodeHeight
                            if quiet >= .seconds(360) { throw WalletRPCError.connection }
                            if quiet >= .seconds(14), !rpc.awaitingBatch, (head ?? next) <= next { break }
                            continue
                        }
                        unchangedSince = .now
                        previous = next
                        height = next
                        try await checkpointScan(rpc, at: next)
                    }
                    automaticScanActive = false
                    try await rpc.autoRefresh(false)
                }
                _ = try await rpc.refresh()
                try await rpc.store()
                try await reload(rpc, pool: true)
                try Task.checkCancellation()
                scanProgress.observe(scanned: height, head: rpc.reportedNodeHeight)
                initialNodeHeight = nil
                syncError = false
                lastScan = Date()
                updateScanActivity()
            } catch {
                if session == sessionID {
                    scanProgress.observe(scanned: height, head: rpc.reportedNodeHeight)
                    syncError = true
                    automaticScanActive = false
                    try? await rpc.autoRefresh(false)
                }
            }
        }
    }

    func authenticate(_ reason: String) async throws {
        let auth = LAContext()
        context = auth
        defer { if context === auth { context = nil } }
        guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    func toast(_ text: String) {
        notification?.cancel()
        notice = text
        notification = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { notice = nil }
        }
    }

    func copy(_ text: String) {
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let counter = board.changeCount
        pasteCount = counter
        toast("Copied on this Mac for 60 seconds")
        Task {
            try? await Task.sleep(for: .seconds(60))
            if counter == pasteCount { clearPaste() }
        }
    }

    private func clearPaste() {
        if NSPasteboard.general.changeCount == pasteCount { NSPasteboard.general.clearContents() }
        pasteCount = nil
    }

    func amount(_ value: UInt64) -> String { hidden ? "••••••" : XMR.format(value) }
}

extension WalletModel {
    // Monero shares the account name with address zero. Match by address so
    // the same subaddress index in a different account is never touched.
    private func displayLabel(_ label: String, for key: String) {
        if let i = accounts.firstIndex(where: { $0.baseAddress == key }), accounts[i].label != label {
            accounts[i].label = label
        }
        if let i = addresses.firstIndex(where: { $0.address == key }), addresses[i].label != label {
            addresses[i].label = label
        }
    }

    func rename(_ label: String, address index: UInt32 = 0) {
        guard screen == .wallet, !busy, let rpc,
              let row = addresses.first(where: { $0.id == index }) else { return }
        guard label != row.label else { return }
        let key = row.address, owner = account, session = sessionID
        editedLabels[key] = (label, editedLabels[key]?.applied ?? row.label)
        displayLabel(label, for: key)

        // Keep edits ordered without making navigation wait on wallet2.
        let previous = labelSave
        labelSave = Task {
            await previous?.value
            guard sessionID == session, self.rpc === rpc, editedLabels[key]?.current == label else { return }
            do {
                if index == 0 { try await rpc.labelAccount(account: owner, label: label) }
                else { try await rpc.labelAddress(account: owner, index: index, label: label) }
                guard sessionID == session, self.rpc === rpc else { return }
                editedLabels[key]?.applied = label
                try await rpc.store()
            } catch {
                guard sessionID == session, self.rpc === rpc, let edit = editedLabels[key],
                      edit.current == label else { return }
                editedLabels[key]?.current = edit.applied
                displayLabel(edit.applied, for: key)
                failure = "Couldn’t save the label. Check it after reopening your wallet."
            }
        }
    }
}
