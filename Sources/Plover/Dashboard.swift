import SwiftUI
import WalletKit
import UniformTypeIdentifiers

struct Dashboard: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var editingAccount = false
    @ViewState private var newAccount = false
    @ViewState private var label = ""
    private var displayedPage: Page {
        guard wallet.screen == .viewing else { return wallet.page }
        if wallet.page == .settings { return .settings }
        // SigningPage only shows instructions for an online spending wallet.
        if wallet.page == .sign && !wallet.watchOnly && wallet.route != .offline { return .sign }
        return .overview
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Brand().padding(.leading, 9).padding(.bottom, 17)
                VStack(alignment: .leading, spacing: 6) {
                    Text(wallet.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    accountMenu
                }.padding(10).background(Color.mist, in: RoundedRectangle(cornerRadius: 11))
                    .padding(.bottom, 13)
                ForEach(Page.allCases, id: \.self) { page in
                    if page == .coins { Divider().padding(.horizontal, 10).padding(.vertical, 9) }
                    if page == .settings { Spacer(minLength: 8) }
                    Button { wallet.navigate(to: page) } label: {
                        HStack(spacing: 11) {
                            Image(systemName: page.symbol).frame(width: 21)
                                .foregroundStyle(displayedPage == page ? Color.ember : Color.secondary)
                            Text(page.rawValue).font(.system(size: 14, weight: displayedPage == page ? .semibold : .regular))
                            Spacer()
                        }.padding(.horizontal, 11).frame(height: 37).contentShape(Rectangle())
                            .background(displayedPage == page ? Color.primary.opacity(0.08) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).disabled(wallet.busy)
                }
                Divider().padding(.vertical, 8)
                Button { wallet.networkSheet = true } label: {
                    HStack(spacing: 11) {
                        Image(systemName: wallet.route == .offline ? "wifi.slash" : "shield.lefthalf.filled")
                            .foregroundStyle(Color.secondary).frame(width: 21)
                        Text("\(wallet.chain.rawValue) · \(wallet.route.title)").font(.callout)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.caption2)
                    }.padding(.horizontal, 11).frame(height: 35).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(wallet.busy)
            }.padding(.horizontal, 14).padding(.top, 53).padding(.bottom, 19).frame(width: 221)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    Text(displayedPage.rawValue).font(.system(size: 26, weight: .semibold)).tracking(-0.55)
                    Spacer()
                    if displayedPage != .overview && wallet.syncing { ScanStatus(compact: true) }
                    if wallet.busy { ProgressView().controlSize(.small) }
                    if wallet.watchOnly { Text("View-only").fontWeight(.medium).foregroundStyle(.orange) }
                    Button { wallet.hidden.toggle() } label: {
                        Image(systemName: wallet.hidden ? "eye.slash" : "eye")
                    }.help(wallet.hidden ? "Show amounts" : "Hide amounts")
                    Button { wallet.lockForPrivacy() } label: { Image(systemName: "lock") }.help("Lock wallet (⌘L)")
                }.font(.system(size: 16)).buttonStyle(.plain)
                    .padding(.horizontal, 32).padding(.top, 43).padding(.bottom, 21)
                if wallet.screen == .wallet && wallet.syncError && !wallet.syncing && wallet.page != .overview {
                    HStack {
                        Label("Sync failed. Balances may be stale.", systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Change node") { wallet.networkSheet = true }
                        Button("Retry") { wallet.refresh() }.disabled(wallet.busy)
                    }.padding(.horizontal, 30).padding(.bottom, 12).foregroundStyle(.orange)
                }
                Group {
                    switch displayedPage {
                    case .overview: Overview()
                    case .send: SendPage()
                    case .receive: ReceivePage()
                    case .contacts: ContactsPage()
                    case .coins: CoinsPage()
                    case .tools: ToolsPage()
                    case .settings: Preferences()
                    case .sign: SigningPage()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .sheet(isPresented: Binding(get: { wallet.screen == .viewing && wallet.accessPage != nil },
                                    set: { if !$0 { wallet.accessPage = nil } })) {
            AccessPrompt().environmentObject(wallet)
        }
        .alert(newAccount ? "Create account" : "Rename account", isPresented: $editingAccount) {
            TextField("Account name", text: $label)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                wallet.run { rpc in
                    if newAccount {
                        let id = try await rpc.createAccount(label: label.trimmed)
                        try await wallet.storeAndReload(rpc, account: id)
                    } else {
                        try await rpc.labelAccount(account: wallet.account, label: label.trimmed)
                        try await wallet.storeAndReload(rpc)
                    }
                }
            }.disabled(label.trimmed.isEmpty)
        }
    }

    private var accountMenu: some View {
        Menu {
            ForEach(wallet.accounts) { account in
                Button {
                    wallet.selectAccount(account.id)
                } label: {
                    if wallet.account == account.id {
                        Label(account.title, systemImage: "checkmark")
                    } else { Text(account.title) }
                }
            }
            if wallet.screen == .wallet {
                Divider()
                Button("New account…") { newAccount = true; label = ""; editingAccount = true }
                Button("Rename account…") { newAccount = false; label = wallet.selectedAccount?.label ?? ""; editingAccount = true }
            }
        } label: {
            HStack {
                Text(wallet.selectedAccount?.title ?? "Primary account").fontWeight(.semibold).lineLimit(1)
                if wallet.pendingAccount != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Switching accounts")
                }
            }
        }.menuStyle(.borderlessButton).frame(maxWidth: .infinity, alignment: .leading).disabled(wallet.busy)
    }
}

extension WalletAccount {
    var title: String { label.isEmpty ? "Account \(id)" : label }
}

struct ScanStatus: View {
    @EnvironmentObject var wallet: WalletModel
    var compact = false
    private var locked: Bool { wallet.screen == .locked }

    var body: some View {
        Group {
            if wallet.route == .offline && locked {
                Label("Offline", systemImage: "wifi.slash").foregroundStyle(.secondary)
            } else if wallet.route == .offline {
                HStack {
                    Label("Offline · showing saved balances", systemImage: "wifi.slash")
                    Spacer()
                    Text("Saved height \(wallet.height.formatted())")
                }.foregroundStyle(.secondary)
            } else {
                // Height only advances between batches. A long Tor request
                // alone doesn't tell us that the scan has stopped.
                TimelineView(.periodic(from: .now, by: 5)) { tick in
                    let pending = wallet.batchPending
                    let active = wallet.syncing || (pending && !wallet.syncError)
                    let elapsed = wallet.lastBatchActivity.map { max(0, ProcessInfo.processInfo.systemUptime - $0) }
                    let slow = wallet.scanProgress.stalled || (pending && (elapsed ?? 0) >= 45)
                    if compact {
                        scanning(pending: pending, slow: slow, elapsed: elapsed)
                            .frame(maxWidth: 190).help("See Overview for scan details.")
                    } else {
                        VStack(spacing: 7) {
                            HStack(spacing: 12) {
                                if locked && wallet.resuming && !wallet.canCancelResume {
                                    Label("Scan paused for unlock", systemImage: "pause.circle").foregroundStyle(.secondary)
                                    Spacer()
                                } else if (locked || wallet.screen == .viewing) && wallet.syncError && !pending {
                                    Label("Retrying scanner connection", systemImage: "arrow.clockwise").foregroundStyle(.secondary)
                                    Spacer()
                                } else if active {
                                    scanning(pending: pending, slow: slow, elapsed: elapsed)
                                } else {
                                    status(at: tick.date, elapsed: elapsed)
                                    Spacer()
                                }
                                if !locked { controls(slow: slow && active) }
                            }.frame(minHeight: 20)
                            if !locked { heights }
                        }
                    }
                }
            }
        }.font(.callout).monospacedDigit().lineLimit(1)
    }

    @ViewBuilder private func controls(slow: Bool) -> some View {
        if slow && wallet.route.usesTor {
            Button("Change node…") { wallet.networkSheet = true }.disabled(wallet.busy)
        } else if wallet.screen == .wallet && wallet.syncError && !wallet.syncing {
            Button("Change node") { wallet.networkSheet = true }
            Button("Retry") { wallet.refresh() }.disabled(wallet.busy)
        } else if wallet.screen == .wallet {
            Button { wallet.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).disabled(wallet.busy || wallet.syncing)
                .accessibilityLabel("Refresh").help("Refresh (⌘R)")
        }
    }

    @ViewBuilder private func status(at date: Date, elapsed: TimeInterval?) -> some View {
        if wallet.syncError {
            Label(locked ? "Background sync failed" : "Sync failed. Balances may be stale.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        } else if locked || wallet.screen == .viewing {
            if let head = wallet.scanProgress.head, !wallet.scanProgress.isEstimate, head < wallet.height {
                Label("Node behind wallet", systemImage: "clock.badge.exclamationmark").foregroundStyle(.orange)
            } else if wallet.scanProgress.remaining == 0, !wallet.scanProgress.isEstimate,
                      let elapsed, elapsed <= 120 {
                Label("Caught up with node", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label("Checking for updates", systemImage: "clock").foregroundStyle(.secondary)
            }
        } else if let last = wallet.lastScan {
            let stamp = last.formatted(date: .omitted, time: .standard)
            if let head = wallet.scanProgress.head, head < wallet.height {
                Label("Node behind wallet · scanned at \(stamp)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if date.timeIntervalSince(last) > 120 || (wallet.scanProgress.remaining ?? 0) > 0 {
                Label("Balances may be stale · scanned at \(stamp)", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange)
            } else if wallet.scanProgress.remaining == nil || wallet.scanProgress.isEstimate {
                Label("Scanned at \(stamp)", systemImage: "clock").foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Synced with node · \(stamp)")
            }
        } else {
            Label("Waiting for sync", systemImage: "clock").foregroundStyle(.secondary)
        }
    }

    private var heights: some View {
        let scan = wallet.scanProgress
        return HStack {
            if let head = scan.head {
                if scan.isEstimate {
                    Text("Scanned \(wallet.height.formatted()) / ~\(head.formatted()) estimated")
                        .help("Based on an offline checkpoint and 2 minutes per block until the node reports its height.")
                } else {
                    Text("Scanned \(wallet.height.formatted()) / \(head.formatted()) reported by node")
                        .help("The selected node reports its height. A node can be behind the network.")
                }
                Spacer()
                if let left = scan.remaining, head >= wallet.height {
                    Text(scan.isEstimate ? "About \(left.formatted()) blocks left" : left == 1 ? "1 block left" : "\(left.formatted()) blocks left")
                }
            } else {
                Text("Scanned height \(wallet.height.formatted())")
                Spacer()
                Text(wallet.syncing ? "Checking node height…" : "Node height unavailable")
            }
        }.foregroundStyle(.secondary)
    }

    private func scanning(pending: Bool, slow: Bool, elapsed: TimeInterval?) -> some View {
        let scan = wallet.scanProgress
        let checking = scan.remaining == 0
        let title = pending ? "Loading blocks" : slow ? "Waiting for progress" : checking ? "Checking tip" : "Scanning"
        return HStack(spacing: 9) {
            Text(compact && slow && !pending ? "Waiting" : title).fontWeight(.medium)
            ProgressView(value: checking ? nil : scan.fraction).progressViewStyle(.linear).controlSize(.small)
                .tint(.ember).accessibilityLabel("Current wallet scan")
                .help("Scan progress uses an estimate until the selected node reports its height.")
            if !checking, let fraction = scan.fraction {
                Text(fraction, format: .percent.precision(.fractionLength(1)).rounded(rule: .down))
                    .fontWeight(.medium)
            }
            if !compact {
                if slow, let seconds = elapsed ?? scan.secondsWithoutAdvance {
                    let age = Duration.seconds(seconds).formatted(.units(
                        allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
                    Text(pending ? "Waiting \(age)" : elapsed == nil ? age : "Last batch \(age) ago").foregroundStyle(.secondary)
                } else if !slow && !checking {
                    Text(estimate(scan.eta)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func estimate(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "Estimating…" }
        if seconds < 60 { return "Under a minute left" }
        if seconds > 604_800 { return "Over a week left" }
        let time = Duration.seconds(seconds).formatted(.units(
            allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2))
        return "About \(time) left"
    }
}

struct Overview: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var query = ""
    @ViewState private var filter = "All"
    @ViewState private var detail: WalletTransfer?
    @ViewState private var exporting = false
    @ViewState private var exportPanel: NSSavePanel?
    var items: [WalletTransfer] {
        wallet.transfers.filter { item in
            let matches = filter == "All" || (filter == "Received" ? item.incoming : !item.incoming)
            return matches && (query.isEmpty || [item.txid, item.address, item.note, item.type, wallet.amount(item.amount)]
                .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    var body: some View {
        VStack(spacing: 17) {
            balance
            ScanStatus()
            if wallet.screen == .viewing {
                HStack(spacing: 8) {
                    Label(viewStatus, systemImage: "lock.shield").foregroundStyle(.secondary)
                    Spacer()
                    Button("Unlock for full access") { wallet.accessPage = .overview }
                        .buttonStyle(.link).disabled(wallet.busy).fixedSize()
                }.font(.callout)
            }
            if wallet.watchOnly {
                Text("A view-only balance may include spent outputs until key images are available.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                Text("Activity").font(.title2.weight(.semibold))
                Spacer()
                TextField("Search activity", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 178)
                Picker("Direction", selection: $filter) {
                    ForEach(["All", "Received", "Sent"], id: \.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize()
                if wallet.screen == .wallet {
                    Button { exporting = true } label: { Image(systemName: "square.and.arrow.up") }
                        .help("Export filtered activity as CSV").disabled(items.isEmpty)
                }
            }.padding(.top, 7)
            Divider()
            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray").font(.system(size: 29, weight: .light)).foregroundStyle(.secondary)
                    Text(wallet.transfers.isEmpty ? (wallet.syncing ? "Checking for payments" : "No transactions yet") : "No matches").font(.headline)
                    Text(wallet.transfers.isEmpty ? "Payments will appear here as the wallet scans." : "Try a different search or filter.")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            Button { detail = item } label: { TransferRow(item: item) }.buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 32).padding(.bottom, 23)
        .onDisappear { exportPanel?.cancel(nil) }
        .sheet(item: $detail) { item in TransferDetail(item: item).environmentObject(wallet) }
        .alert("Export unencrypted activity?", isPresented: $exporting) {
            Button("Cancel", role: .cancel) {}
            Button("Choose location…") { export() }
        } message: { Text("The CSV includes exact amounts, times and transaction IDs, even when amounts are hidden. Store it privately.") }
    }

    private var viewStatus: String {
        if wallet.busy && !wallet.resuming { return wallet.progress }
        if wallet.pendingAccount != nil {
            return wallet.overviewDelayed ? "Retrying account switch…" : "Loading selected account…"
        }
        if wallet.overviewDelayed { return "View-only · Showing saved balances. Retrying…" }
        return "View-only · Recent spends may be missing."
    }

    var balance: some View {
        ZStack(alignment: .leading) {
            Color.ink
            HStack(spacing: 0) {
                Spacer()
                Shore(compact: true).frame(width: 330)
                    .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .leading, endPoint: .trailing))
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(wallet.screen == .viewing ? "Estimated balance" : "Available balance")
                    .font(.system(size: 14, weight: .medium)).opacity(0.78)
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text(wallet.amount(wallet.screen == .viewing ? (wallet.balance?.balance ?? 0) : (wallet.balance?.unlockedBalance ?? 0)))
                        .font(.system(size: 40, weight: .medium, design: .rounded))
                        .lineLimit(1).minimumScaleFactor(0.48).monospacedDigit()
                    Text("XMR").font(.title3.bold()).opacity(0.76)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 165)
                if wallet.screen != .viewing, let b = wallet.balance, b.unlockedBalance < b.balance {
                    Text("\(wallet.amount(b.balance - b.unlockedBalance)) XMR locked · \(b.blocksToUnlock) blocks")
                        .font(.caption)
                }
                HStack(spacing: 10) {
                    Button { wallet.navigate(to: .send) } label: { Label("Send", systemImage: "arrow.up.right") }
                        .buttonStyle(ActionStyle())
                    Button { wallet.navigate(to: .receive) } label: { Label("Receive", systemImage: "arrow.down.left") }
                        .buttonStyle(ActionStyle(prominent: false))
                }.padding(.top, 5)
            }.foregroundStyle(.white).padding(.horizontal, 25).environment(\.colorScheme, .dark)
        }.frame(height: 201).clipShape(RoundedRectangle(cornerRadius: 18))
    }

    func export() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        exportPanel = panel
        let session = wallet.sessionID
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Activity.csv"
        panel.beginSheetModal(for: window) { response in
            exportPanel = nil
            guard session == wallet.sessionID, response == .OK, let url = panel.url else { return }
            writeActivity(to: url)
        }
    }

    private func writeActivity(to url: URL) {
        var csv = "unix_time,type,amount_xmr,fee_xmr,block,txid\n"
        for t in items {
            let kind = ["in","out","pending","failed","pool","block"].contains(t.type) ? t.type : "other"
            let hash = t.txid.filter(\.isHexDigit)
            csv += "\(t.timestamp),\(kind),\(XMR.format(t.amount)),\(XMR.format(t.fee)),\(t.height),\(hash)\n"
        }
        do {
            let folder = try url.deletingLastPathComponent().resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
            guard url.isFileURL, folder.volumeIsLocal == true, folder.isUbiquitousItem != true else { throw EngineError.files }
            try Data(csv.utf8).write(to: url, options: .withoutOverwriting)
        } catch { wallet.failure = "Choose a new CSV filename in a local folder outside iCloud." }
    }
}

extension WalletTransfer {
    var incoming: Bool { ["in", "pool", "block"].contains(type) }
    var title: String {
        if doubleSpendSeen { return "Conflicting payment" }
        switch type {
        case "pool": return "Incoming · unconfirmed"
        case "pending": return "Sent · pending"
        case "failed": return "Failed"
        default: return incoming ? "Received" : "Sent"
        }
    }
    var date: String {
        Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(date: .abbreviated, time: .shortened)
    }
}

struct TransferRow: View {
    @EnvironmentObject var wallet: WalletModel
    let item: WalletTransfer
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: item.incoming ? "arrow.down.left" : "arrow.up.right")
                .foregroundStyle(item.incoming ? Color.green : Color.primary)
                .frame(width: 35, height: 35).background(Color.mist, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(item.note.isEmpty ? item.title : item.note).fontWeight(.medium).lineLimit(1)
                Text(item.note.isEmpty ? item.date : "\(item.title) · \(item.date)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(item.incoming ? "+" : "−")\(wallet.amount(item.amount)) XMR")
                .font(.body.monospacedDigit().weight(.medium))
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }.padding(.vertical, 13).contentShape(Rectangle())
    }
}

struct TransferDetail: View {
    @EnvironmentObject var wallet: WalletModel
    @Environment(\.dismiss) var dismiss
    let item: WalletTransfer
    @ViewState private var note = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(item.title).font(.title.bold())
            Text("\(wallet.amount(item.amount)) XMR").font(.title2.monospacedDigit())
            LabeledContent("Date", value: item.date)
            LabeledContent("Confirmations", value: "\(item.confirmations)")
            LabeledContent("Fee", value: wallet.amount(item.fee) + " XMR")
            LabeledContent("Block", value: String(item.height))
            Field("Transaction ID") { HStack { Text(item.txid).font(.body.monospaced()); CopyButton(value: item.txid) } }
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(item.destinations.indices, id: \.self) { i in
                        let d = item.destinations[i]
                        Field("\(wallet.amount(d.amount)) XMR") {
                            HStack { Text(d.address).font(.callout.monospaced()); CopyButton(value: d.address) }
                        }
                    }
                }
            }.frame(height: item.destinations.isEmpty ? 0 : 108)
            if wallet.screen == .wallet { TextField("Private note", text: $note).entry() }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if wallet.screen == .wallet {
                    Button("Save note") {
                        wallet.run { rpc in
                            try await rpc.setNote(txid: item.txid, note: note)
                            try await wallet.storeAndReload(rpc)
                            dismiss()
                        }
                    }.disabled(note == item.note || wallet.busy)
                }
            }
        }.frame(width: 495).padding(28).onAppear { note = item.note }.disableWritingTools()
    }
}
