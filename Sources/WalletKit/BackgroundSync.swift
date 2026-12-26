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
    /// Viewing permits provisional account balances and cached activity only.
    public func startBackgroundSync(allowViewing: Bool = false) async throws {
        try await transitionBackground(locking: true, allowViewing: allowViewing) {
            // wallet-rpc serves one request at a time. Bound the wait even
            // when a previous refresh is still occupying the transport queue.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.perform("start_background_sync", timeout: 3) }
                group.addTask {
                    try await Task.sleep(for: .seconds(3))
                    throw WalletRPCError.connection
                }
                defer { group.cancelAll() }
                try await group.next()
            }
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
