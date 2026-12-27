import AppKit
import SwiftUI
import WalletKit
import LocalAuthentication

enum Screen { case welcome, create, recover, backup, wallet, viewing, locked }
// Only fixed messages can appear while the wallet is locked.
enum LockedFailure: String {
    case keychain = "Couldn’t save the password to Keychain. Keep the wallet password for your next unlock."
    case authentication = "Mac authentication didn’t complete. Try again or enter your wallet password."
    case scanner = "The node is taking too long. Scanning continues. Try unlocking again in a moment."
    case password = "The wallet password wasn’t accepted. Try again."
}

enum Page: String, CaseIterable {
    case overview = "Overview", send = "Send", receive = "Receive", contacts = "Contacts"
    case coins = "Outputs", sign = "Offline signing", tools = "Proofs", settings = "Settings"
    var symbol: String {
        switch self {
        case .overview: return "rectangle.grid.2x2"
        case .send: return "arrow.up.right"
        case .receive: return "arrow.down.left"
        case .contacts: return "person.crop.rectangle.stack"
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
    @Published var accessPage: Page?
    @Published private(set) var overviewDelayed = false
    @Published private(set) var pendingAccount: UInt32?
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
    private var skipOnNextConnection: String?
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
    @Published var contacts = [WalletContact]()
    @Published var transfers = [WalletTransfer]()
    @Published var outputs = [WalletOutput]()
    @Published var balance: WalletBalance?
    @Published var height: UInt64 = 0 {
        didSet {
            if height > oldValue { lastAdvance = .now }
        }
    }
    @Published var watchOnly = false
    @Published var pendingRecipient = ""
    @Published var sessionID = UUID()
    @Published var networkSheet = false
    @Published private(set) var savedPassword = false
    @Published private(set) var resuming = false
    @Published private(set) var canCancelResume = false
    private var automaticScanActive = false
    private var savedScanHeight: UInt64 = 0
    private var lastCheckpoint = ContinuousClock.now
    private var openingOnline = false
    private var securing = false
    var hidingDuringTransition: Bool { openingOnline || securing || (resuming && !canCancelResume) }
    private var paymentAuthorization = PaymentAuthorization()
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
    @AppStorage("paymentApproval") private(set) var paymentApproval = PaymentApproval.recentMac {
        didSet { paymentAuthorization.clear() }
    }
    @AppStorage("idleMinutes") var idleMinutes = 0
    @AppStorage("lockOnMinimize") var lockOnMinimize = false
    @AppStorage("concealOnOpen") var concealOnOpen = false
    private(set) var rpc: WalletRPC?
    private var lockedRPC: WalletRPC?
    private var backend: Backend?
    private var work: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var scan: Task<Void, Never>?
    private var overviewRead: Task<Void, Never>?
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
    var showingDashboard: Bool { screen == .wallet || screen == .viewing }
    var selectedAccount: WalletAccount? { accounts.first { $0.id == account } }
    var canSpend: Bool { screen == .wallet && !watchOnly && route != .offline && lastScan != nil && !syncError }
    var hasSession: Bool { backend != nil || shutdown != nil || context != nil || busy }
    var alertMessage: String {
        guard screen == .locked || (screen == .viewing && accessPage != nil) else { return failure ?? "" }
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
        savedPassword = false
        guard !name.isEmpty else { return }
        let item = keychain
        let saved = await item.containsPassword()
        if !Task.isCancelled, item == keychain { savedPassword = saved }
    }

    func forgetPassword() async throws {
        paymentAuthorization.clear()
        let item = keychain
        try await item.forget()
        if item == keychain { savedPassword = false }
    }

    func unlockFromKeychain(startLocked: Bool = false) {
        guard savedPassword, !busy, !hasSession, screen == .welcome else { return }
        let item = keychain
        let session = sessionID
        let connection = route
        busy = true
        progress = "Waiting for Mac authentication…"
        work = Task {
            do {
                var verifiedAt = ContinuousClock.now
                let password = try await item.password {
                    try await self.authenticate("Unlock your Plover wallet with the saved password")
                    verifiedAt = .now
                }
                try Task.checkCancellation()
                guard session == sessionID else { return }
                busy = false
                progress = ""
                guard item == keychain, connection == route, screen == .welcome else { return }
                open(name, password: password, startLocked: startLocked, macUnlock: verifiedAt)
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
        skipOnNextConnection = nil
        route = vault.preferredRoute(for: wallet, chain: chain)
    }

    private func rememberAutomaticTor(_ enabled: Bool) {
        guard !name.isEmpty else { return }
        do { try vault.rememberAutomaticTor(enabled, for: name, chain: chain) }
        catch { failure = "Couldn’t save your connection choice. Check the selected connection next time you open this wallet." }
    }

    func applyConnection(chain nextChain: Chain, route nextRoute: Route) {
        guard !busy, screen != .locked else { return }
        let skip = nextRoute == .automaticTor && chain == nextChain ? connectedOnion : nil
        if showingDashboard { lock() }
        manualOnion = nil
        skipOnNextConnection = skip
        chain = nextChain
        route = nextRoute
        if !names.contains(name) { name = names.first ?? "" }
        if nextRoute != .automaticTor { rememberAutomaticTor(false) }
    }

    func open(_ wallet: String, password: String, enrollment: Enrollment? = nil,
              remember: Bool = false, startLocked: Bool = false) {
        open(wallet, password: password, enrollment: enrollment, remember: remember,
             startLocked: startLocked, macUnlock: nil)
    }

    private func open(_ wallet: String, password: String, enrollment: Enrollment? = nil,
                      remember: Bool = false, startLocked: Bool, macUnlock: ContinuousClock.Instant?) {
        guard !busy, !hasSession else { return }
        let authenticatedAt = macUnlock ?? .now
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
        progress = enrollment == nil ? "Unlocking wallet…" : "Preparing wallet offline…"
        work = Task { [self] in
            defer {
                if enrollment != nil { try? FileManager.default.removeItem(at: scope.root) }
            }
            do {
                let client = try await engine.start(chain: chain, route: active,
                                                   skippingOnion: skipOnNextConnection, checking: { attempt, total in
                    Task { @MainActor [weak self] in
                        if self?.sessionID == session && self?.busy == true {
                            self?.progress = "Checking Tor node \(attempt) of \(total)…"
                        }
                    }
                }) { percent in
                    Task { @MainActor [weak self] in
                        if self?.sessionID == session && self?.busy == true {
                            self?.progress = percent < 100 ? "Connecting to Tor · \(percent)%" : "Unlocking wallet…"
                        }
                    }
                }
                try Task.checkCancellation()
                let chosen = await engine.selectedOnion
                let initialHeight = await engine.initialNodeHeight
                try Task.checkCancellation()
                if enrollment == nil { progress = "Unlocking wallet…" }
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
                    try vault.adopt(wallet, chain: chain, from: scope)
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
                    watchOnly = importedWatch ?? true
                    try Task.checkCancellation()
                    name = wallet
                    connectedOnion = chosen
                    initialNodeHeight = initialHeight
                    if startLocked || screen == .locked {
                        // Don't request balances, addresses or history on the
                        // way to the lock screen. Start the scan only after the
                        // wallet has confirmed it dropped spending authority.
                        height = try await client.height()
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
                            savedPassword = true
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
                    skipOnNextConnection = nil
                    rememberAutomaticTor(active == .automaticTor)
                    openingOnline = false
                    if startLocked || screen == .locked {
                        guard backgroundPrepared, syncWhenLocked else { lock(); return }
                        beginLockedSync(client)
                        return
                    }
                    hidden = concealOnOpen
                    // A restore can spend minutes in one network request. Drop
                    // spending access before that first pull, so locking or
                    // leaving the Mac won't need a reply from a busy scanner.
                    // A head estimate can only select the more restricted mode.
                    if backgroundPrepared && !watchOnly && failure == nil &&
                        Self.longCatchUp(scanned: height, target: initialHeight ?? (active.usesTor ? chain.estimatedHead() : nil)) {
                        if initialHeight == nil {
                            scanProgress = ScanProgress(estimatedHead: chain.estimatedHead())
                            scanProgress.observe(scanned: height, head: nil)
                        }
                        beginLockedSync(client, showOverview: true)
                        return
                    }
                    screen = .wallet
                    paymentAuthorization.record(session: session, policy: paymentApproval, usedKeychain: macUnlock != nil,
                                                authenticatedAt: authenticatedAt)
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
                if !(error is CancellationError) { failure = errorText(error) }
            }
        }
    }

    static func longCatchUp(scanned: UInt64, target: UInt64?) -> Bool {
        // Roughly one day of blocks. Never infer completion from this hint.
        guard let target, target > scanned else { return false }
        return target - scanned >= 720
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

    private func clearSessionUI(keepingOverview: Bool = false) {
        paymentAuthorization.clear()
        sessionID = UUID()
        accessPage = nil
        overviewDelayed = false
        pendingAccount = nil
        resuming = false
        canCancelResume = false
        notification?.cancel()
        notice = nil
        context?.invalidate()
        context = nil
        work?.cancel()
        scan?.cancel()
        overviewRead?.cancel()
        overviewRead = nil
        ticker?.cancel()
        work = nil
        scan = nil
        ticker = nil
        clearPaste()
        backup = ""
        failure = nil
        progress = ""
        if !keepingOverview {
            balance = nil
            accounts = []
            transfers = []
            account = 0
        } else {
            transfers.removeAll { $0.type == "pool" }
        }
        lastScan = nil
        syncError = false
        syncing = false
        addresses = []
        contacts = []
        outputs = []
        pendingRecipient = ""
        networkSheet = false
        page = .overview
    }

    func lock() {
        guard shutdown == nil else { return }
        stopPowerMonitor()
        openingOnline = false
        securing = false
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
        savedPassword = false
        backgroundPrepared = false
        watchOnly = false
        screen = .welcome
        if !names.contains(name) { name = names.first ?? ""; route = .offline }
        guard let engine else { busy = false; return }
        busy = true
        shutdown = Task {
            await engine.stop()
            busy = false
            shutdown = nil
        }
    }

    func navigate(to destination: Page) {
        guard !busy, showingDashboard else { return }
        let instructions = destination == .sign && !watchOnly && route != .offline
        if screen == .viewing && destination != .overview && destination != .settings && !instructions {
            accessPage = destination
        } else {
            page = destination
        }
    }

    /// Inactivity can retire spending access without interrupting a scan or
    /// concealing the overview. Manual and system locks always hide it.
    var idleInterval: TimeInterval { idleMinutes > 0 ? Double(idleMinutes) * 60 : 300 }

    func handleIdle(seconds: TimeInterval) {
        let timed = idleMinutes > 0
        guard seconds >= idleInterval else { return }
        if !timed && screen == .wallet {
            if watchOnly && !busy { return }
            if syncWhenLocked, backgroundPrepared, !busy, !watchOnly, route != .offline, let client = rpc {
                beginLockedSync(client, showOverview: true)
                return
            }
        }
        if !timed && screen == .viewing {
            if canCancelResume { cancelResume() }
            else if resuming { lock() }
            else if accessPage != nil { failure = nil; accessPage = nil }
            return
        }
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
            contacts = []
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
        if screen == .viewing {
            if securing {
                // A display sleep may follow idle lock before the first
                // start_background_sync reply. Keep that request alive.
                balance = nil
                accounts = []
                transfers = []
                account = 0
                screen = .locked
                return
            }
            // Already scanning without the spend key. Hide locally even if
            // the daemon won't return the current batch for several minutes.
            guard let client = lockedRPC, !resuming || canCancelResume else { lock(); return }
            do { try client.hideBackgroundView() }
            catch { lock(); return }
            let previousScan = lastScan
            clearSessionUI()
            lastScan = previousScan
            busy = false
            screen = .locked
            monitorBackground(client, enable: !automaticScanActive)
            return
        }
        guard screen == .wallet, syncWhenLocked, !busy, backgroundPrepared,
              route != .offline, let client = rpc else { lock(); return }
        beginLockedSync(client)
    }

    private func beginLockedSync(_ client: WalletRPC, showOverview: Bool = false) {
        let previousScan = lastScan
        let activeRefresh = syncing || batchPending
        clearSessionUI(keepingOverview: showOverview)
        lastScan = previousScan
        rpc = nil
        lockedRPC = client
        screen = showOverview ? .viewing : .locked
        let session = sessionID
        securing = true
        busy = true
        progress = "Securing wallet for background sync…"
        work = Task {
            do {
                try await client.startBackgroundSync(allowViewing: showOverview, refreshing: activeRefresh,
                                                     watchWallet: watchOnly ? name : nil)
                guard session == sessionID else { return }
                if showOverview && screen == .locked { try client.hideBackgroundView() }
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
            var displayedHeight: UInt64?
            var lastRead: ContinuousClock.Instant?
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
                    let readDue = lastRead.map { $0.duration(to: .now) >= .seconds(30) } ?? true
                    if screen == .viewing && overviewRead == nil &&
                        ((displayedHeight != next && (!syncing || readDue)) || (overviewDelayed && readDue)) {
                        displayedHeight = next
                        lastRead = .now
                        readOverview(client, account: pendingAccount ?? account)
                    }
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
        guard !busy, account != index || pendingAccount != nil else { return }
        if screen == .viewing, let client = lockedRPC {
            pendingAccount = account == index ? nil : index
            overviewDelayed = false
            readOverview(client, account: index)
        } else {
            run { try await self.reload($0, account: index) }
        }
    }

    private func readOverview(_ client: WalletRPC, account index: UInt32) {
        let session = sessionID
        overviewRead?.cancel()
        overviewRead = Task {
            defer { if !Task.isCancelled && session == sessionID { overviewRead = nil } }
            do {
                let summary = try await client.accounts()
                let total = try await client.balance(account: index)
                let history = try await client.transfers(account: index, includePool: false)
                try Task.checkCancellation()
                guard session == sessionID, screen == .viewing, lockedRPC === client else { return }
                account = index
                pendingAccount = nil
                accounts = summary
                balance = total
                transfers = history
                overviewDelayed = false
            } catch {
                guard !Task.isCancelled, session == sessionID else { return }
                // Continue scanning. Never present the previous balance as current.
                overviewDelayed = true
            }
        }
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
        guard screen == .locked || screen == .viewing, canCancelResume else { return }
        context?.invalidate()
        work?.cancel()
        accessPage = nil
        // Only the task which owns this operation restores the timer. Keep the
        // cancellation gate set until it exits, including on repeated locks.
        progress = "Keeping sync active…"
    }

    func resume(password: String) {
        guard !password.isEmpty else { return }
        let submitted = ContinuousClock.now
        resume { (password, submitted) }
    }

    func resumeFromKeychain() {
        guard savedPassword else { return }
        let item = keychain
        resume(usingKeychain: true) {
            var verifiedAt = ContinuousClock.now
            let password = try await item.password {
                try await self.authenticate("Resume your Plover wallet with the saved password")
                verifiedAt = .now
            }
            return (password, verifiedAt)
        }
    }

    private func resume(usingKeychain: Bool = false,
                        using credential: @escaping @MainActor () async throws -> (String, ContinuousClock.Instant)) {
        guard screen == .locked || screen == .viewing, !busy, let client = lockedRPC else { return }
        let session = sessionID
        let destination = accessPage ?? .overview
        let viewing = screen == .viewing
        busy = true
        resuming = true
        canCancelResume = true
        progress = usingKeychain ? "Waiting for Mac authentication…" : "Unlocking wallet…"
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
            let authenticatedAt: ContinuousClock.Instant
            do {
                try Task.checkCancellation()
                (password, authenticatedAt) = try await credential()
                try Task.checkCancellation()
            } catch {
                if session == sessionID && !Task.isCancelled && !(error is CancellationError) {
                    failure = LockedFailure.authentication.rawValue
                }
                return
            }
            guard session == sessionID else { return }
            ticker?.cancel()
            overviewRead?.cancel()
            overviewRead = nil
            pendingAccount = nil
            progress = batchPending ? "Waiting for Monero to finish downloading blocks…" : "Unlocking wallet…"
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
            progress = "Checking password and applying scanned payments…"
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
                progress = "Loading balances…"
                rpc = client
                lockedRPC = nil
                try await reload(client)
                try Task.checkCancellation()
                guard session == sessionID else { return }
                lastScan = nil
                syncing = false
                syncError = false
                if !viewing { hidden = concealOnOpen }
                overviewDelayed = false
                accessPage = nil
                screen = .wallet
                page = destination
                paymentAuthorization.record(session: session, policy: paymentApproval, usedKeychain: usingKeychain,
                                            authenticatedAt: authenticatedAt)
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
            do { try await body(rpc) }
            catch is CancellationError { }
            catch { if sessionID == session { failure = errorText(error) } }
        }
    }

    func reload(_ client: WalletRPC, account index: UInt32? = nil, pool: Bool = false) async throws {
        let id = index ?? account
        let summary = try await client.accounts()
        let total = try await client.balance(account: id)
        let list = try await client.receivingAddresses(account: id)
        let book = try await client.addressBook()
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
        if account != id { outputs = []; pendingRecipient = ""; page = .overview }
        account = id
        accounts = summary
        balance = total
        addresses = list
        contacts = book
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
            var tick = 0
            while !Task.isCancelled {
                guard let backend, await backend.isRunning else {
                    if !Task.isCancelled { lock(); failure = "Connection lost. The wallet has been locked." }
                    break
                }
                if syncing, let reported = rpc?.reportedNodeHeight,
                   scanProgress.isEstimate || scanProgress.head != reported {
                    scanProgress.observe(scanned: height, head: reported)
                }
                if tick % 15 == 0 && !busy && !syncing { refresh() }
                tick += 1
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
                let atReportedHead = rpc.reportedNodeHeight == height && rpc.reportedNodeHeight != nil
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
                        // Keep the node's display-only report separate from all
                        // sync decisions. Completion still requires refresh().
                        observeBatch(next, after: previous, from: rpc)
                        if rpc.reportedNodeHeight == next {
                            height = next
                            break
                        }
                        if next == previous {
                            // A quiet sample between batches is normal on Tor.
                            // Give the automatic refresher a full 12-second period
                            // before asking for a blocking final confirmation.
                            if unchangedSince.duration(to: .now) >= .seconds(14) { break }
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

    func clearPaymentAuthorization() { paymentAuthorization.clear() }

    func changePaymentApproval(_ next: PaymentApproval) {
        guard screen == .wallet, !busy, next != paymentApproval else { return }
        if next == .always || (next == .recentMac && paymentApproval == .recentUnlock) {
            paymentApproval = next
            return
        }
        run { client in
            try await self.authenticate("Change how Plover confirms payments after unlock")
            guard self.screen == .wallet, client === self.rpc else { throw CancellationError() }
            self.paymentApproval = next
        }
    }

    // A single explicit payment confirmation may use a fresh unlock. This
    // never applies to password retrieval or revealing wallet secrets.
    func authorizePayment(_ reason: String, using client: WalletRPC) async throws {
        try Task.checkCancellation()
        guard screen == .wallet, rpc === client, busy else { throw CancellationError() }
        let session = sessionID
        let approved = paymentAuthorization.consume(for: session, policy: paymentApproval)
        if !approved { try await authenticate(reason) }
        try Task.checkCancellation()
        guard screen == .wallet, rpc === client, session == sessionID else { throw CancellationError() }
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
