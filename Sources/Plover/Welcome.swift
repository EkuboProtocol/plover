import SwiftUI
import WalletKit

struct Welcome: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var startLocked = false
    private var scanOnly: Bool { startLocked && wallet.syncWhenLocked && wallet.route != .offline }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ZStack(alignment: .bottomLeading) {
                    Shore()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Plover").font(.system(size: 48, weight: .semibold, design: .rounded)).tracking(-1.8)
                        Text("Monero wallet for Mac").font(.system(size: 16, weight: .medium)).opacity(0.78)
                    }.foregroundStyle(.white).padding(40)
                }.frame(width: geo.size.width * 0.43).clipped()
                VStack(alignment: .leading, spacing: 22) {
                    HStack {
                        Spacer()
                        Button { wallet.networkSheet = true } label: {
                            HStack(spacing: 8) {
                                Image(systemName: wallet.route == .offline ? "wifi.slash" : "shield.lefthalf.filled")
                                    .foregroundStyle(Color.ember)
                                Text("\(wallet.chain.rawValue) · \(wallet.route.title)")
                                Image(systemName: "chevron.down").font(.caption2)
                            }.padding(.horizontal, 13).padding(.vertical, 8)
                                .background(Color.mist, in: Capsule())
                        }.buttonStyle(.plain).disabled(wallet.busy)
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 11) {
                        Text(wallet.names.isEmpty ? "Welcome to Plover" : scanOnly ? "Sync while locked" : "Unlock wallet")
                            .font(.system(size: 32, weight: .semibold)).tracking(-0.9)
                        if wallet.names.isEmpty {
                            Text("Create or restore a wallet offline.")
                                .font(.system(size: 15)).foregroundStyle(.secondary)
                        }
                    }
                    if wallet.names.isEmpty {
                        VStack(spacing: 12) {
                            startButton("Create a wallet", "plus", .create, true)
                            startButton("Restore a wallet", "arrow.clockwise", .recover, false)
                        }.padding(.top, 8)
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            Field("Wallet") { walletPicker }
                            if case .local = wallet.route {
                                Label("Your node manages its own internet connection.", systemImage: "desktopcomputer")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else {
                                Picker("Connection", selection: Binding(get: { wallet.route != .offline }, set: { sync in
                                    wallet.toggleTor(sync)
                                })) {
                                    Text("Offline").tag(false)
                                    Text("Sync over Tor").tag(true)
                                }.pickerStyle(.segmented).labelsHidden()
                            }
                            if wallet.route != .offline && wallet.syncWhenLocked {
                                Toggle("Start sync locked", isOn: $startLocked)
                                    .help("Start a long scan without showing the wallet. Unlock later to see payments.")
                            }
                            UnlockForm(scanOnly: scanOnly)
                                .id(wallet.keychain)
                                .onChange(of: wallet.keychain) { _, _ in startLocked = false }
                                .onChange(of: wallet.route) { _, route in if route == .offline { startLocked = false } }
                        }.disabled(wallet.busy)
                        if !wallet.progress.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(wallet.progress)
                                Spacer()
                                Button("Cancel") { wallet.lock() }
                            }
                        } else {
                            HStack {
                                Button("Create wallet") { wallet.screen = .create }
                                Text("·").foregroundStyle(.secondary)
                                Button("Restore wallet") { wallet.screen = .recover }
                            }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(wallet.busy)
                        }
                    }
                    Spacer()
                    HStack(spacing: 7) {
                        Image(systemName: "lock")
                        Text(wallet.chain == .stage ? "Alpha · Stagenet uses test funds." : "Alpha · Avoid real funds or recovery phrases.")
                    }.font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 410).padding(.horizontal, 42).padding(.vertical, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task(id: wallet.keychain) { await wallet.checkSavedPassword() }
    }

    private var walletPicker: some View {
        Menu {
            Picker("Wallet", selection: Binding(get: { wallet.name }, set: { name in
                wallet.selectWallet(name)
            })) {
                ForEach(wallet.names, id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(wallet.name).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .fixedSize().accessibilityHidden(true)
            }.entry().contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("Wallet").accessibilityValue(Text(wallet.name))
        .help(Text(wallet.name))
    }

    private func startButton(_ title: String, _ symbol: String, _ screen: Screen, _ primary: Bool) -> some View {
        Button { wallet.screen = screen } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    .frame(width: 21)
                Text(title).font(.system(size: 15, weight: .semibold))
                Spacer()
                Image(systemName: "arrow.right")
            }
            .padding(.horizontal, 20).frame(height: 58)
            .foregroundStyle(primary ? .white : Color.primary)
            .background(primary ? Color.ink : .mist, in: RoundedRectangle(cornerRadius: 13))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(wallet.busy)
    }
}

/// Only the view-only scanner remains active. Do not include wallet identifiers,
/// account details, absolute scan heights or the configured node on this screen.
struct LockedWallet: View {
    @EnvironmentObject var wallet: WalletModel
    var body: some View {
        HStack(spacing: 0) {
            Shore(compact: true).frame(width: 330).clipped()
            VStack(alignment: .leading, spacing: 18) {
                Brand()
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 10) {
                    Text(wallet.hidingDuringTransition ? "Wallet hidden" : "Wallet locked")
                        .font(.system(size: 32, weight: .semibold)).tracking(-0.9)
                    Text(wallet.hidingDuringTransition
                        ? "Your wallet details are hidden."
                        : "Sync continues while your Mac is locked.")
                        .font(.system(size: 15)).foregroundStyle(.secondary).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(wallet.hidingDuringTransition ? "Wallet sync" : "View-only sync",
                              systemImage: "lock.shield").font(.headline)
                        Spacer()
                        Text(wallet.route.title).foregroundStyle(.secondary)
                    }
                    ScanStatus()
                    if !wallet.progress.isEmpty || wallet.canCancelResume {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(wallet.progress).font(.callout).lineLimit(2)
                            Spacer(minLength: 0)
                            if wallet.canCancelResume {
                                Button("Cancel unlock") { wallet.cancelResume() }
                                    .controlSize(.small).fixedSize().keyboardShortcut(.cancelAction)
                            }
                        }.frame(minHeight: 20)
                    }
                }.card(16)
                UnlockForm().disabled(wallet.busy)
                Spacer(minLength: 0)
                Button("Stop sync and close wallet") {
                    wallet.lock()
                }.buttonStyle(.link).help("Stop sync and close wallet (⇧⌘L)")
            }
            .frame(maxWidth: 430).padding(.horizontal, 42).padding(.vertical, 42)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The same single action opens a wallet from disk or resumes its scanner.
private struct UnlockForm: View {
    @EnvironmentObject private var wallet: WalletModel
    @ViewState private var password = ""
    @ViewState private var remember = false
    @ViewState private var usePassword = false
    @FocusState private var focus: Bool
    var scanOnly = false

    private var keychain: Bool { wallet.credential != nil && !usePassword }
    private var locked: Bool { wallet.screen == .locked }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !keychain {
                SecureField("Wallet password", text: $password).entry().focused($focus)
                    .onSubmit(unlock).onAppear { focus = !wallet.busy }
                    .onChange(of: wallet.busy) { _, busy in focus = !busy }
                if wallet.credential == nil && !locked {
                    Toggle("Save password in this Mac’s Keychain", isOn: $remember)
                        .help("Requires Mac authentication to unlock. Keep your offline backup.")
                }
            }
            Button(action: unlock) {
                Label(scanOnly ? "Start sync" : "Unlock",
                      systemImage: keychain ? "key.fill" : scanOnly ? "lock.shield" : "lock.open")
            }.buttonStyle(ActionStyle(wide: true)).disabled(!keychain && password.isEmpty)
                .keyboardShortcut(.defaultAction)
            if wallet.credential == .saved {
                Button(keychain ? "Use password" : "Use Keychain") {
                    password = ""
                    usePassword.toggle()
                }.buttonStyle(.link)
            }
        }
        .onChange(of: keychain) { _, _ in password = ""; remember = false }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.clearUnlockEntry)) { _ in password = "" }
        .onDisappear { password = "" }
    }

    private func unlock() {
        guard !wallet.busy, wallet.screen == .welcome || locked else { return }
        if keychain {
            if locked { wallet.resumeFromKeychain() }
            else { wallet.unlockFromKeychain(startLocked: scanOnly) }
        } else if !password.isEmpty {
            if locked { wallet.resume(password: password) }
            else { wallet.open(wallet.name, password: password, remember: remember && wallet.credential == nil, startLocked: scanOnly) }
        }
        password = ""
    }
}

struct NetworkSettings: View {
    @EnvironmentObject var wallet: WalletModel
    @Environment(\.dismiss) var dismiss
    @ViewState private var method = 0
    @ViewState private var chain = Chain.main
    @ViewState private var automatic = true
    @ViewState private var endpoint = ""
    @ViewState private var port = ""
    private var active: Bool { wallet.showingDashboard }
    private var switchingNode: Bool {
        active && chain == wallet.chain && method == 0 && automatic && wallet.connectedOnion != nil
    }
    private var valid: Bool {
        switch method {
        case 0: return automatic || Route.validOnion(endpoint)
        case 1: return UInt16(port).map { $0 > 0 } ?? false
        default: return true
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connection").font(.title.bold())
            Picker("Network", selection: Binding(get: { chain }, set: { new in
                chain = new
                endpoint = new.preferredOnion
                port = String(new.localPort)
            })) {
                ForEach(Chain.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Route", selection: $method) {
                Text("Tor").tag(0)
                Text("Local node").tag(1)
                Text("Offline").tag(2)
            }.pickerStyle(.segmented)
            if method == 0 {
                Picker("Node", selection: $automatic) {
                    Text("Automatic").tag(true)
                    Text("Manual").tag(false)
                }.pickerStyle(.segmented)
                if automatic {
                    Text(switchingNode ? "Stay connected over Tor and switch to a different node." : "Choose a fast node over Tor.")
                        .foregroundStyle(.secondary)
                } else {
                    Field("Onion node") {
                        HStack {
                            TextField("v3 onion address and port", text: $endpoint).entry()
                            Menu("Choose") {
                                ForEach(chain.onions, id: \.self) { node in
                                    Button(node.abbreviated) { endpoint = node }
                                }
                            }.fixedSize()
                        }
                    }
                    Text("Only this node will be used.").foregroundStyle(.secondary)
                }
                Text("Nodes can see when you connect and which blocks you request.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if method == 1 {
                Field("Port on 127.0.0.1") { TextField("Port", text: $port).entry() }
                Text("Use a Monero node running on this Mac. It manages its own network connections.").foregroundStyle(.secondary)
            } else {
                Text("No network access. Balances may be out of date.").foregroundStyle(.secondary)
            }
            if chain == .stage {
                Text("Stagenet coins have no monetary value.").foregroundStyle(.secondary)
            } else {
                Text("Mainnet uses real money. This alpha is unaudited. Use a disposable wallet.").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(switchingNode ? "Switch node" : active ? "Close and apply" : "Apply") {
                    guard wallet.screen != .locked else { return }
                    let tor: Route = automatic ? .automaticTor : .tor(endpoint)
                    let next: Route = method == 0 ? tor : (method == 1 ? .local(UInt16(port) ?? 0) : .offline)
                    wallet.applyConnection(chain: chain, route: next)
                    dismiss()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(26).frame(width: 500).fixedSize(horizontal: false, vertical: true)
            .onAppear {
                chain = wallet.chain
                endpoint = chain.preferredOnion
                port = String(chain.localPort)
                switch wallet.route {
                case .automaticTor: endpoint = wallet.connectedOnion ?? chain.preferredOnion
                case .tor(let node): automatic = false; endpoint = node
                case .local(let p): method = 1; port = String(p)
                case .offline: method = 2
                }
            }
    }
}

// Match the bytes Monero receives, including spaces and Unicode normalization.
func passwordIssue(_ password: String, confirmation: String) -> String? {
    if password.isEmpty { return "Enter a wallet password." }
    if password.contains("\0") { return "Remove the null character from the password." }
    if confirmation.isEmpty { return "Confirm your wallet password." }
    if !password.utf8.elementsEqual(confirmation.utf8) { return "Passwords don’t match." }
    return nil
}

struct Setup: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var name = ""
    @ViewState private var password = ""
    @ViewState private var confirm = ""
    @ViewState private var customPassword = false
    @ViewState private var keys = false
    @ViewState private var phrase = ""
    @ViewState private var offset = ""
    @ViewState private var address = ""
    @ViewState private var view = ""
    @ViewState private var spend = ""
    @ViewState private var height = ""
    @ViewState private var byDate = false
    @ViewState private var date = Date()
    var recovering: Bool { wallet.screen == .recover }
    var words: [Substring] { phrase.split(whereSeparator: \.isWhitespace) }
    var issue: String? {
        if name.isEmpty { return "Enter a wallet name." }
        if !Vault.validName(name) { return EngineError.invalidName.localizedDescription }
        if recovering {
            if keys {
                if address.trimmed.isEmpty { return "Enter your primary address." }
                if view.count != 64 { return "Enter the 64-character private view key." }
                if !spend.isEmpty && spend.count != 64 { return "Enter a 64-character spend key or leave it blank." }
            } else if !RecoveryFormat.accepts(wordCount: words.count) {
                return "Enter 16 Polyseed words or 24 or 25 Monero words."
            }
            if !byDate && !height.isEmpty && UInt64(height) == nil {
                return "Enter a numeric block height or leave it blank."
            }
        }
        return customPassword ? passwordIssue(password, confirmation: confirm) : nil
    }

    var body: some View {
        HStack(spacing: 0) {
            Shore().frame(width: 300).clipped()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Button { wallet.lock() } label: { Label("Back", systemImage: "chevron.left") }
                        .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    Spacer()
                    Label("\(wallet.chain.rawValue) · Offline", systemImage: "lock").foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(recovering ? "Restore wallet" : "Create wallet").font(.system(size: 29, weight: .semibold))
                        Field("Wallet name · visible on this Mac") {
                            TextField("Wallet name", text: $name).entry().accessibilityLabel("Wallet name")
                        }
                        if recovering { recoveryFields }
                        Picker("Unlock with", selection: $customPassword) {
                            Text("Mac Keychain").tag(false)
                            Text("Wallet password").tag(true)
                        }.pickerStyle(.segmented)
                            .onChange(of: customPassword) { password = ""; confirm = "" }
                        if customPassword {
                            SecureField("New wallet password", text: $password).entry()
                            SecureField("Confirm password", text: $confirm).entry()
                        } else {
                            Text("Use Touch ID or your Mac password. Keep your \(keys ? "original keys" : "recovery phrase") safe in case you lose access to this Mac.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.vertical, 6).padding(.horizontal, 1)
                }.scrollIndicators(.automatic)
                HStack {
                    if wallet.busy {
                        ProgressView().controlSize(.small)
                        Text(wallet.progress)
                    } else if let issue {
                        Text(issue).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(recovering ? "Restore wallet" : "Create wallet") {
                        var enrollment: Enrollment = .new
                        if recovering {
                            let h = byDate ? wallet.chain.restoreHeight(on: date) : UInt64(height)
                            enrollment = keys ? .keys(address.trimmed, view, spend, h ?? 0)
                                : .words(words.joined(separator: " "), offset, h)
                        }
                        wallet.open(name, password: customPassword ? password : nil, enrollment: enrollment)
                        password = ""; confirm = ""; phrase = ""; offset = ""; view = ""; spend = ""
                    }.buttonStyle(ActionStyle()).disabled(issue != nil || wallet.busy)
                        .keyboardShortcut(.defaultAction)
                }
            }.frame(maxWidth: 530).padding(38).frame(maxWidth: .infinity)
        }.onAppear {
            if name.isEmpty && wallet.names.isEmpty { name = "Personal" }
        }
    }

    @ViewBuilder var recoveryFields: some View {
        Picker("Restore using", selection: $keys) {
            Text("Recovery phrase").tag(false)
            Text("Keys or view-only").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if keys {
            TextField("Primary address", text: $address).entry()
            SecureField("Private view key", text: $view).entry()
            SecureField("Private spend key · leave blank for view-only", text: $spend).entry()
        } else {
            Field("16-word Polyseed or 24/25-word Monero phrase · \(words.count) entered") {
                SecureField("Recovery phrase", text: $phrase).entry()
                SecureField("Seed offset, if originally used", text: $offset).entry()
                if !offset.isEmpty {
                    Text("A different offset opens a different wallet. Verify the address.").foregroundStyle(.orange)
                }
            }
        }
        HStack {
            Picker("Scan from", selection: $byDate) {
                Text("Height").tag(false)
                Text("Date").tag(true)
            }.fixedSize()
            if byDate {
                DatePicker("Restore date", selection: $date, in: ...Date(), displayedComponents: .date).labelsHidden()
            } else {
                TextField(!keys && words.count == 16 ? "Automatic from seed" : "0 · entire chain", text: $height).entry()
            }
        }
        Text("Choose a point before your first payment. A later start may hide funds.").font(.caption).foregroundStyle(.secondary)
    }
}

struct Backup: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var verifying = false
    @ViewState private var checks = [Int]()
    @ViewState private var answers = ["", "", ""]
    var words: [String] { wallet.backup.split(separator: " ").map(String.init) }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("Offline backup", systemImage: "lock.shield").foregroundStyle(Color.ember)
            Text(verifying ? "Check your backup" : "Write down your recovery phrase")
                .font(.system(size: 28, weight: .semibold))
            Text(verifying ? "Enter the three words from your written copy." :
                "Write all words in order and store them somewhere private. Anyone with these words can spend your Monero. Avoid screenshots and cloud storage.")
                .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if verifying {
                ForEach(checks.indices, id: \.self) { i in
                    SecureField("Word \(checks[i]+1)", text: $answers[i]).entry()
                }
            } else {
                RecoveryWords(words: words)
            }
            HStack {
                if verifying { Button("Review words") { verifying = false; answers = ["", "", ""] } }
                Spacer()
                Button(verifying ? "Finish backup" : "Check my backup") {
                    if verifying {
                        guard checks.indices.allSatisfy({ words[checks[$0]] == answers[$0].trimmed }) else {
                            wallet.failure = "These words don’t match. Review your copy and try again."
                            return
                        }
                        wallet.lock()
                        wallet.toast("Backup checked. Unlock to continue.")
                    } else {
                        checks = Array(words.indices.shuffled().prefix(3)).sorted()
                        verifying = true
                    }
                }.buttonStyle(ActionStyle())
            }
        }.frame(maxWidth: 715).padding(44)
    }
}

struct RecoveryWords: View {
    let words: [String]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 18) {
            ForEach(words.indices, id: \.self) { i in
                HStack(spacing: 8) {
                    Text("\(i+1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(verbatim: words[i]).font(.system(size: 15, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }.accessibilityElement(children: .combine)
            }
        }.card().privacySensitive()
    }
}
