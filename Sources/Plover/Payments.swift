import SwiftUI
import WalletKit
import CoreImage
import CoreImage.CIFilterBuiltins

struct SendPage: View {
    private enum FeeDeduction { case none, maximum, manual }

    struct Recipient: Identifiable {
        let id = UUID()
        var address = ""
        var amount = ""
    }
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var rows = [Recipient()]
    @ViewState private var advanced = false
    @ViewState private var priority: UInt32 = 0
    @ViewState private var source: UInt32?
    @ViewState private var deduction = FeeDeduction.none
    @ViewState private var draft: WalletDraft?
    @ViewState private var result: String?
    @ViewState private var uncertain = false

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
        .disabled(wallet.busy)
        .onChange(of: wallet.hidden) { _, hidden in
            if hidden { rows = [Recipient()]; draft = nil; deduction = .none }
        }
    }

    private let speeds = ["Automatic", "Slow", "Normal", "Fast", "Fastest"]

    @ViewBuilder private var editor: some View {
        if wallet.watchOnly || wallet.route == .offline {
            ContentUnavailableView {
                if wallet.route == .offline { Label("Wallet offline", systemImage: "wifi.slash") }
                else { Label("View-only wallet", systemImage: "eye") }
            } description: {
                Text(wallet.route == .offline
                     ? "Connect over Tor or to a local node to send a payment."
                     : "Prepare a payment here, then sign it on your offline Mac.")
            } actions: {
                if wallet.route == .offline {
                    Button("Connection settings") { wallet.networkSheet = true }.buttonStyle(ActionStyle())
                }
                if !wallet.watchOnly || wallet.route != .offline {
                    Button("Offline signing") { wallet.page = .sign }
                        .buttonStyle(ActionStyle(prominent: wallet.route != .offline))
                }
            }
        } else {
            ForEach($rows) { recipient($0) }
            DisclosureGroup(isExpanded: $advanced) {
                options
            } label: {
                HStack {
                    Text("Advanced")
                    if !advanced {
                        if priority != 0 { Text("\(speeds[Int(priority)]) fee").foregroundStyle(.secondary) }
                        if let source { Text("From subaddress \(source)").foregroundStyle(.secondary) }
                    }
                }
            }
            HStack {
                if wallet.hidden {
                    Button("Show amounts to review") { wallet.hidden = false }.buttonStyle(.link)
                } else if wallet.lastScan == nil || wallet.syncing {
                    Text("Review is available after sync.").foregroundStyle(.secondary)
                } else if deduction != .none {
                    Text("The recipient gets the amount minus the network fee.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Review payment") { prepare() }.buttonStyle(ActionStyle())
                    .disabled(!wallet.canSpend || wallet.hidden || wallet.syncing ||
                        rows.contains { $0.address.trimmed.isEmpty || $0.address.trimmed.hasPrefix("monero:") ||
                            (XMR.parse($0.amount) ?? 0) == 0 })
            }
        }
    }

    private func recipient(_ row: Binding<Recipient>) -> some View {
        let item = row.wrappedValue
        let available = wallet.balance?.unlockedBalance ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("To").font(.headline)
                Spacer()
                ScanButton { code in
                    guard !wallet.hidden, let i = rows.firstIndex(where: { $0.id == item.id }) else { return }
                    rows[i].address = code
                    parse(item.id)
                }
                if rows.count > 1 {
                    Button { rows.removeAll { $0.id == item.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove recipient")
                }
            }
            TextField("Monero address or payment request", text: row.address, axis: .vertical)
                .font(.body.monospaced()).lineLimit(2...5).padding(12).textFieldStyle(.plain)
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
            if item.address.trimmed.hasPrefix("monero:") {
                Button("Read payment request") { parse(item.id) }
            }
            HStack {
                Text("Amount").font(.headline)
                Spacer()
                Text("\(wallet.amount(available)) XMR available").foregroundStyle(.secondary).monospacedDigit()
            }.padding(.top, 5)
            HStack {
                TextField("0.00", text: Binding(
                    get: { row.amount.wrappedValue },
                    set: { value in
                        if deduction == .maximum && value != row.amount.wrappedValue { deduction = .none }
                        row.amount.wrappedValue = value
                    }
                )).textFieldStyle(.plain).font(.title2.monospacedDigit())
                Text("XMR").fontWeight(.medium)
                if rows.count == 1 && source == nil {
                    Button("Max") {
                        row.amount.wrappedValue = XMR.format(available)
                        if deduction != .manual { deduction = .maximum }
                    }.disabled(wallet.hidden || available == 0)
                }
            }.padding(12).background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
            if !item.amount.trimmed.isEmpty && XMR.parse(item.amount) == nil {
                Text("Enter an amount with up to 12 decimal places.").foregroundStyle(.orange)
            }
        }.card().disabled(wallet.hidden)
    }

    private var options: some View {
        VStack(spacing: 14) {
            HStack {
                Button { rows.append(Recipient()); deduction = .none } label: {
                    Label("Add recipient", systemImage: "plus")
                }.disabled(rows.count >= 16)
                Spacer()
                if rows.count == 1 {
                    Toggle("Deduct fee from amount", isOn: Binding(
                        get: { deduction != .none },
                        set: { deduction = $0 ? .manual : .none }
                    ))
                }
            }
            HStack {
                Picker("Fee", selection: $priority) {
                    ForEach(Array(speeds.enumerated()), id: \.offset) { i, label in
                        Text(label).tag(UInt32(i))
                    }
                }.fixedSize()
                Spacer()
                Picker("Spend from", selection: $source) {
                    Text("Any subaddress").tag(UInt32?.none)
                    ForEach(wallet.addresses) { address in Text(address.title).tag(Optional(address.id)) }
                }.frame(maxWidth: 260)
            }
        }.padding(.vertical, 12)
    }

    private func parse(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }), row.address.trimmed.hasPrefix("monero:") else { return }
        wallet.run { rpc in
            let payment = try await rpc.parseURI(row.address.trimmed)
            try Task.checkCancellation()
            if let i = rows.firstIndex(where: { $0.id == id && $0.address == row.address }) {
                rows[i].address = payment.address
                rows[i].amount = payment.amount == 0 ? "" : XMR.format(payment.amount)
                deduction = .none
            }
        }
    }

    private func prepare() {
        let payments = rows.map { WalletDestination(address: $0.address.trimmed, amount: XMR.parse($0.amount) ?? 0) }
        wallet.run { rpc in
            let prepared = try await rpc.prepareTransfer(account: wallet.account, destinations: payments,
                priority: priority, indices: source.map { [$0] } ?? [], subtractFee: deduction != .none)
            try Task.checkCancellation()
            guard !wallet.hidden, wallet.canSpend, wallet.rpc === rpc else { return }
            draft = prepared
        }
    }

    @ViewBuilder private func review(_ tx: WalletDraft) -> some View {
        Text("Review payment").font(.title2.weight(.semibold))
        ForEach(tx.destinations.indices, id: \.self) { i in
            let recipient = tx.destinations[i]
            VStack(alignment: .leading, spacing: 8) {
                Text("\(wallet.amount(recipient.amount)) XMR").font(.headline.monospacedDigit())
                Text(recipient.address).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading).card()
        }
        LabeledContent("Network fee", value: "\(wallet.amount(tx.fee)) XMR")
        LabeledContent("Total", value: "\(wallet.amount(tx.amount + tx.fee)) XMR").font(.title3.bold())
        Text("Payments are final. Check each address, amount and fee.").foregroundStyle(.secondary)
        HStack {
            Button("Edit payment") { draft = nil }.buttonStyle(ActionStyle(prominent: false))
            Spacer()
            Button("Confirm and send") {
                wallet.run { rpc in
                    try Task.checkCancellation()
                    guard wallet.canSpend, !wallet.hidden, !wallet.syncing, wallet.rpc === rpc else {
                        throw EngineError.unavailable
                    }
                    do {
                        result = try await rpc.relay(tx)
                    } catch WalletRPCError.relayUnknown {
                        uncertain = true
                        result = tx.txid
                    }
                    draft = nil
                    try await wallet.storeAndReload(rpc)
                }
            }.buttonStyle(ActionStyle()).disabled(!wallet.canSpend || wallet.hidden || wallet.syncing)
        }
    }
}

extension WalletAddress {
    var title: String {
        if id == 0 { return label.isEmpty ? "Primary address" : "Primary address · \(label)" }
        return label.isEmpty ? "Subaddress \(id)" : label
    }
}

struct ReceivePage: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var index: UInt32?
    @ViewState private var amount = ""
    @ViewState private var label = ""
    @ViewState private var query = ""
    @ViewState private var request: (address: String, uri: String, amount: UInt64)?
    @ViewState private var addingAmount = false
    @ViewState private var showAll = false
    @ViewState private var creating = false
    @ViewState private var editing = false
    private var selected: WalletAddress? {
        wallet.addresses.first { $0.id == index && (showAll || ($0.id > 0 && !$0.used)) }
            ?? wallet.addresses.first(where: \.isUnassigned)
    }
    private var filtered: [WalletAddress] {
        wallet.addresses.filter { a in
            (showAll || (a.id > 0 && !a.used))
                && (query.isEmpty || a.address.contains(query) || a.title.localizedCaseInsensitiveContains(query))
        }
    }
    private var scanned: Bool {
        wallet.route != .offline && wallet.lastScan != nil && !wallet.syncError && !wallet.syncing
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let address = selected {
                    paymentCode(address)
                    if !scanned {
                        Label("Sync before sharing. Earlier payments may still be missing.", systemImage: "clock")
                            .foregroundStyle(.secondary)
                    } else if address.isUnassigned {
                        Text("Copying reserves the address. If someone scans the code, choose Mark shared.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Use a fresh address for each payer to keep payments separate.").foregroundStyle(.secondary)
                    }
                }
                DisclosureGroup("Manage addresses") { addressList }
            }.padding(.horizontal, 32).padding(.bottom, 24)
        }
        .onChange(of: selected?.address) { clearRequest() }
        .onChange(of: showAll) { _, all in if !all { index = selected?.id } }
        .onChange(of: wallet.hidden) { _, hidden in if hidden { clearRequest() } }
        .disabled(wallet.busy)
        .alert("Request payment", isPresented: $addingAmount) {
            TextField("Amount in XMR", text: $amount)
            Button("Cancel", role: .cancel) { amount = "" }
            Button("Create request") {
                guard let address = selected?.address, let value = XMR.parse(amount), value > 0 else { return }
                wallet.run { rpc in
                    let uri = try await rpc.makeURI(address: address, amount: value)
                    try Task.checkCancellation()
                    guard !wallet.hidden, address == selected?.address else { return }
                    request = (address, uri, value)
                }
            }.disabled((XMR.parse(amount) ?? 0) == 0)
        } message: {
            Text("The QR code and payment request will include this amount.")
        }
        .alert(creating ? "New subaddress" : "Edit label", isPresented: $editing) {
            TextField("Optional label", text: $label)
            Button("Cancel", role: .cancel) { }
            Button("Save") {
                wallet.run { rpc in
                    if creating {
                        let a = try await rpc.createAddress(account: wallet.account, label: label.trimmed)
                        index = a.id
                        query = ""
                    } else if let index {
                        // A scan can mark the edited address used while the alert is open.
                        try await rpc.labelAddress(account: wallet.account, index: index, label: label.trimmed)
                    }
                    try await wallet.storeAndReload(rpc)
                }
            }
        }
    }

    private func clearRequest() {
        addingAmount = false
        request = nil
        amount = ""
    }

    private func paymentCode(_ address: WalletAddress) -> some View {
        // Never show the previous request after a scan moves the default address.
        let payment = request?.address == address.address && !wallet.hidden ? request : nil
        return HStack(alignment: .center, spacing: 22) {
            QRCode(payload: payment?.uri ?? address.address).frame(width: 196, height: 196)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(address.title).font(.headline).lineLimit(1)
                    if address.id > 0 {
                        Button { edit(address) } label: { Image(systemName: "pencil") }
                            .buttonStyle(.plain).help("Edit subaddress label")
                    }
                    Spacer()
                    if address.used || address.id == 0 {
                        Text("Reuse risk").foregroundStyle(.orange)
                    } else if !address.isUnassigned {
                        Text("Reserved").foregroundStyle(.secondary)
                    }
                }
                Text(address.address).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
                if let payment {
                    HStack {
                        Text("\(XMR.format(payment.amount)) XMR").font(.headline.monospacedDigit())
                        Button("Remove amount") { clearRequest() }.buttonStyle(.link)
                    }
                } else {
                    Button("Add amount…") { amount = ""; addingAmount = true }
                        .buttonStyle(.link).disabled(wallet.hidden)
                }
                HStack(spacing: 14) {
                    Button(payment == nil ? "Copy address" : "Copy request") {
                        share(address, text: payment?.uri ?? address.address)
                    }.buttonStyle(ActionStyle())
                    if address.isUnassigned {
                        Button("Mark shared") { share(address, text: nil) }
                            .help("Reserve this QR address locally so it won’t be suggested next time.")
                    } else {
                        Button("Fresh address") { index = nil }
                            .disabled(!wallet.addresses.contains(where: \.isUnassigned))
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).card()
    }

    private var addressList: some View {
        let current = selected?.id
        return VStack(spacing: 10) {
            HStack {
                Picker("Address list", selection: $showAll) {
                    Text(scanned ? "Unused" : "Receiving").tag(false)
                    Text("All").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .help("All includes the primary address and previously used subaddresses.")
                Spacer()
                TextField("Search addresses", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 190)
                Button { creating = true; label = ""; editing = true } label: {
                    Label("New address", systemImage: "plus")
                }
            }
            LazyVStack(spacing: 3) {
                ForEach(filtered) { a in
                    Button { index = a.id } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(a.title).fontWeight(.medium)
                                Text(a.address.abbreviated).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }.lineLimit(1)
                            Spacer()
                            Text(a.used ? "Used" : a.id == 0 ? "Primary" : !a.label.isEmpty ? "Reserved" : scanned ? "Unused" : "Unverified")
                                .foregroundStyle(.secondary).font(.caption)
                            Image(systemName: current == a.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(current == a.id ? Color.ember : Color.secondary)
                        }.padding(12).contentShape(Rectangle())
                            .background(current == a.id ? Color.mist : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
        }.padding(.vertical, 12)
    }

    private func share(_ address: WalletAddress, text: String?) {
        guard address.isUnassigned else {
            if let text { wallet.copy(text) }
            return
        }
        // Only publish the clipboard after the reservation has been saved.
        // Keep this QR selected for the payer until the user leaves Receive.
        let account = wallet.account
        index = address.id
        wallet.run { rpc in
            try await rpc.labelAddress(account: account, index: address.id, label: "Shared")
            try await wallet.storeAndReload(rpc)
            try Task.checkCancellation()
            guard wallet.account == account, wallet.page == .receive, selected?.address == address.address else { return }
            if wallet.hidden && text != nil && text != address.address { return }
            if let text { wallet.copy(text) }
            else { wallet.toast("Marked as shared") }
        }
    }

    func edit(_ address: WalletAddress) { index = address.id; creating = false; label = address.label; editing = true }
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
                .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Monero payment QR code")
        }
    }
}
