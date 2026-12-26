import SwiftUI
import WalletKit
import CoreImage
import CoreImage.CIFilterBuiltins

struct SendPage: View {
    struct Recipient: Identifiable {
        let id = UUID()
        var address = ""
        var amount = ""
    }
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var rows = [Recipient()]
    @ViewState private var priority: UInt32 = 0
    @ViewState private var source: UInt32?
    @ViewState private var subtract = false
    @ViewState private var draft: WalletDraft?
    @ViewState private var result: String?
    @ViewState private var uncertain = false
    @ViewState private var agreed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                if let result {
                    Label(uncertain ? "Check payment status" : "Payment submitted",
                          systemImage: uncertain ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.title2.weight(.semibold))
                    if uncertain {
                        Text("The node may have received this transaction. Verify the transaction ID before sending any more funds.")
                    }
                    Field("Transaction ID") {
                        HStack { Text(result).font(.body.monospaced()); CopyButton(value: result) }
                    }.card()
                    Button("View activity") { wallet.page = .overview }.buttonStyle(ActionStyle())
                } else if let draft {
                    review(draft)
                } else {
                    editor
                }
            }.padding(.horizontal, 32).padding(.bottom, 30)
        }
        .onAppear {
            if !wallet.pendingRecipient.isEmpty {
                rows = [Recipient(address: wallet.pendingRecipient)]
                wallet.pendingRecipient = ""
            }
        }.disabled(wallet.busy)
        .onChange(of: wallet.hidden) { _, hidden in
            if hidden { rows = [Recipient()]; draft = nil; subtract = false }
        }
    }

    @ViewBuilder var editor: some View {
        HStack {
            Text(wallet.selectedAccount?.title ?? "Account")
            Spacer()
            Text("\(wallet.amount(wallet.balance?.unlockedBalance ?? 0)) XMR available").monospacedDigit()
        }.foregroundStyle(.secondary)
        if wallet.watchOnly {
            Label("Prepare an unsigned payment in Offline signing.", systemImage: "eye")
            Button("Offline signing") { wallet.page = .sign }
        } else if wallet.route == .offline {
            Text("Sending requires a connection. Lock and reopen with Tor or your local node.")
            Button("Connection settings") { wallet.networkSheet = true }
        } else if wallet.lastScan == nil {
            Text("Wait for the first successful scan before sending.").foregroundStyle(.secondary)
        }
        ForEach($rows) { $row in
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Recipient").font(.headline)
                    Spacer()
                    if !wallet.contacts.isEmpty {
                        Menu("Contacts") {
                            ForEach(wallet.contacts) { contact in
                                Button(contact.description.isEmpty ? contact.address.abbreviated : contact.description) {
                                    row.address = contact.address
                                }
                            }
                        }.fixedSize()
                    }
                    ScanButton { code in row.address = code; parse(row.id) }
                    if rows.count > 1 {
                        Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove recipient")
                    }
                }
                TextField("Monero address or payment request", text: $row.address, axis: .vertical)
                    .font(.body.monospaced()).lineLimit(2...5).padding(12).textFieldStyle(.plain)
                    .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                if row.address.trimmed.hasPrefix("monero:") {
                    Button("Read payment request") { parse(row.id) }
                }
                HStack {
                    TextField("0.00", text: $row.amount).textFieldStyle(.plain).font(.title2.monospacedDigit())
                    Text("XMR").fontWeight(.medium)
                    if rows.count == 1 && source == nil {
                        Button("Max") {
                            row.amount = XMR.format(wallet.balance?.unlockedBalance ?? 0)
                            subtract = true
                        }.disabled(wallet.hidden)
                    }
                }.padding(12).background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
            }.card()
        }
        HStack {
            Button { rows.append(Recipient()); subtract = false } label: {
                Label("Add recipient", systemImage: "plus")
            }.disabled(rows.count >= 16)
            Spacer()
            if rows.count == 1 { Toggle("Deduct fee from amount", isOn: $subtract) }
        }
        HStack {
            Picker("Fee", selection: $priority) {
                ForEach(Array(["Automatic", "Slow", "Normal", "Fast", "Fastest"].enumerated()), id: \.offset) { i, label in
                    Text(label).tag(UInt32(i))
                }
            }.fixedSize()
            Spacer()
            Picker("Spend from", selection: $source) {
                Text("Any subaddress").tag(UInt32?.none)
                ForEach(wallet.addresses) { address in Text(address.title).tag(Optional(address.id)) }
            }.frame(maxWidth: 260)
        }
        HStack {
            if wallet.hidden { Text("Show amounts to review.").foregroundStyle(.secondary) }
            Spacer()
            Button("Review payment") { prepare() }.buttonStyle(ActionStyle())
                .disabled(!wallet.canSpend || wallet.hidden || wallet.syncing ||
                    rows.contains { $0.address.trimmed.isEmpty || $0.address.trimmed.hasPrefix("monero:") || (XMR.parse($0.amount) ?? 0) == 0 })
        }
    }

    private func parse(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }), row.address.trimmed.hasPrefix("monero:") else { return }
        wallet.run { rpc in
            let payment = try await rpc.parseURI(row.address.trimmed)
            if let i = rows.firstIndex(where: { $0.id == id }) {
                rows[i].address = payment.address
                rows[i].amount = payment.amount == 0 ? "" : XMR.format(payment.amount)
                subtract = false
            }
        }
    }

    private func prepare() {
        let payments = rows.map { WalletDestination(address: $0.address.trimmed, amount: XMR.parse($0.amount) ?? 0) }
        wallet.run { rpc in
            let prepared = try await rpc.prepareTransfer(account: wallet.account, destinations: payments,
                priority: priority, indices: source.map { [$0] } ?? [], subtractFee: subtract)
            try Task.checkCancellation()
            agreed = false
            draft = prepared
        }
    }

    @ViewBuilder func review(_ tx: WalletDraft) -> some View {
        Label("Review payment", systemImage: "checklist").font(.title2.weight(.semibold))
        Text("Check every address and amount against a trusted source. This payment cannot be reversed.").foregroundStyle(.secondary)
        ForEach(tx.destinations.indices, id: \.self) { i in
            let recipient = tx.destinations[i]
            VStack(alignment: .leading, spacing: 8) {
                Text("\(wallet.amount(recipient.amount)) XMR").font(.headline.monospacedDigit())
                Text(recipient.address).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading).card()
        }
        LabeledContent("Network fee", value: "\(wallet.amount(tx.fee)) XMR")
        LabeledContent("Total", value: "\(wallet.amount(tx.amount + tx.fee)) XMR").font(.title3.bold())
        Toggle("I verified the recipients, amounts and fee.", isOn: $agreed)
        HStack {
            Button("Edit payment") { draft = nil }.buttonStyle(ActionStyle(prominent: false))
            Spacer()
            Button("Confirm and send") {
                wallet.run { rpc in
                    try await wallet.authenticate("Authorize this Monero payment")
                    guard wallet.canSpend, !wallet.hidden else { throw EngineError.unavailable }
                    do {
                        result = try await rpc.relay(tx)
                    } catch WalletRPCError.relayUnknown {
                        uncertain = true
                        result = tx.txid
                    }
                    draft = nil
                    try await wallet.storeAndReload(rpc)
                }
            }.buttonStyle(ActionStyle()).disabled(!agreed || !wallet.canSpend || wallet.hidden || wallet.syncing)
        }
    }
}

extension WalletAddress {
    var title: String { label.isEmpty ? (id == 0 ? "Primary address" : "Subaddress \(id)") : label }
}

struct ReceivePage: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var index: UInt32?
    @ViewState private var amount = ""
    @ViewState private var label = ""
    @ViewState private var query = ""
    @ViewState private var uri: String?
    @ViewState private var creating = false
    @ViewState private var editing = false
    var selected: WalletAddress? {
        wallet.addresses.first { $0.id == index } ?? wallet.addresses.first { $0.id > 0 && !$0.used } ?? wallet.addresses.first
    }
    private var filtered: [WalletAddress] {
        wallet.addresses.reversed().filter { a in
            query.isEmpty || a.address.contains(query) || a.title.localizedCaseInsensitiveContains(query)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if let address = selected {
                HStack(alignment: .center, spacing: 20) {
                    QRCode(payload: uri ?? address.address).frame(width: 176, height: 176)
                    VStack(alignment: .leading, spacing: 11) {
                        HStack {
                            Text(address.title).lineLimit(1).font(.headline)
                            Button { edit(address) } label: { Image(systemName: "pencil") }.buttonStyle(.plain)
                            Spacer()
                            if address.used || address.id == 0 { Text("Reuse risk").foregroundStyle(.orange) }
                        }
                        Text(address.address).font(.system(size: 13, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Copy address") { wallet.copy(address.address) }
                            if let uri {
                                Button("Copy request") { wallet.copy(uri) }
                            }
                        }
                        HStack {
                            TextField("Optional amount in XMR", text: $amount).textFieldStyle(.roundedBorder)
                                .onChange(of: amount) { uri = nil }
                            Button("Update QR") {
                                let value = XMR.parse(amount) ?? 0
                                wallet.run { rpc in
                                    uri = try await rpc.makeURI(address: address.address, amount: value)
                                }
                            }.disabled((XMR.parse(amount) ?? 0) == 0)
                        }
                    }
                }.frame(maxWidth: .infinity).card()
                Text("Use a different subaddress for each payer to keep payments separate.").foregroundStyle(.secondary)
            }
            HStack {
                Text("Addresses").font(.title2.weight(.semibold))
                Spacer()
                TextField("Search addresses", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 190)
                Button { creating = true; label = ""; editing = true } label: {
                    Label("New address", systemImage: "plus")
                }
            }
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(filtered) { a in
                        Button { index = a.id } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(a.title).fontWeight(.medium)
                                    Text(a.address.abbreviated).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }.lineLimit(1)
                                Spacer()
                                Text(a.used ? "Used" : "Unused").foregroundStyle(.secondary).font(.caption)
                                Image(systemName: selected?.id == a.id ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected?.id == a.id ? Color.ember : Color.secondary)
                            }.padding(12).contentShape(Rectangle())
                                .background(selected?.id == a.id ? Color.mist : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.padding(.horizontal, 32).padding(.bottom, 22)
            .onChange(of: selected?.id) { uri = nil; amount = "" }
            .onChange(of: wallet.hidden) { _, hidden in if hidden { uri = nil; amount = "" } }
            .disabled(wallet.busy)
            .alert(creating ? "New subaddress" : "Edit label", isPresented: $editing) {
                TextField("Optional label", text: $label)
                Button("Cancel", role: .cancel) { }
                Button("Save") {
                    wallet.run { rpc in
                        if creating {
                            let a = try await rpc.createAddress(account: wallet.account, label: label.trimmed)
                            index = a.id
                            query = ""
                        } else if let a = selected {
                            try await rpc.labelAddress(account: wallet.account, index: a.id, label: label.trimmed)
                        }
                        try await wallet.storeAndReload(rpc)
                    }
                }
            }
    }
    func edit(_ address: WalletAddress) { creating = false; label = address.label; editing = true }
}

private struct QRCode: View {
    let payload: String
    private static let context = CIContext(options: [.useSoftwareRenderer: true])
    private var code: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return Self.context.createCGImage(image, from: image.extent)
    }
    var body: some View {
        if let code {
            Image(decorative: code, scale: 1)
                .interpolation(.none).resizable().scaledToFit()
                .padding(13).background(.white, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Monero payment QR code")
        }
    }
}
