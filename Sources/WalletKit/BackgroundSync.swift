import Foundation

extension WalletRPC {
    /// Configure an open software wallet while its password is already available.
    /// Reuse the encrypted wallet cache, without creating a separate view wallet.
    public func setupBackgroundSync(name: String, directory: URL, password: String) async throws {
        guard Vault.validName(name), directory.isFileURL else { throw WalletRPCError.invalidName }
        guard !password.isEmpty, !password.contains("\0") else { throw WalletRPCError.invalidPassword }

        // wallet2 removes these files when changing sync mode. Leave any
        // existing background wallet untouched, including dangling symlinks.
        for suffix in [".background", ".background.keys", ".background.address.txt"] {
            var info = stat()
            let path = directory.appendingPathComponent(name + suffix).path
            guard lstat(path, &info) == -1, errno == ENOENT else { throw EngineError.files }
        }
        try await perform("setup_background_sync", [
            "background_sync_type": "reuse-wallet-password", "wallet_password": password
        ])
    }

    /// Success means wallet2 has forgotten the spend key. On failure, stop
    /// the backend, even if the request may still be finishing inside wallet2.
    public func startBackgroundSync(refreshing: Bool = false, watchWallet: String? = nil) async throws {
        if let watchWallet {
            guard Vault.validName(watchWallet) else { throw WalletRPCError.backgroundLocked }
        }
        try await transitionBackground(locking: true, watchWallet: watchWallet) {
            // The app has revoked all previous requests. An in-flight
            // foreground download can still hold wallet2's single RPC thread.
            // Bound the handoff, including time spent waiting in our queue.
            let deadline = refreshing ? 120 : 3
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        try await self.perform("start_background_sync", timeout: deadline)
                        guard watchWallet == nil else { throw WalletRPCError.backgroundLocked }
                    } catch WalletRPCError.server(-29) where watchWallet != nil {
                        // Monero confirmed this import already has no spend
                        // key. Restrict access to the same scanner operations.
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(deadline))
                    throw WalletRPCError.connection
                }
                defer { group.cancelAll() }
                try await group.next()
            }
        }
    }

    /// An imported view wallet has no stop_background_sync operation. Use
    /// Monero's own file password check in the existing daemon connection.
    public func resumeWatchWallet(name: String, password: String) async throws {
        guard !password.isEmpty, !password.contains("\0") else { throw WalletRPCError.server(-22) }
        try await transitionBackground(locking: false, watchWallet: name) {
            try await openWallet(name: name, password: password)
            // open_wallet reconstructs wallet2 with the launch arguments.
            // Restore any live node change before permitting another refresh.
            do { try await applySelectedNode() }
            catch { throw EngineError.engine }
        }
    }

    /// A wrong password leaves background scanning active. Any other failure
    /// requires a full backend shutdown. A normal reopen also merges the cache.
    public func stopBackgroundSync(password: String) async throws {
        guard !password.isEmpty, !password.contains("\0") else { throw WalletRPCError.server(-22) }
        try await transitionBackground(locking: false) {
            try await perform("stop_background_sync", ["wallet_password": password], timeout: 360)
        }
    }
}
