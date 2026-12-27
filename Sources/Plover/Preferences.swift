import SwiftUI
import WalletKit

struct Preferences: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var rescan = false
    @ViewState private var editingPassword = false
    @ViewState private var revealed: RevealedSecret?

    var body: some View {
        Form {
            Section("Connection") {
                HStack {
                    Text("\(wallet.chain.rawValue) · \(wallet.route.title)")
                    if wallet.route.usesTor {
                        Text(wallet.route == .automaticTor ? "Automatic" : "Manual").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if wallet.route == .automaticTor, wallet.connectedOnion != nil {
                        Button("Switch node") { wallet.switchNode() }
                    }
                    Button("Change…") { wallet.networkSheet = true }.accessibilityLabel("Change connection")
                }
                if let node = wallet.connectedOnion {
                    HStack {
                        Text(verbatim: node).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        CopyButton(value: node).accessibilityLabel("Copy node address")
                    }
                } else if case .local(let port) = wallet.route {
                    Text("127.0.0.1:\(String(port))").font(.body.monospaced())
                }
            }
            Section {
                HStack {
                    Text(wallet.credential == nil ? "Wallet password" : "Mac Keychain")
                    Spacer()
                    if wallet.credential == .saved {
                        Button("Forget saved password") {
                            wallet.run { _ in
                                try await wallet.forgetPassword()
                                wallet.toast("Removed from Keychain")
                            }
                        }
                    }
                    Button(wallet.credential == .generated ? "Set password…" : "Change password…") {
                        editingPassword = true
                    }
                }
                if !wallet.watchOnly { secretRow(.phrase) }
                secretRow(.view)
                if !wallet.watchOnly { secretRow(.spend) }
            } header: {
                Text("Wallet security")
            } footer: {
                Text("Only reveal secrets in private. Mac authentication shows one item for 60 seconds.")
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
                if wallet.idleMinutes == 0 && !wallet.watchOnly {
                    Text("Anyone using this wallet can sign payments until you lock your Mac or press ⌘L.")
                }
            }
            Section {
                Toggle("Keep syncing while locked", isOn: $wallet.syncWhenLocked)
                Toggle("Prevent idle sleep while catching up", isOn: $wallet.keepAwake)
                    .help("Uses more battery. Plover lets the Mac sleep after ten minutes without progress.")
            } header: {
                Text("Background sync")
            } footer: {
                if wallet.route == .offline { Text("Offline wallets close when locked.") }
                else if !wallet.syncWhenLocked { Text("Locking closes the wallet and stops syncing.") }
                else if !wallet.backgroundPrepared { Text("Reopen the wallet online to sync while locked.") }
            }
            Section {
                HStack {
                    Button("Show wallet folder") { NSWorkspace.shared.open(wallet.vault.folder(wallet.chain)) }
                    Spacer()
                    Button("Rescan blockchain…") { rescan = true }
                        .disabled(wallet.syncing || wallet.route == .offline)
                }
            }
            HStack(spacing: 12) {
                Shore(icon: true).frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Plover 0.1.8 alpha").font(.headline)
                    Text("Monero 0.18.5.5 · Tor 0.4.9.18").foregroundStyle(.secondary)
                    Text("Unaudited. Use test funds only.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Licenses") {
                    if let resources = Bundle.main.resourceURL {
                        NSWorkspace.shared.open(resources.appendingPathComponent("ThirdParty"))
                    }
                }
            }.accessibilityElement(children: .contain).accessibilityLabel("About Plover")
        }
        .formStyle(.grouped).padding(.horizontal, 8).disabled(wallet.busy)
        .sheet(isPresented: $editingPassword) { PasswordEditor().environmentObject(wallet) }
        .sheet(item: $revealed) { item in
            SecretView(item: item)
                .task {
                    try? await Task.sleep(for: .seconds(60))
                    if !Task.isCancelled { revealed = nil }
                }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in revealed = nil }
        .onDisappear { revealed = nil }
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
        } message: { Text("Rebuilding your transaction history from the restore height can take a long time over Tor.") }
    }

    private func secretRow(_ kind: RevealedSecret.Kind) -> some View {
        HStack {
            Text(kind.rawValue)
            Spacer()
            Button("Show…") {
                wallet.run { rpc in
                    try await wallet.authenticate("Show your \(kind.rawValue.lowercased()) in Plover")
                    try Task.checkCancellation()
                    let value: String
                    switch kind {
                    case .phrase where !wallet.watchOnly: value = try await rpc.seed()
                    case .view: value = try await rpc.viewKey()
                    case .spend where !wallet.watchOnly: value = try await rpc.spendKey()
                    default: return
                    }
                    try Task.checkCancellation()
                    guard NSApp.isActive, wallet.screen == .wallet, wallet.page == .settings, wallet.rpc === rpc else { return }
                    revealed = RevealedSecret(kind: kind, value: value)
                }
            }.accessibilityLabel("Show \(kind.rawValue.lowercased())")
        }
    }
}

struct PasswordEditor: View {
    @EnvironmentObject var wallet: WalletModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var current = ""
    @ViewState private var password = ""
    @ViewState private var confirm = ""
    @ViewState private var errorMessage: String?
    private enum Input { case current, new, confirm }
    @FocusState private var focus: Input?

    private var managed: Bool { wallet.credential == .generated }
    private var valid: Bool {
        (managed || !current.isEmpty) && passwordIssue(password, confirmation: confirm) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(managed ? "Set wallet password" : "Change wallet password").font(.title2.bold())
            if wallet.credential != nil {
                Text(managed ? "You’ll use this password instead of your Mac login." : "Changing your password removes the saved copy from Keychain.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !managed { field("Current password", $current, .current) }
            field("New password", $password, .new)
            field("Confirm new password", $confirm, .confirm)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            } else if !confirm.isEmpty, let issue = passwordIssue(password, confirmation: confirm) {
                Text(issue).foregroundStyle(.red)
            }
            HStack {
                if wallet.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(managed ? "Set password" : "Change password", action: save)
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }.controlSize(.large)
        }
        .padding(28).frame(width: 440).disabled(wallet.busy).interactiveDismissDisabled(wallet.busy)
        .onAppear { focus = managed ? .new : .current }
        .onDisappear { current = ""; password = ""; confirm = "" }
    }

    private func field(_ label: String, _ text: Binding<String>, _ input: Input) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).fontWeight(.medium).accessibilityHidden(true)
            SecureField("", text: text).accessibilityLabel(label).privacySensitive()
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($focus, equals: input)
                .onChange(of: text.wrappedValue) { errorMessage = nil }
                .onSubmit {
                    switch input {
                    case .current: focus = .new
                    case .new: focus = .confirm
                    case .confirm: save()
                    }
                }
        }
    }

    private func save() {
        guard valid, !wallet.busy else { return }
        wallet.run { rpc in
            do {
                var old = current
                if managed {
                    old = try await wallet.keychain.password(kind: .generated) {
                        try await wallet.authenticate("Set a password for your Plover wallet")
                    }
                }
                try await wallet.changePassword(rpc, current: old, new: password)
                try Task.checkCancellation()
                dismiss()
                wallet.toast("Password updated")
            } catch {
                if !Task.isCancelled { errorMessage = wallet.errorText(error) }
            }
        }
    }
}

struct RevealedSecret: Identifiable {
    enum Kind: String { case phrase = "Recovery phrase", view = "Private view key", spend = "Private spend key" }
    let kind: Kind
    let value: String
    var id: Kind { kind }
}

struct SecretView: View {
    @Environment(\.dismiss) private var dismiss
    let item: RevealedSecret

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(item.kind.rawValue).font(.title2.bold())
            if item.kind == .phrase {
                RecoveryWords(words: item.value.split(separator: " ").map(String.init))
                Text("Store these words offline. This phrase already includes any seed offset. Leave the offset blank when restoring it.")
            } else {
                Text(verbatim: item.value).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).card()
                Text(item.kind == .spend ? "Anyone with this key can spend your funds." : "Anyone with this key can see incoming payments.")
            }
            HStack {
                Text("Hides after 60 seconds or when you leave Plover.").foregroundStyle(.secondary)
                Spacer()
                Button("Hide now") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.privacySensitive().padding(28).frame(width: item.kind == .phrase ? 680 : 548)
    }
}
