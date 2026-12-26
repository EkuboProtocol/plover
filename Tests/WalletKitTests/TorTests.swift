import Foundation
import WalletKit

/// Offline checks. The test executable only reports simulated Tor notices.
enum TorTests {
    private enum Failure: Error {
        case unsafeDirectoryAccepted, wrongPort, stop, cancellation
    }

    static func run() async throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: manager.currentDirectoryPath)
            .appendingPathComponent(".cache/tor-test-\(UUID().uuidString)")
        let executable = root.appendingPathComponent("fixture")
        let data = root.appendingPathComponent("data")
        try manager.createDirectory(at: data, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }

        let script = #"""
        #!/bin/sh
        set -eu
        for item in '--defaults-torrc - -f -' '--ClientOnly 1' '--SafeLogging 1' '--SafeSocks 1' \
                    '--__OwningControllerProcess' '--SocksPort 127.0.0.1:auto OnionTrafficOnly' \
                    'IsolateDestAddr' 'IsolateDestPort' 'IsolateSOCKSAuth'; do
            case "$*" in *"$item"*) ;; *) exit 1 ;; esac
        done
        if [ ! -f ready ]; then exec /bin/sleep 10; fi
        echo '[notice] Opened Socks listener connection (ready) on 0.0.0.0:9050'
        echo '[notice] Bootstrapped 99% (circuit_create): Almost there'
        printf '[notice] Opened Socks listener connection (ready) on 127.0.'
        /bin/sleep 0.1
        echo '0.1:51811'
        echo '[notice] Bootstrapped 100% (done): Done'
        exec /bin/sleep 10
        """#
        try script.write(to: executable, atomically: false, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let client = TorService(executable: executable, dataDirectory: data)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.path)
        do {
            _ = try await client.start()
            await client.stop()
            throw Failure.unsafeDirectoryAccepted
        } catch TorService.Failure.directory {}

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
        let task = Task { try await client.start() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            _ = try await task.value
            await client.stop()
            throw Failure.cancellation
        } catch is CancellationError {}
        guard await !client.isRunning else { throw Failure.stop }

        try Data().write(to: data.appendingPathComponent("ready"))
        let port = try await client.start()
        let running = await client.isRunning
        await client.stop()
        guard port == 51811, running else { throw Failure.wrongPort }
        guard await !client.isRunning else { throw Failure.stop }
    }
}
