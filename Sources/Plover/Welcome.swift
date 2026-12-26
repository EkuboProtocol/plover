import SwiftUI
import WalletKit

struct Welcome: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var password = ""
    @FocusState private var focus: Bool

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
                        Text(wallet.names.isEmpty ? "Welcome to Plover" : "Unlock wallet")
                            .font(.system(size: 32, weight: .semibold)).tracking(-0.9)
                        Text(wallet.names.isEmpty
                            ? "Create a wallet or recover one you already have. Both steps happen offline."
                            : connectionText)
                            .font(.system(size: 15)).foregroundStyle(.secondary).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if wallet.names.isEmpty {
                        VStack(spacing: 12) {
                            startButton("Create a wallet", "plus", .create, true)
                            startButton("Restore a wallet", "arrow.clockwise", .recover, false)
                        }.padding(.top, 8)
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            Field("Wallet") {
                                Picker("Wallet", selection: Binding(get: { wallet.name }, set: {
                                    if wallet.name != $0 { wallet.name = $0; wallet.route = .offline }
                                })) {
                                    ForEach(wallet.names, id: \.self) { Text($0).tag($0) }
                                }.labelsHidden().controlSize(.large).frame(maxWidth: .infinity)
                            }
                            SecureField("Wallet password", text: $password).entry().focused($focus)
                                .onSubmit(unlock).onAppear { focus = true }
                                .onChange(of: wallet.name) { _, _ in password = "" }
                            Button(action: unlock) {
                                Label("Unlock", systemImage: "lock.open")
                            }.buttonStyle(ActionStyle(wide: true)).disabled(password.isEmpty)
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
                        Text("Your keys stay on this Mac.")
                    }.font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 410).padding(.horizontal, 42).padding(.vertical, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var connectionText: String {
        switch wallet.route {
        case .offline: return "View saved balances without connecting to a node."
        case .tor: return "Plover will use Tor for all remote node traffic, including the first sync."
        case .local: return "Connect only to the Monero node on this Mac."
        }
    }

    private func unlock() {
        guard !password.isEmpty, !wallet.busy else { return }
        wallet.open(wallet.name, password: password)
        password = ""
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

struct NetworkSettings: View {
    @EnvironmentObject var wallet: WalletModel
    @Environment(\.dismiss) var dismiss
    @ViewState private var method = 0
    @ViewState private var chain = Chain.main
    @ViewState private var endpoint = ""
    @ViewState private var port = ""
    private var active: Bool { wallet.screen == .wallet }
    private var valid: Bool {
        switch method {
        case 0: return Route.validOnion(endpoint)
        case 1: return UInt16(port).map { $0 > 0 } ?? false
        default: return true
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connection").font(.title.bold())
            Picker("Network", selection: Binding(get: { chain }, set: { new in
                chain = new
                endpoint = new.onions[0]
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
                Text("Only .onion nodes are allowed. If Tor stops, Plover locks. A node can observe request timing and block ranges.").foregroundStyle(.secondary)
            } else if method == 1 {
                Field("Port on 127.0.0.1") { TextField("Port", text: $port).entry() }
                Text("Run your own monerod on this Mac. Plover treats it as untrusted. Your node manages its own peer connections.").foregroundStyle(.secondary)
            } else {
                Text("The wallet engine cannot make outbound connections. Balances may be stale. You can still use local tools.").foregroundStyle(.secondary)
            }
            if chain == .stage { Text("Stagenet coins have no monetary value.").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(active ? "Lock and apply" : "Apply") {
                    let next: Route = method == 0 ? .tor(endpoint) : (method == 1 ? .local(UInt16(port) ?? 0) : .offline)
                    if active { wallet.lock() }
                    wallet.chain = chain
                    wallet.route = next
                    if !wallet.names.contains(wallet.name) { wallet.name = wallet.names.first ?? "" }
                    dismiss()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(26).frame(width: 500).fixedSize(horizontal: false, vertical: true)
            .onAppear {
                chain = wallet.chain
                endpoint = chain.onions[0]
                port = String(chain.localPort)
                switch wallet.route {
                case .tor(let node): endpoint = node
                case .local(let p): method = 1; port = String(p)
                case .offline: method = 2
                }
            }
    }
}

struct Setup: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var name = ""
    @ViewState private var password = ""
    @ViewState private var confirm = ""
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
    var ready: Bool {
        guard Vault.validName(name), password.count >= 12, password.utf8.elementsEqual(confirm.utf8) else { return false }
        if !recovering { return true }
        guard byDate || height.isEmpty || UInt64(height) != nil else { return false }
        if keys { return !address.isEmpty && view.count == 64 && (spend.isEmpty || spend.count == 64) }
        return [12, 13, 16, 24, 25].contains(words.count)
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
                            TextField("Personal", text: $name).entry()
                            if !name.isEmpty && !Vault.validName(name) { Text(EngineError.invalidName.localizedDescription).foregroundStyle(.orange) }
                        }
                        if recovering { recoveryFields }
                        Field("Password · at least 12 characters") {
                            SecureField("New wallet password", text: $password).entry()
                            SecureField("Confirm password", text: $confirm).entry()
                            if !confirm.isEmpty && !confirm.utf8.elementsEqual(password.utf8) { Text("Passwords don’t match.").foregroundStyle(.orange) }
                        }
                        Text("Your password encrypts this wallet on disk. Only a recovery phrase or keys can recover a lost password.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.vertical, 6).padding(.horizontal, 1)
                }.scrollIndicators(.automatic)
                HStack {
                    if wallet.busy { ProgressView().controlSize(.small); Text(wallet.progress) }
                    Spacer()
                    Button(recovering ? "Restore offline" : "Create and back up") {
                        var enrollment: Enrollment = .new
                        if recovering {
                            let h = byDate ? wallet.chain.restoreHeight(on: date) : UInt64(height)
                            enrollment = keys ? .keys(address.trimmed, view, spend, h ?? 0)
                                : .words(words.joined(separator: " "), offset, h)
                        }
                        wallet.open(name, password: password, enrollment: enrollment)
                        password = ""; confirm = ""; phrase = ""; offset = ""; view = ""; spend = ""
                    }.buttonStyle(ActionStyle()).disabled(!ready || wallet.busy)
                }
            }.frame(maxWidth: 530).padding(38).frame(maxWidth: .infinity)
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
            Field("Monero words or 16-word Feather Polyseed · \(words.count) entered") {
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
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 18) {
                    ForEach(words.indices, id: \.self) { i in
                        HStack(spacing: 8) {
                            Text("\(i+1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(words[i]).font(.system(size: 15, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                            Spacer(minLength: 0)
                        }
                    }
                }.card().privacySensitive()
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
