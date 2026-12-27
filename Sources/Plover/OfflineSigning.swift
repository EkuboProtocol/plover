import AppKit
import SwiftUI
import WalletKit

/// Online view wallet → offline signer → online view wallet.
/// Files use the native Monero format. No secrets are attached as sidecars.
struct SigningPage: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var submitMode = false
    @ViewState private var address = ""
    @ViewState private var amount = ""
    @ViewState private var unsigned: WalletUnsigned?
    @ViewState private var request: WalletSigningRequest?
    @ViewState private var signed: WalletSigned?
    @ViewState private var incoming: Data?
    @ViewState private var fingerprint = ""
    @ViewState private var submitted: String?
    @ViewState private var panel: NSSavePanel?
    @ViewState private var saving = false
    @ViewState private var confirmed = false

    private var ready: Bool {
        wallet.lastScan != nil && !wallet.syncError && !wallet.syncing && wallet.route != .offline
    }

    var body: some View {
        Form {
            if wallet.watchOnly && wallet.route != .offline {
                Section {
                    Picker("View wallet", selection: $submitMode) {
                        Text("Prepare payment").tag(false)
                        Text("Submit signed file").tag(true)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if !ready {
                        Text("Wait for a successful sync before preparing or submitting a payment.")
                    } else {
                        Text("A view wallet can miss older spends. Check your available funds before preparing a payment.")
                    }
                }
                if submitMode { submission } else { preparation }
            } else if !wallet.watchOnly && wallet.route == .offline {
                signing
            } else {
                Section {
                    Label("Use two wallets for offline signing", systemImage: "externaldrive")
                        .font(.headline)
                    Text("Prepare a payment in a synced view wallet. Move the unsigned file to a Mac holding the matching spend key and open that wallet in Offline mode.")
                    Text("Check the address and fee there before signing. Return the signed file to the view wallet and verify its fingerprint to submit.")
                    Button("Close wallet") { wallet.lock() }
                }
            }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 8)
        .disabled(wallet.busy || saving)
        .onChange(of: submitMode) { clear() }
        .onChange(of: wallet.account) { clear() }
        .onDisappear {
            panel?.cancel(nil)
            clear()
        }
    }

    @ViewBuilder private var preparation: some View {
        if let unsigned {
            Section {
                payment(address, amount: unsigned.amount, fee: unsigned.fee)
                HStack {
                    Button("Start over") { clear() }
                    Spacer()
                    Button("Save unsigned file…") { save(unsigned.file, signed: false) }
                        .buttonStyle(.borderedProminent)
                        .disabled(wallet.hidden)
                }
            } header: {
                Text("Unsigned payment")
            } footer: {
                Text("Nothing has been sent. Move the file to the matching offline wallet using private removable storage.")
            }
        } else {
            Section {
                TextField("Recipient", text: $address, prompt: Text("Monero address"), axis: .vertical)
                    .monospaced().lineLimit(2...4)
                TextField("Amount in XMR", text: $amount, prompt: Text("0.00"))
                    .monospacedDigit()
                HStack {
                    Text("Available  \(wallet.amount(wallet.balance?.unlockedBalance ?? 0)) XMR")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Prepare payment") {
                        guard let value = XMR.parse(amount) else { return }
                        let target = WalletDestination(address: address.trimmed, amount: value)
                        wallet.run { rpc in
                            let file = try await rpc.prepareUnsignedTransfer(account: wallet.account, destination: target)
                            try Task.checkCancellation()
                            address = target.address
                            unsigned = file
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready || address.trimmed.isEmpty || (XMR.parse(amount) ?? 0) == 0 || wallet.hidden)
                }
            } footer: {
                Text(wallet.hidden ? "Show amounts to review a payment." : "Use one recipient per file. The fee is calculated before export.")
            }
        }
    }

    @ViewBuilder private var signing: some View {
        if let signed {
            Section {
                Label("Signed offline", systemImage: "checkmark.seal")
                    .font(.headline)
                identifier("File fingerprint · SHA-256", signed.fingerprint)
                identifier("Transaction ID", signed.txid)
                HStack {
                    Button("Done") { clear() }
                    Spacer()
                    Button("Save signed file…") { save(signed.file, signed: true) }
                        .buttonStyle(.borderedProminent)
                }
            } footer: {
                Text("Keep the fingerprint separate from the file. The view wallet needs it before submission. Anyone with this signed file and the matching view key can submit the payment.")
            }
        } else if let request {
            Section {
                payment(request.destination.address, amount: request.destination.amount, fee: request.fee)
                LabeledContent("Ring size", value: String(request.ringSize))
                if request.changeAmount > 0 {
                    LabeledContent("Change to your wallet", value: "\(wallet.amount(request.changeAmount)) XMR")
                    identifier("Verified change address", request.changeAddress)
                }
                Toggle("I verified the full address, amount and fee", isOn: $confirmed)
                    .disabled(wallet.hidden)
                HStack {
                    Button("Cancel") { clear() }
                    Spacer()
                    Button("Sign offline") {
                        wallet.run { rpc in
                            try await wallet.authorizePayment("Sign the reviewed Monero payment offline", using: rpc)
                            guard confirmed, !wallet.hidden else { throw CancellationError() }
                            let result = try await rpc.signTransfer(request)
                            try Task.checkCancellation()
                            signed = result
                            try await rpc.store()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!confirmed || wallet.hidden)
                }
            } header: {
                Text("Review before signing")
            } footer: {
                Text(wallet.hidden ? "Show amounts to complete your review." : "Compare with the original payment instructions. The online wallet could have provided an incorrect address.")
            }
        } else {
            Section {
                Label("Sign on this Mac", systemImage: "lock.shield")
                    .font(.headline)
                Text("Choose the unsigned file from the matching view wallet. You’ll review the payment before signing.")
                Button("Open unsigned file…") { load(signed: false) }
                    .buttonStyle(.borderedProminent)
            } footer: {
                Text("Use an offline Mac for stronger separation. Offline mode disconnects this wallet from nodes.")
            }
        }
    }

    @ViewBuilder private var submission: some View {
        if let submitted {
            Section {
                Label("Submitted to the node", systemImage: "checkmark.circle")
                identifier("Transaction ID", submitted)
                Button("Done") { clear() }
            }
        } else if let incoming {
            Section {
                Text("Enter the SHA-256 fingerprint shown on the offline Mac. Use an independent copy, never a value provided alongside the file.")
                TextField("Fingerprint", text: $fingerprint, prompt: Text("64 hexadecimal characters"), axis: .vertical)
                    .monospaced().lineLimit(2...4)
                let expected = fingerprint.filter { !$0.isWhitespace }
                if !expected.isEmpty && (expected.utf8.count != 64 || !expected.allSatisfy(\.isHexDigit)) {
                    Text("Enter all 64 characters.").foregroundStyle(.secondary)
                }
                HStack {
                    Button("Cancel") { clear() }
                    Spacer()
                    Button("Verify and submit") {
                        wallet.run { rpc in
                            try await wallet.authorizePayment("Submit the signed Monero payment after fingerprint verification", using: rpc)
                            guard ready else { throw CancellationError() }
                            self.incoming = nil
                            let txid = try await rpc.submitTransfer(incoming, expectedFingerprint: expected)
                            try Task.checkCancellation()
                            submitted = txid
                            try await rpc.store()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready || expected.utf8.count != 64 || !expected.allSatisfy(\.isHexDigit))
                }
            } footer: {
                Text("The wallet cannot preview a signed file. A match submits the transaction immediately. Confirm the payment details on the signer first.")
            }
        } else {
            Section {
                Text("Bring the signed file back from the offline Mac and keep its fingerprint handy.")
                Button("Open signed file…") { load(signed: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
            }
        }
    }

    @ViewBuilder private func payment(_ address: String, amount: UInt64, fee: UInt64) -> some View {
        identifier("Recipient address", address)
        LabeledContent("Recipient receives", value: "\(wallet.amount(amount)) XMR")
        LabeledContent("Network fee", value: "\(wallet.amount(fee)) XMR")
        LabeledContent("Total", value: "\(wallet.amount(amount + fee)) XMR").fontWeight(.semibold)
    }

    private func identifier(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: text).font(.system(.body, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func clear() {
        address = ""
        amount = ""
        unsigned = nil
        request = nil
        signed = nil
        incoming = nil
        fingerprint = ""
        submitted = nil
        confirmed = false
    }

    private func load(signed: Bool) {
        guard let window = NSApp.keyWindow else { return }
        let dialog = NSOpenPanel()
        dialog.canChooseDirectories = false
        dialog.allowsMultipleSelection = false
        dialog.resolvesAliases = false
        dialog.message = "Choose a local Monero transfer file."
        panel = dialog
        wallet.run { rpc in
            defer { panel = nil }
            guard await dialog.beginSheetModal(for: window) == .OK, let url = dialog.url else { return }
            try Task.checkCancellation()
            let file = try WalletFile.read(url, signed: signed)
            if signed {
                incoming = file
            } else {
                request = try await rpc.describeTransfer(file)
            }
        }
    }

    private func save(_ file: Data, signed: Bool) {
        guard let window = NSApp.keyWindow else { return }
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = (signed ? "signed-" : "unsigned-") + UUID().uuidString.prefix(8) + ".tx"
        dialog.message = "Use private removable storage. Avoid shared or cloud-synced folders."
        panel = dialog
        saving = true
        wallet.run { _ in
            defer { panel = nil; saving = false }
            guard await dialog.beginSheetModal(for: window) == .OK, let url = dialog.url else { return }
            try Task.checkCancellation()
            do {
                try WalletFile.write(file, signed: signed, to: url)
                wallet.toast(signed ? "Signed file saved" : "Unsigned file saved")
            } catch {
                wallet.failure = "Choose a new filename on local storage outside a cloud-synced folder."
            }
        }
    }
}
