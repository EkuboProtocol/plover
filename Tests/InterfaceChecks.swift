import AppKit
import SwiftUI
import WalletKit

// Run only from scripts/check-interface.sh. Tests use generated stagenet keys,
// a private scratch vault and the helpers inside the actual packaged app.
@main struct InterfaceChecks {
    @MainActor static func main() async {
        _ = NSApplication.shared
        umask(0o077)
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let directory = base.appendingPathComponent(".build/check-\(UUID())")
        let runtime = base.appendingPathComponent("dist/Plover.app/Contents/Resources/runtime/bin")
        let wallet = WalletModel(storage: directory, runtime: runtime)
        do {
            try await exercise(wallet)
            await wallet.quit()
            try FileManager.default.removeItem(at: directory)
            print("OK   Packaged helpers, backup, restore, unlock, fresh subaddress and locking")
        } catch {
            await wallet.quit()
            try? FileManager.default.removeItem(at: directory)
            print("FAILED   \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor static func exercise(_ wallet: WalletModel) async throws {
        let clock = ContinuousClock()
        func idle() async throws {
            let deadline = clock.now + .seconds(30)
            while wallet.busy, clock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            if wallet.busy { throw EngineError.engine }
            if let failure = wallet.failure {
                print(failure)
                throw EngineError.unavailable
            }
        }
        try await render(wallet, "welcome")
        wallet.chain = .stage
        wallet.route = .offline
        let password = UUID().uuidString
        wallet.open("Daily", password: password, enrollment: .new)
        try await idle()
        let seed = wallet.backup
        guard wallet.screen == .backup, seed.split(separator: " ").count == 25 else { throw EngineError.files }
        await wallet.quit()
        guard wallet.backup.isEmpty, wallet.rpc == nil else { throw EngineError.engine }
        let first = clock.now
        wallet.open("Daily", password: password)
        try await idle()
        print("Offline unlock including process launch, TLS and first account read took \(first.duration(to: clock.now))")
        guard wallet.screen == .wallet, !wallet.watchOnly, let primary = wallet.addresses.first?.address,
              let last = wallet.addresses.last, last.id > 0, !last.used else { throw EngineError.files }
        for page in Page.allCases {
            wallet.page = page
            try await render(wallet, page.rawValue)
        }
        await wallet.quit()
        wallet.open("Restored", password: password, enrollment: .words(seed, "", nil))
        try await idle()
        wallet.open("Restored", password: password)
        try await idle()
        guard wallet.addresses.first?.address == primary, !wallet.watchOnly else { throw EngineError.files }
        await wallet.quit()
        let files = try FileManager.default.contentsOfDirectory(atPath: wallet.vault.folder(.stage).path)
        guard !files.contains(where: { $0.hasSuffix(".address.txt") }) else { throw EngineError.files }
        let next = WalletModel(storage: wallet.vault.root, runtime: wallet.binaries)
        guard next.chain == .stage, next.route == .offline, next.names.count == 2 else { throw EngineError.files }
        if CommandLine.arguments.contains("--tor") {
            let network = Backend(binaries: wallet.binaries, vault: wallet.vault)
            do {
                print("Starting packaged Tor and Monero helpers")
                let client = try await network.start(chain: .main, route: .tor(Chain.main.onions[0]))
                print("Creating disposable wallet with live node height")
                try await client.createWallet(name: "Disposable", password: UUID().uuidString)
                print("Starting chunked refresh")
                try await client.autoRefresh(true, period: 12)
                try await Task.sleep(for: .seconds(2))
                print("Reading height during background scan")
                _ = try await client.height()
                print("Ending chunked refresh")
                try await client.autoRefresh(false)
                print("Confirming current height")
                try await client.refresh()
                guard try await client.height() > 3_000_000 else { throw EngineError.route }
                print("Closing wallet")
                try await client.closeWallet()
                await network.stop()
                print("OK   Signed Tor and wallet helpers synced a disposable wallet")
            } catch {
                await network.stop()
                throw error
            }
        }
    }

    @MainActor static func render(_ wallet: WalletModel, _ name: String) async throws {
        guard CommandLine.arguments.contains("--preview") else { return }
        let content = RootView().environmentObject(wallet).frame(width: 1030, height: 710)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1030, height: 710),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: image)
        let data = image.representation(using: .png, properties: [:])!
        try data.write(to: URL(fileURLWithPath: ".build/\(name).png"))
    }
}
