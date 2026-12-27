import SwiftUI
import WalletKit

struct Preferences: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var rescan = false

    var body: some View {
        Form {
            Section("Connection") {
                HStack {
                    Text("\(wallet.chain.rawValue) · \(wallet.route.title)")
                    Spacer()
                    if wallet.route == .automaticTor, wallet.connectedOnion != nil {
                        Button("Switch node") { wallet.switchNode() }
                            .help("Compare other Tor nodes and switch to a responsive one.")
                    }
                    Button("Connection…") { wallet.networkSheet = true }
                }
                if let node = wallet.connectedOnion {
                    DisclosureGroup("Node details") {
                        LabeledContent("Selection", value: wallet.route == .automaticTor ? "Automatic" : "Manual")
                        HStack {
                            Text(node).font(.caption.monospaced()).fixedSize(horizontal: false, vertical: true)
                            CopyButton(value: node)
                        }
                    }
                } else if case .local(let port) = wallet.route {
                    Text("127.0.0.1:\(String(port))").font(.body.monospaced())
                }
            }
            Section {
                Toggle("Hide amounts when opening a wallet", isOn: $wallet.concealOnOpen)
                Picker("Lock after inactivity", selection: $wallet.idleMinutes) {
                    Text("Never").tag(0)
                    ForEach([1, 3, 5, 10, 15, 30, 60], id: \.self) { n in
                        Text(n == 1 ? "1 minute" : "\(n) minutes").tag(n)
                    }
                }
            } header: {
                Text("Privacy")
            } footer: {
                if wallet.idleMinutes == 0 {
                    Text(wallet.watchOnly
                         ? "Lock your Mac or press ⌘L to hide this wallet."
                         : "Anyone using this wallet can sign payments until you lock your Mac or press ⌘L.")
                }
            }
            Section {
                Toggle("Keep syncing while locked", isOn: $wallet.syncWhenLocked)
                Toggle("Prevent idle sleep while catching up", isOn: $wallet.keepAwake)
                    .help("Uses more battery. Plover lets the Mac sleep after ten minutes without progress.")
            } header: {
                Text("Background sync")
            } footer: {
                Text(syncNote)
            }
            WalletSecurityControls()
            Section {
                DisclosureGroup("Wallet maintenance") {
                    Button("Show wallet folder in Finder") {
                        NSWorkspace.shared.open(wallet.vault.folder(wallet.chain))
                    }
                    Button("Rescan blockchain…") { rescan = true }
                        .disabled(wallet.syncing || wallet.route == .offline)
                }
                DisclosureGroup("About Plover") {
                    Text("Plover 0.1.7 · Monero 0.18.5.5 · Tor 0.4.9.18")
                    Text("Independent open-source software. This alpha has not received an independent security audit.")
                    Text("Includes Polyseed © 2020–2021 tevador and data from Feather Wallet.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Show licenses") {
                        if let resources = Bundle.main.resourceURL {
                            NSWorkspace.shared.open(resources.appendingPathComponent("ThirdParty"))
                        }
                    }
                }
            }
        }.formStyle(.grouped).padding(.horizontal, 8).disabled(wallet.busy)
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

    private var syncNote: String {
        if wallet.route == .offline { return "Offline wallets close when locked." }
        guard wallet.syncWhenLocked else { return "Locking closes the wallet and stops syncing." }
        guard wallet.backgroundPrepared else { return "Reopen the wallet online to enable sync while locked." }
        return wallet.keepAwake
            ? "The screen can sleep while Plover syncs with your view key. Press ⇧⌘L to stop syncing."
            : "Plover can scan with your view key while locked until the Mac sleeps."
    }
}

private struct WalletSecurityControls: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var password = ""
    @ViewState private var newPassword = ""
    @ViewState private var confirmation = ""
    @ViewState private var changing = false
    @ViewState private var showKeys = false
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
            }.onChange(of: changing) { _, expanded in
                if !expanded { password = ""; newPassword = ""; confirmation = "" }
            }
            DisclosureGroup(wallet.watchOnly ? "View key" : "Recovery phrase and keys", isExpanded: $showKeys) {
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
                Text("Mac authentication reveals one item for one minute.")
                    .font(.callout).foregroundStyle(.secondary)
                if !wallet.watchOnly {
                    Text("Keep your original words and offset. The exported Monero phrase already includes the offset. Leave the offset empty when restoring from that phrase.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.onChange(of: showKeys) { _, shown in if !shown { hide() } }
        }.onDisappear { hide() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hide() }
            .alert("Reveal \(secretTitle.lowercased())?", isPresented: $warning) {
                Button("Cancel", role: .cancel) {}
                Button("Authenticate") {
                    wallet.run { rpc in
                        try await wallet.authenticate("Reveal your \(secretTitle.lowercased()) in Plover")
                        let value: String
                        switch secretTitle {
                        case "Recovery phrase" where !wallet.watchOnly: value = try await rpc.seed()
                        case "Private view key": value = try await rpc.viewKey()
                        case "Private spend key" where !wallet.watchOnly: value = try await rpc.spendKey()
                        default: return
                        }
                        try Task.checkCancellation()
                        guard NSApp.isActive, showKeys, wallet.screen == .wallet,
                              wallet.page == .settings, wallet.rpc === rpc else { return }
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
