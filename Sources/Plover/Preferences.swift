import SwiftUI
import WalletKit

struct Preferences: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var rescan = false
    @ViewState private var stopSync = false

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
                    if wallet.screen == .wallet {
                        Button("Rescan blockchain…") { rescan = true }.disabled(wallet.syncing || wallet.route == .offline)
                    }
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
                if wallet.screen == .wallet {
                    Picker("Payment approval", selection: Binding(get: { wallet.paymentApproval },
                                                                  set: wallet.changePaymentApproval)) {
                        Text("Mac authentication every time").tag(PaymentApproval.always)
                        Text("Allow recent Mac authentication").tag(PaymentApproval.recentMac)
                        Text("Allow any recent wallet unlock").tag(PaymentApproval.recentUnlock)
                    }
                    Text(approvalNote).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Background sync") {
                Toggle("Keep syncing while locked", isOn: Binding(
                    get: { wallet.syncWhenLocked },
                    set: { enabled in
                        if wallet.screen == .viewing && !enabled { stopSync = true }
                        else if wallet.screen == .wallet { wallet.syncWhenLocked = enabled }
                    }
                ))
                Text(syncNote).font(.callout).foregroundStyle(.secondary)
                Toggle("Prevent idle sleep while catching up", isOn: $wallet.keepAwake)
                Text("The screen can still lock and sleep. This uses more battery until Plover catches up or goes ten minutes without progress.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if wallet.screen == .wallet {
                WalletSecurityControls()
            } else if wallet.screen == .viewing {
                Section("Wallet security") {
                    Button("Unlock wallet controls…") { wallet.accessPage = .settings }
                    Text("Unlock to manage passwords, keys and payment approval, or to rescan the blockchain.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("About Plover") {
                Text("Plover 0.1.6 · Monero 0.18.5.5 · Tor 0.4.9.18")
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
            .alert("Stop syncing and close the wallet?", isPresented: $stopSync) {
                Button("Cancel", role: .cancel) {}
                Button("Turn off and close", role: .destructive) {
                    guard wallet.screen == .viewing, !wallet.busy else { return }
                    wallet.syncWhenLocked = false
                    wallet.lock()
                }
            } message: {
                Text("This scan is running in view-only mode. Turning off background sync closes this wallet now. Future locks will also stop syncing.")
            }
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

    private var approvalNote: String {
        switch wallet.paymentApproval {
        case .always:
            return "Use Mac authentication for every payment, even after unlocking."
        case .recentMac:
            return "After a Keychain unlock, you can confirm one payment within two minutes without another Mac prompt. A password unlock doesn’t qualify. Locking clears approval."
        case .recentUnlock:
            return "Anyone using this Mac can confirm one payment within two minutes of a wallet unlock, including a password unlock. Locking clears approval."
        }
    }

    private var syncNote: String {
        guard wallet.syncWhenLocked else { return "Locking the wallet or your Mac stops sync and closes the wallet." }
        guard wallet.backgroundPrepared else { return "This session will close on lock. Reopen the wallet online to enable background sync." }
        return "Lock your Mac or press ⌘L to hide wallet details and keep scanning with the view key. Press ⇧⌘L to stop sync and close the wallet."
    }
}

// The view-only dashboard never creates credential fields or secret reveal controls.
private struct WalletSecurityControls: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var password = ""
    @ViewState private var newPassword = ""
    @ViewState private var confirmation = ""
    @ViewState private var changing = false
    @ViewState private var secret = ""
    @ViewState private var secretTitle = ""
    @ViewState private var warning = false
    @ViewState private var expiration: Task<Void, Never>?

    var body: some View {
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
                        wallet.clearPaymentAuthorization()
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
        }.onDisappear { hide() }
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
                        guard wallet.screen == .wallet, wallet.page == .settings, wallet.rpc === rpc else { return }
                        secret = value
                        expiration = Task {
                            try? await Task.sleep(for: .seconds(60))
                            if !Task.isCancelled { secret = "" }
                        }
                    }
                }
            } message: { Text("Make sure nobody can see or record your screen. Sharing wallet secrets can reveal payments or give someone control of all funds.") }
    }

    private func reveal(_ name: String) -> some View {
        Button(name + "…") { secretTitle = name; warning = true }
    }
    private func hide() { expiration?.cancel(); secret = "" }
}
