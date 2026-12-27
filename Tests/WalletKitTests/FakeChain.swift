import Foundation

/// Offline, sandboxed monerod for disposable integration tests only.
final class FakeChain {
    let port = UInt16.random(in: 49152...65535)
    let directory: URL
    private let server = Process()

    init(directory: URL) { self.directory = directory }

    func launch(binary: URL) throws {
        try require(FileManager.default.isExecutableFile(atPath: binary.path),
                    "Run scripts/prepare-monero.sh --test-daemon first.")
        let profile = """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-bind (local ip "localhost:\(port)"))
        (allow network-inbound (local ip "localhost:\(port)"))
        """
        server.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        server.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        server.currentDirectoryURL = directory
        server.arguments = [
            "-p", profile, binary.path, "--regtest", "--offline", "--fixed-difficulty", "1",
            "--disable-dns-checkpoints", "--check-updates", "disabled", "--no-zmq",
            "--max-concurrency", "2", "--data-dir", directory.path, "--non-interactive",
            "--rpc-bind-ip", "127.0.0.1", "--rpc-bind-port", String(port), "--rpc-ssl", "disabled",
            "--log-file", "/dev/null"
        ]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
    }

    func stop() throws {
        if server.isRunning { server.terminate() }
        try waitForTestProcess(server, timeout: .seconds(10))
    }

    // Hold this test's local node still long enough to check power management.
    // Always let it run again, including on cancellation and assertion failures.
    @MainActor func whilePaused(_ body: @MainActor () async throws -> Void) async throws {
        try require(server.isRunning && server.suspend(), "Could not pause the isolated node.")
        defer { _ = server.resume() }
        try await body()
    }

    private func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try require(server.isRunning, "The isolated node stopped.")
        let rpc = Process()
        rpc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        rpc.environment = ["HOME": directory.path]
        rpc.arguments = ["-qfsS", "--noproxy", "*", "--max-time", "60", "--connect-timeout", "1",
                         "-H", "Content-Type: application/json", "--data-binary", "@-",
                         "http://127.0.0.1:\(port)/json_rpc"]
        let input = Pipe(), output = Pipe()
        rpc.standardInput = input
        rpc.standardOutput = output
        rpc.standardError = FileHandle.nullDevice
        let body = try JSONSerialization.data(withJSONObject:
            ["jsonrpc": "2.0", "id": "regtest", "method": method, "params": params])
        try rpc.run()
        try input.fileHandleForWriting.write(contentsOf: body)
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        try waitForTestProcess(rpc)
        guard rpc.terminationStatus == 0,
              let json = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              let result = json["result"] as? [String: Any],
              result["status"] as? String == "OK" else {
            throw CheckFailure(errorDescription: "Regtest RPC failed for \(method).")
        }
        return result
    }

    func waitUntilReady() async throws {
        for _ in 0..<100 {
            try require(server.isRunning, "The isolated node failed to launch.")
            if let info = try? call("get_info") {
                try require(info["height"] as? Int == 1 && info["difficulty"] as? Int == 1,
                            "Regtest must start with a fresh chain at difficulty one.")
                try checkPool(0)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CheckFailure(errorDescription: "Regtest did not become ready.")
    }

    func checkPool(_ size: Int) throws {
        let info = try call("get_info")
        try require(info["offline"] as? Bool == true && info["nettype"] as? String == "fakechain" &&
                    info["outgoing_connections_count"] as? Int == 0 &&
                    info["incoming_connections_count"] as? Int == 0,
                    "Refusing to use a networked or non-regtest daemon.")
        try require(info["tx_pool_size"] as? Int == size, "Unexpected simulated transaction pool size.")
    }

    func generate(_ count: Int, to address: String) throws {
        let result = try call("generateblocks", ["amount_of_blocks": count, "wallet_address": address])
        try require((result["blocks"] as? [String])?.count == count, "Incomplete regtest generation.")
    }

    func prepareRuntime(from runtime: URL) throws {
        let files = FileManager.default
        // Fakechain starts the latest fork at block 1. As in Monero's own
        // functional tests, allow this fork schedule only in the isolated
        // test fixture. No such option exists in the production backend.
        try files.createSymbolicLink(at: directory.appendingPathComponent("guardian"),
                                     withDestinationURL: runtime.appendingPathComponent("guardian"))
        try files.createSymbolicLink(at: directory.appendingPathComponent("engine"),
                                     withDestinationURL: runtime.appendingPathComponent("monero-wallet-rpc"))
        let wrapper = directory.appendingPathComponent("monero-wallet-rpc")
        try """
        #!/bin/sh
        exec "${0%/*}/engine" --allow-mismatched-daemon-version "$@"
        """.write(to: wrapper, atomically: false, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    }
}
