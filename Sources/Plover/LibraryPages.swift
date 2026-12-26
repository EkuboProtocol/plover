import SwiftUI
import WalletKit

struct ContactsPage: View {
    @EnvironmentObject private var wallet: WalletModel
    @ViewState private var query = ""
    @ViewState private var editing = false
    @ViewState private var original: WalletContact?
    @ViewState private var label = ""
    @ViewState private var address = ""
    @ViewState private var deleting: WalletContact?

    private var contacts: [WalletContact] {
        let term = query.trimmed
        return wallet.contacts.filter {
            term.isEmpty || $0.description.localizedCaseInsensitiveContains(term) ||
            $0.address.localizedCaseInsensitiveContains(term)
        }.sorted { $0.description.localizedStandardCompare($1.description) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if editing {
                editor
            } else {
                HStack(spacing: 14) {
                    TextField("Search names or addresses", text: $query)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    Spacer()
                    Button { edit(nil) } label: { Label("New contact", systemImage: "plus") }
                        .buttonStyle(ActionStyle()).keyboardShortcut("n")
                }
                Divider()
                let rows = contacts
                if rows.isEmpty {
                    if wallet.contacts.isEmpty {
                        LibraryPlaceholder(symbol: "person.crop.rectangle.stack", title: "No contacts yet",
                                           detail: "Save a name and Monero address in this wallet for future payments.")
                    } else {
                        LibraryPlaceholder(symbol: "magnifyingglass", title: "No matching contacts",
                                           detail: "Try another name or part of an address.")
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { contact in
                                contactRow(contact)
                                Divider()
                            }
                        }
                    }
                    Label("Saved in this wallet on your Mac", systemImage: "lock")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 32).padding(.bottom, 23)
        .disabled(wallet.busy)
        .alert("Delete contact?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { contact in
            Button("Delete", role: .destructive) {
                wallet.run { rpc in
                    try await rpc.deleteContact(id: contact.id)
                    try await wallet.storeAndReload(rpc)
                    wallet.toast("Contact deleted")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { contact in
            Text("Remove \(contact.description) (\(contact.address.abbreviated)) from this wallet? Payment history will stay unchanged.")
        }
    }

    private func contactRow(_ contact: WalletContact) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: "person").frame(width: 35, height: 35).background(Color.mist, in: Circle())
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    Text(contact.description.isEmpty ? "Unnamed contact" : contact.description)
                        .fontWeight(.semibold).lineLimit(1)
                    Spacer()
                    CopyButton(value: contact.address).accessibilityLabel("Copy address")
                    Button {
                        wallet.pendingRecipient = contact.address
                        wallet.page = .send
                    } label: {
                        Label("Send", systemImage: "arrow.up.right")
                    }
                    Menu {
                        Button("Edit contact…") { edit(contact) }
                        Button("Delete contact…", role: .destructive) { deleting = contact }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Contact options")
                }
                Text(verbatim: contact.address)
                    .font(.callout.monospaced()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 14)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text(original == nil ? "New contact" : "Edit contact").font(.title2.weight(.semibold))
            Field("Name") {
                TextField("Contact name", text: $label).entry()
            }
            Field("Monero address") {
                HStack {
                    TextField("Paste an address", text: $address, axis: .vertical)
                        .font(.body.monospaced()).lineLimit(2...4).entry()
                    ScanButton { value in
                        if value.hasPrefix("monero:") {
                            wallet.run { rpc in
                                address = try await rpc.parseURI(value).address
                                wallet.toast("Only the address was added")
                            }
                        } else {
                            address = value
                        }
                    }
                }
            }
            Text("Check the full address with your contact before saving.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                Button("Save contact", action: save)
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(label.trimmed.isEmpty || address.trimmed.isEmpty ||
                              (label.trimmed == original?.description && address.trimmed == original?.address))
            }
        }.card()
    }

    private func edit(_ contact: WalletContact?) {
        original = contact
        label = contact?.description ?? ""
        address = contact?.address ?? ""
        editing = true
    }

    private func save() {
        let name = label.trimmed
        let value = address.trimmed
        if wallet.contacts.contains(where: { $0.id != original?.id && $0.address == value }) {
            wallet.failure = "This address is already in your contacts."
            return
        }
        wallet.run { rpc in
            if let original {
                try await rpc.editContact(id: original.id, address: value, description: name)
            } else {
                try await rpc.addContact(address: value, description: name)
            }
            try await wallet.storeAndReload(rpc)
            editing = false
            query = ""
            wallet.toast("Contact saved")
        }
    }
}

struct CoinsPage: View {
    @EnvironmentObject private var wallet: WalletModel
    @ViewState private var query = ""
    @ViewState private var filter = Status.all
    @ViewState private var expanded: String?
    @ViewState private var loading = true
    @ViewState private var failed = false
    @ViewState private var revision = 0

    private enum Status: String, CaseIterable {
        case all = "All", available = "Available", locked = "Locked", frozen = "Frozen"

        static func of(_ coin: WalletOutput) -> Status {
            if coin.frozen { return .frozen }
            return coin.unlocked ? .available : .locked
        }
    }

    private struct Refresh: Equatable {
        let account: UInt32
        let scan: Date?
        let revision: Int
    }

    private var addressMap: [UInt32: WalletAddress] {
        Dictionary(wallet.addresses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func matches(_ coin: WalletOutput, address: WalletAddress?, term: String) -> Bool {
        guard filter == .all || Status.of(coin) == filter else { return false }
        guard !term.isEmpty else { return true }
        let fields = [coin.txHash, coin.pubkey, String(coin.blockHeight),
                      address?.label ?? "", address?.address ?? ""]
        return fields.contains { $0.localizedCaseInsensitiveContains(term) } ||
            (!wallet.hidden && XMR.format(coin.amount).contains(term))
    }

    var body: some View {
        let addresses = addressMap
        let term = query.trimmed
        let rows = wallet.outputs.filter { matches($0, address: addresses[$0.addressIndex], term: term) }
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 12) {
                TextField("Search outputs", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 230)
                Spacer()
                Picker("Output status", selection: $filter) {
                    ForEach(Status.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
                Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload outputs from this wallet").disabled(wallet.busy || loading)
            }
            Text(wallet.watchOnly
                 ? "A view-only wallet can show spent outputs until it has their key images."
                 : "Freeze an output to exclude it from payments in this wallet. Thaw it to allow spending again.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if failed {
                LibraryPlaceholder(symbol: "exclamationmark.triangle", title: "Couldn’t load outputs",
                                   detail: "Use the reload button to try again.")
            } else if loading && wallet.outputs.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                if wallet.outputs.isEmpty {
                    LibraryPlaceholder(symbol: "square.stack.3d.up", title: "No unspent outputs",
                                       detail: "Incoming payments to this account will appear here after sync.")
                } else {
                    LibraryPlaceholder(symbol: "magnifyingglass", title: "No matching outputs",
                                       detail: "Try another address, transaction ID or filter.")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { coin in
                            row(coin, address: addresses[coin.addressIndex])
                            Divider()
                        }
                    }
                }
                HStack {
                    Text(wallet.selectedAccount?.title ?? "Account \(wallet.account)").lineLimit(1)
                    Spacer()
                    Text("\(rows.count) of \(wallet.outputs.count) outputs")
                }.font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 32).padding(.bottom, 23)
        .task(id: Refresh(account: wallet.account, scan: wallet.lastScan, revision: revision)) { await load() }
    }

    private func row(_ coin: WalletOutput, address: WalletAddress?) -> some View {
        let status = Status.of(coin)
        let title = address?.label.trimmed ?? ""
        let showing = expanded == coin.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 15) {
                Button {
                    expanded = showing ? nil : coin.id
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: showing ? "chevron.down" : "chevron.right")
                            .font(.caption).frame(width: 11).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(title.isEmpty ? "Address \(coin.addressIndex)" : title)
                                .lineLimit(1).fontWeight(.medium)
                            Text("Block \(coin.blockHeight.formatted()) · \(status.rawValue)")
                                .foregroundStyle(coin.frozen ? Color.blue : Color.secondary).font(.caption)
                        }
                        Spacer()
                        Text("\(wallet.amount(coin.amount)) XMR")
                            .font(.body.monospacedDigit().weight(.medium)).lineLimit(1)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if !wallet.watchOnly {
                    Button(coin.frozen ? "Thaw" : "Freeze") { toggle(coin) }
                        .frame(width: 64)
                        .disabled(loading || wallet.busy || wallet.syncing || coin.keyImage.isEmpty)
                }
            }
            if showing {
                VStack(alignment: .leading, spacing: 12) {
                    if let address { identifier("Address", address.address) }
                    identifier("Transaction ID", coin.txHash)
                    identifier("Output public key", coin.pubkey)
                }.card(14)
            }
        }.padding(.vertical, 14)
    }

    private func identifier(_ label: String, _ value: String) -> some View {
        Field(label) {
            HStack {
                Text(verbatim: value).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                CopyButton(value: value).accessibilityLabel("Copy \(label)")
            }
        }
    }

    private func load() async {
        guard let rpc = wallet.rpc else { return }
        let account = wallet.account
        loading = true
        failed = false
        do {
            let list = try await rpc.outputs(account: account)
            guard !Task.isCancelled, wallet.rpc === rpc, account == wallet.account else { return }
            wallet.outputs = list.sorted { $0.blockHeight > $1.blockHeight }
        } catch {
            guard !Task.isCancelled, wallet.rpc === rpc else { return }
            failed = true
            wallet.failure = wallet.errorText(error)
        }
        loading = false
    }

    private func toggle(_ coin: WalletOutput) {
        wallet.run { rpc in
            try await rpc.setFrozen(!coin.frozen, keyImage: coin.keyImage)
            revision += 1
            try await wallet.storeAndReload(rpc)
            wallet.toast(coin.frozen ? "Output thawed" : "Output frozen")
        }
    }
}

private struct LibraryPlaceholder: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 29, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 340)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
