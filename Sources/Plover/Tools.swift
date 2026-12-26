import SwiftUI
import WalletKit

struct ToolsPage: View {
    @EnvironmentObject var wallet: WalletModel
    @ViewState private var tool = Tool.message
    @ViewState private var verifying = false
    @ViewState private var fields = Fields()
    @ViewState private var result: Outcome?
    @ViewState private var confirmLookup = false

    private enum Tool: String, CaseIterable {
        case message = "Message signature"
        case payment = "Payment proof"
        case spend = "Spend proof"

        var summary: String {
            switch self {
            case .message: return "A signature ties a message to a Monero address. Only sign text you understand."
            case .payment: return "A payment proof shows how much a specific address received in a transaction."
            case .spend: return "A spend proof shows that you made a transaction without naming the recipient."
            }
        }
    }

    private struct Fields: Equatable {
        var index: UInt32 = 0
        var address = ""
        var transactionID = ""
        var message = ""
        var signature = ""

        var txid: String { transactionID.trimmingCharacters(in: .whitespacesAndNewlines) }
        var recipient: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
        var proof: String { signature.trimmingCharacters(in: .whitespacesAndNewlines) }
        var validID: Bool {
            txid.utf8.count == 64 && txid.utf8.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }
        }

        // Signatures cover bytes. Canonically equivalent strings can have
        // different UTF-8 encodings and must invalidate a previous result.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.index == rhs.index && lhs.address == rhs.address &&
            lhs.transactionID == rhs.transactionID && lhs.signature == rhs.signature &&
            lhs.message.utf8.elementsEqual(rhs.message.utf8)
        }
    }

    private enum Outcome {
        case created(String)
        case checked(Bool, WalletProof?)
    }

    private var signingAddress: WalletAddress? {
        wallet.addresses.first { $0.addressIndex == fields.index }
    }

    private var action: String {
        if tool == .message { return verifying ? "Verify signature" : "Sign message" }
        return verifying ? "Verify proof" : "Create proof"
    }

    private var canSubmit: Bool {
        if needsSpendKey { return false }
        if verifying && fields.proof.isEmpty { return false }
        switch tool {
        case .message:
            return !fields.message.isEmpty && (verifying ? !fields.recipient.isEmpty : signingAddress != nil)
        case .payment:
            return wallet.route != .offline && fields.validID && !fields.recipient.isEmpty
        case .spend:
            return wallet.route != .offline && fields.validID
        }
    }

    private var needsSpendKey: Bool {
        wallet.watchOnly && !verifying && (tool == .message || tool == .spend)
    }

    var body: some View {
        Form {
            Section {
                Picker("Tool", selection: $tool) {
                    ForEach(Tool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Action", selection: $verifying) {
                    Text(tool == .message ? "Sign" : "Create").tag(false)
                    Text("Verify").tag(true)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(tool.summary)
            }
            Section {
                if tool != .message {
                    TextField("Transaction ID", text: $fields.transactionID, prompt: Text("64 hexadecimal characters"))
                        .monospaced()
                }
                if tool == .message && !verifying {
                    addressPicker
                } else if tool != .spend {
                    TextField(tool == .message ? "Signer’s address" : "Recipient’s address",
                              text: $fields.address, prompt: Text("Monero address"), axis: .vertical)
                        .monospaced()
                        .lineLimit(1...3)
                }
                TextField("Message", text: $fields.message,
                          prompt: Text(tool == .message ? "Exact text, including spaces and line breaks" : "Optional"),
                          axis: .vertical)
                    .lineLimit(2...8)
                if verifying {
                    TextField(tool == .message ? "Signature" : "Proof", text: $fields.signature,
                              prompt: Text("Paste here"), axis: .vertical)
                        .monospaced()
                        .lineLimit(2...5)
                }
            }
            Section {
                HStack {
                    status
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Clear") { clear() }
                    Button(action) {
                        if tool != .message, case .tor = wallet.route { confirmLookup = true }
                        else { submit() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
                    .confirmationDialog("Look up this transaction?", isPresented: $confirmLookup, titleVisibility: .visible) {
                        Button(action) { submit() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Your remote node can see which transaction ID you request, even over Tor. Use a local node to keep the lookup private.")
                    }
                }
            }
            if let result { outcome(result) }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 8)
        .autocorrectionDisabled()
        .disabled(wallet.busy)
        .onChange(of: tool) { clear() }
        .onChange(of: verifying) { clear() }
        .onChange(of: wallet.account) { clear() }
        .onChange(of: fields) { result = nil }
        .onDisappear { clear() }
    }

    private var addressPicker: some View {
        Picker("Sign with", selection: $fields.index) {
            ForEach(wallet.addresses) { item in
                let name = item.label.isEmpty ? "Address \(item.addressIndex)" : item.label
                Text("\(name)  ·  \(item.address.prefix(8))…\(item.address.suffix(8))").tag(item.addressIndex)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if needsSpendKey {
            Label("Signing requires the private spend key.", systemImage: "eye")
        } else if tool == .message {
            Label("Processed on this Mac", systemImage: "lock")
        } else if wallet.route == .offline {
            Label("Open your wallet with a node to use proofs.", systemImage: "network.slash")
        } else if !fields.transactionID.isEmpty && !fields.validID {
            Label("Enter a 64-character transaction ID.", systemImage: "exclamationmark.triangle")
        } else {
            Label("Your node can see the transaction ID.", systemImage: "eye")
        }
    }

    @ViewBuilder private func outcome(_ value: Outcome) -> some View {
        Section {
            switch value {
            case .created(let proof):
                HStack {
                    Label(tool == .message ? "Message signed" : "Proof created", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    if tool == .message, let signer = signingAddress {
                        Button("Copy address") { wallet.copy(signer.address) }
                    }
                    Button(tool == .message ? "Copy signature" : "Copy proof") { wallet.copy(proof) }
                }
                Text(verbatim: proof)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(4)
                    .truncationMode(.middle)
            case .checked(let good, let proof):
                Label(good ? "Signature verified" : "Invalid signature",
                      systemImage: good ? "checkmark.seal.fill" : "xmark.seal.fill")
                    .foregroundStyle(good ? Color.green : .red)
                if good, let proof {
                    LabeledContent("Received", value: "\(wallet.amount(proof.received)) XMR")
                    if proof.inPool { LabeledContent("Status", value: "Unconfirmed") }
                    else if proof.confirmations != .max {
                        LabeledContent("Confirmations", value: String(proof.confirmations))
                    }
                }
            }
        }
    }

    private func clear() {
        fields = Fields()
        confirmLookup = false
        result = nil
    }

    private func submit() {
        guard canSubmit else { return }
        result = nil
        let input = fields, account = wallet.account, kind = tool, checking = verifying
        wallet.run { rpc in
            let outcome: Outcome
            switch (kind, checking) {
            case (.message, false):
                outcome = .created(try await rpc.sign(message: input.message, account: account, index: input.index))
            case (.message, true):
                outcome = .checked(try await rpc.verify(message: input.message, address: input.recipient,
                                                         signature: input.proof), nil)
            case (.payment, false):
                outcome = .created(try await rpc.getTxProof(txid: input.txid, address: input.recipient,
                                                            message: input.message))
            case (.payment, true):
                let check = try await rpc.checkTxProof(txid: input.txid, address: input.recipient,
                                                       message: input.message, signature: input.proof)
                outcome = .checked(check.good, check)
            case (.spend, false):
                outcome = .created(try await rpc.getSpendProof(txid: input.txid, message: input.message))
            case (.spend, true):
                outcome = .checked(try await rpc.checkSpendProof(txid: input.txid, message: input.message,
                                                               signature: input.proof), nil)
            }
            guard wallet.rpc === rpc, wallet.account == account, kind == tool,
                  checking == verifying, fields == input else { return }
            result = outcome
        }
    }
}
