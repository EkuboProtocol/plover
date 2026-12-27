import SwiftUI
import WalletKit

// Keep compatibility with the standalone Command Line Tools' SwiftUI SDK.
typealias ViewState<Value> = SwiftUI.State<Value>

#if !INTERFACE_CHECK
@main
#endif
struct PloverApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var wallet = WalletModel()

    init() {
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        var core = rlimit(rlim_cur: 0, rlim_max: 0)
        _ = setrlimit(RLIMIT_CORE, &core)
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false,
                                                  "NSAutomaticSpellingCorrectionEnabled": false,
                                                  "NSAutomaticTextReplacementEnabled": false])
    }

    var body: some Scene {
        Window("Plover", id: "wallet") {
            RootView()
                .environmentObject(wallet)
                .frame(minWidth: 920, minHeight: 660)
                .onAppear {
                    delegate.wallet = wallet
                    NSApp.activate(ignoringOtherApps: true)
                }
                .background(WindowPolicy())
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1030, height: 710)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    if wallet.showingDashboard { wallet.navigate(to: .settings) }
                    else if wallet.screen != .locked { wallet.networkSheet = true }
                }.keyboardShortcut(",").disabled(wallet.busy || wallet.screen == .backup || wallet.screen == .locked)
            }
            CommandMenu("Wallet") {
                Button("Lock Wallet") { wallet.lockForPrivacy() }
                    .keyboardShortcut("l").disabled(wallet.screen == .locked && !wallet.canCancelResume)
                Button("Stop Sync and Close Wallet") { wallet.lock() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Divider()
                Button(wallet.showingDashboard && wallet.hidden ? "Show Amounts" : "Hide Amounts") { wallet.hidden.toggle() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .disabled(!wallet.showingDashboard)
                Button("Refresh") { wallet.refresh() }.keyboardShortcut("r")
                    .disabled(wallet.route == .offline || wallet.screen != .wallet || wallet.syncing)
                Divider()
                ForEach(Array(Page.allCases.prefix(5).enumerated()), id: \.element) { i, page in
                    Button(page.rawValue) { wallet.navigate(to: page) }
                        .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
                        .disabled(wallet.busy || !wallet.showingDashboard)
                }
            }
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static let clearUnlockEntry = Notification.Name("PloverClearUnlockEntry")
    weak var wallet: WalletModel?
    private var activity: TimeInterval = ProcessInfo.processInfo.systemUptime

    func observeSessionLocks(system: NotificationCenter, distributed: NotificationCenter) {
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                      NSWorkspace.screensDidSleepNotification] {
            system.addObserver(self, selector: #selector(lockNow), name: event, object: nil)
        }
        distributed.addObserver(self, selector: #selector(lockNow),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        observeSessionLocks(system: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default())
        NotificationCenter.default.addObserver(self, selector: #selector(minimized),
                                               name: NSWindow.didMiniaturizeNotification, object: nil)
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            self.activity = ProcessInfo.processInfo.systemUptime
            return event
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in
                guard let wallet = self.wallet else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - self.activity
                guard elapsed >= wallet.idleInterval else { return }
                self.activity = now
                NotificationCenter.default.post(name: Self.clearUnlockEntry, object: nil)
                wallet.handleIdle(seconds: elapsed)
            }
        }
    }

    @objc func minimized() { if wallet?.lockOnMinimize == true { lockNow() } }
    @objc func lockNow() {
        activity = ProcessInfo.processInfo.systemUptime
        guard let wallet else { return }
        if wallet.screen == .locked {
            // A later sleep or idle event must never complete a pending unlock.
            NotificationCenter.default.post(name: Self.clearUnlockEntry, object: nil)
            if wallet.resuming { wallet.lockForPrivacy() }
        } else if wallet.hasSession || wallet.screen != .welcome {
            wallet.lockForPrivacy()
        } else {
            wallet.sessionID = UUID()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let wallet, wallet.hasSession else { return .terminateNow }
        Task {
            await wallet.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct WindowPolicy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            view.window?.isRestorable = false
            view.window?.sharingType = .none
            view.window?.isMovableByWindowBackground = true
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct RootView: View {
    @EnvironmentObject var wallet: WalletModel

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch wallet.screen {
                case .welcome: Welcome()
                case .create, .recover: Setup()
                case .backup: Backup()
                case .wallet, .viewing: Dashboard()
                case .locked: LockedWallet()
                }
            }
            .id(wallet.sessionID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.paper)
            .autocorrectionDisabled()
            .disableWritingTools()
            .tint(.ember)
            .ignoresSafeArea()
            if wallet.screen != .locked, let notice = wallet.notice {
                Text(notice).fontWeight(.medium).padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(radius: 8, y: 4)
                    .padding(.bottom, 22).allowsHitTesting(false)
            }
        }
        .sheet(isPresented: Binding(
            get: { wallet.screen != .locked && wallet.networkSheet },
            set: { wallet.networkSheet = $0 && wallet.screen != .locked }
        )) { NetworkSettings().environmentObject(wallet) }
        .alert("Plover", isPresented: Binding(get: { wallet.failure != nil && wallet.accessPage == nil }, set: { if !$0 { wallet.failure = nil } })) {
            Button("OK") { wallet.failure = nil }
        } message: {
            Text(wallet.alertMessage)
        }
    }
}

extension View {
    @ViewBuilder func disableWritingTools() -> some View {
        if #available(macOS 15, *) { self.writingToolsBehavior(.disabled) } else { self }
    }
    func card(_ padding: CGFloat = 20) -> some View {
        self.padding(padding).background(Color.mist, in: RoundedRectangle(cornerRadius: 15))
    }
    func entry() -> some View {
        self.textFieldStyle(.plain).padding(.horizontal, 13).frame(minHeight: 40)
            .background(Color.mist, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.17)))
    }
}

struct ActionStyle: ButtonStyle {
    var prominent = true
    var wide = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 17).frame(maxWidth: wide ? .infinity : nil).frame(height: 41)
            .foregroundStyle(prominent ? .white : Color.primary)
            .background(prominent ? Color.ember : Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.44)
            .contentShape(Rectangle())
    }
}

struct Field<Content: View>: View {
    let label: String
    let content: Content
    init(_ label: String, @ViewBuilder content: () -> Content) { self.label = label; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            content
        }
    }
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 8) {
            Shore(icon: true).frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 8))
            Text("Plover").font(.system(size: 22, weight: .semibold, design: .rounded)).tracking(-0.7)
        }
    }
}

struct CopyButton: View {
    @EnvironmentObject var wallet: WalletModel
    let value: String
    var body: some View {
        Button { wallet.copy(value) } label: { Image(systemName: "doc.on.doc") }
            .buttonStyle(.borderless).help("Copy on this Mac for 60 seconds")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var abbreviated: String { count > 25 ? "\(prefix(12))…\(suffix(10))" : self }
}
