import SwiftUI
import WalletKit

struct CoinsPage: View {
    @EnvironmentObject private var wallet: WalletModel
    @ViewState private var query = ""
    @ViewState private var filter = Status.all
    @ViewState private var detail: WalletOutput?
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
        let switching: Bool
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
                    .accessibilityLabel("Reload outputs")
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
        .sheet(item: $detail) { coin in
            VStack(alignment: .leading, spacing: 16) {
                Text("Output details").font(.title.bold())
                Text("\(wallet.amount(coin.amount)) XMR").font(.title2.monospacedDigit())
                LabeledContent("Block", value: coin.blockHeight.formatted())
                if let address = addresses[coin.addressIndex] { identifier("Address", address.address) }
                identifier("Transaction ID", coin.txHash)
                identifier("Output public key", coin.pubkey)
                HStack {
                    Spacer()
                    Button("Close") { detail = nil }.keyboardShortcut(.cancelAction)
                }
            }.frame(width: 495).padding(28).disableWritingTools()
        }
        .task(id: Refresh(account: wallet.account, scan: wallet.lastScan, revision: revision, switching: wallet.changingNode)) { await load() }
    }

    private func row(_ coin: WalletOutput, address: WalletAddress?) -> some View {
        let status = Status.of(coin)
        let title = address?.label.trimmed ?? ""
        return HStack(spacing: 15) {
            Button { detail = coin } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title.isEmpty ? "Address \(coin.addressIndex)" : title)
                            .lineLimit(1).fontWeight(.medium)
                        Text("Block \(coin.blockHeight.formatted()) · \(status.rawValue)")
                            .foregroundStyle(coin.frozen ? Color.blue : Color.secondary).font(.caption)
                    }
                    Spacer()
                    Text("\(wallet.amount(coin.amount)) XMR")
                        .font(.body.monospacedDigit().weight(.medium)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Show output details")
            if !wallet.watchOnly {
                Button(coin.frozen ? "Thaw" : "Freeze") { toggle(coin) }
                    .frame(width: 64)
                    .disabled(loading || wallet.busy || wallet.syncing || coin.keyImage.isEmpty)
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
        guard !wallet.changingNode, let rpc = wallet.rpc else { return }
        let session = wallet.sessionID
        let account = wallet.account
        func current() -> Bool {
            !Task.isCancelled && session == wallet.sessionID && account == wallet.account &&
                wallet.rpc === rpc && !wallet.changingNode
        }
        loading = true
        failed = false
        do {
            let list = try await rpc.outputs(account: account)
            guard current() else { return }
            wallet.outputs = list.sorted { $0.blockHeight > $1.blockHeight }
        } catch {
            guard current() else { return }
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
