import SwiftUI
import WalletKit

struct Preferences: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var password = ""
    @ViewState private var newPassword = ""
    @ViewState private var confirmation = ""
    @ViewState private var changing = false
    @ViewState private var secret = ""
    @ViewState private var secretTitle = ""
    @ViewState private var warning = false
    @ViewState private var rescan = false
    @ViewState private var expiration: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Network", value: "\(wallet.chain.rawValue) · \(wallet.route.title)")
                if let node = wallet.connectedOnion {
                    LabeledContent("Tor node", value: wallet.route == .automaticTor ? "Automatic" : "Manual")
                    HStack { Text(node).font(.caption.monospaced()); CopyButton(value: node) }
                }
                if case .local(let port) = wallet.route {
                    Text("127.0.0.1:\(String(port))").font(.body.monospaced())
                }
                HStack {
                    Button("Change connection…") { wallet.networkSheet = true }
                    Spacer()
                    Button("Rescan blockchain…") { rescan = true }.disabled(wallet.syncing || wallet.route == .offline)
                }
            }
            Section("Privacy") {
                Picker("Lock after inactivity", selection: $wallet.idleMinutes) {
                    Text("Never").tag(0)
                    ForEach([1, 3, 5, 10, 15, 30, 60], id: \.self) { n in
                        Text(n == 1 ? "1 minute" : "\(n) minutes").tag(n)
                    }
                }
                if wallet.idleMinutes == 0 {
                    Text(wallet.watchOnly
                        ? "The wallet stays visible until you lock it or your Mac."
                        : wallet.syncWhenLocked && wallet.backgroundPrepared
                            ? "After five idle minutes, Overview stays visible and scanning continues without spending access. Lock your Mac or press ⌘L to hide wallet details."
                            : "This wallet can’t switch to view-only sync. It closes after five idle minutes to protect spending access.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Lock on minimize", isOn: $wallet.lockOnMinimize)
                Toggle("Hide amounts when opening a wallet", isOn: $wallet.concealOnOpen)
                Toggle("Keep syncing while locked", isOn: $wallet.syncWhenLocked)
                Text("⌘L keeps the connection and view key active for scanning on eligible online wallets. ⇧⌘L closes the wallet and stops sync.")
                    .font(.callout).foregroundStyle(.secondary)
                if wallet.syncWhenLocked && !wallet.backgroundPrepared {
                    Text("This session will close on lock. Reopen a full wallet online to enable background sync.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Wallet security") {
                if wallet.savedPassword {
                    Button("Forget saved password on this Mac") {
                        wallet.run { _ in
                            try await wallet.forgetPassword()
                            wallet.toast("Removed from Keychain")
                        }
                    }
                    Text("Plover asks for Mac authentication before using your saved password. Changing it removes the saved copy.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup("Change password", isExpanded: $changing) {
                    SecureField("Current password", text: $password)
                    SecureField("New password", text: $newPassword)
                    SecureField("Confirm password", text: $confirmation)
                    let issue = passwordIssue(newPassword, confirmation: confirmation)
                    if let issue, !newPassword.isEmpty || !confirmation.isEmpty {
                        Text(issue).foregroundStyle(.secondary)
                    }
                    Button("Change password") {
                        wallet.run { rpc in
                            defer { password = ""; newPassword = ""; confirmation = "" }
                            try await rpc.changePassword(old: password, new: newPassword)
                            if wallet.savedPassword {
                                do { try await wallet.forgetPassword() }
                                catch {
                                    wallet.failure = "Password changed. Remove the old saved password in Keychain Access."
                                    return
                                }
                            }
                            try await rpc.store()
                            changing = false
                            wallet.toast("Password changed")
                        }
                    }.disabled(password.isEmpty || issue != nil)
                }
                if secret.isEmpty {
                    HStack {
                        if !wallet.watchOnly { reveal("Recovery phrase") }
                        reveal("Private view key")
                        if !wallet.watchOnly { reveal("Private spend key") }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(secretTitle).font(.headline)
                        Text(secret).font(.body.monospaced()).privacySensitive()
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Hide now") { hide() }
                    }
                }
                Text("Secrets are shown for one minute after Mac authentication. Keep the original words and offset. The exported Monero phrase already includes the offset. Restore that phrase with the offset field empty.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Show wallet folder in Finder") {
                    NSWorkspace.shared.open(wallet.vault.folder(wallet.chain))
                }
            }
            Section("About Plover") {
                Text("Plover 0.1.5 · Monero 0.18.5.5 · Tor 0.4.9.18")
                Text("Independent open-source software. This build has not received an independent security audit. Test recovery before using a wallet.")
                    .foregroundStyle(.secondary)
                Text("Includes Polyseed © 2020–2021 tevador and data from Feather Wallet.").font(.callout)
                Button("Show licenses") {
                    if let resources = Bundle.main.resourceURL {
                        NSWorkspace.shared.open(resources.appendingPathComponent("ThirdParty"))
                    }
                }
            }
        }.formStyle(.grouped).padding(.horizontal, 8).disabled(wallet.busy)
            .onDisappear { hide() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hide() }
            .alert("Reveal \(secretTitle.lowercased())?", isPresented: $warning) {
                Button("Cancel", role: .cancel) {}
                Button("Authenticate") {
                    wallet.run { rpc in
                        try await wallet.authenticate("Reveal your \(secretTitle.lowercased()) in Plover")
                        let value: String
                        switch secretTitle {
                        case "Recovery phrase": value = try await rpc.seed()
                        case "Private view key": value = try await rpc.viewKey()
                        default: value = try await rpc.spendKey()
                        }
                        try Task.checkCancellation()
                        guard wallet.page == .settings else { return }
                        secret = value
                        expiration = Task {
                            try? await Task.sleep(for: .seconds(60))
                            if !Task.isCancelled { secret = "" }
                        }
                    }
                }
            } message: { Text("Make sure nobody can see or record your screen. Sharing wallet secrets can reveal payments or give someone control of all funds.") }
            .alert("Rescan blockchain?", isPresented: $rescan) {
                Button("Cancel", role: .cancel) {}
                Button("Rescan") {
                    wallet.run { rpc in
                        wallet.lastScan = nil
                        try await rpc.rescanBlockchain()
                        try await wallet.storeAndReload(rpc)
                        wallet.toast("Rescan completed")
                    }
                }
            } message: { Text("The wallet will rebuild its transaction history from the restore height. This can take a long time over Tor.") }
    }

    private func reveal(_ name: String) -> some View {
        Button(name + "…") { secretTitle = name; warning = true }
    }
    private func hide() { expiration?.cancel(); secret = "" }
}
