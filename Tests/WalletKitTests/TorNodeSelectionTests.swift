import Foundation
import WalletKit
import os

/// All responses are injected. These checks never launch Tor or contact a node.
enum TorNodeSelectionTests {
    static func run() async throws {
        try require(Route.automaticTor.usesTor && Route.tor(Chain.main.preferredOnion).usesTor,
                    "Automatic and manually selected onions must both use Tor")
        try require(!Route.offline.usesTor && !Route.local(18081).usesTor, "Offline or loopback classified as Tor")

        for chain in Chain.allCases {
            let catalog = Set(chain.onions)
            for excluded in [nil, chain.preferredOnion] {
                let choices = TorNodeSelection.candidates(chain, skipping: excluded)
                let eligible = catalog.filter { $0 != excluded }
                try require(choices.count == min(3, eligible.count) && Set(choices).count == choices.count
                            && Set(choices).isSubset(of: eligible), "Catalog selection, exclusion or duplicate")
            }
            let node = chain.preferredOnion
            let answer = try response(chain)
            let selected = try await TorNodeSelection.select(chain: chain, candidates: [node],
                checking: { _, _ in }, fetch: { _ in answer })
            try require(selected.node == node && selected.height == height(chain), "Wrong network or height")
        }

        let nodes = Chain.main.onions
        try require(nodes.count >= 4, "Need four catalog nodes to test the probe limit")
        let unknown = String(repeating: "a", count: 56) + ".onion:18081"
        let candidates = ["127.0.0.1:18081", "example.invalid:18081", unknown, Chain.stage.preferredOnion,
                          nodes[0], nodes[0], nodes[1], nodes[2], nodes[3]]
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        var visited = [String]()
        let good = try response(.main, ["target_height": height(.main) + 2])
        let selected = try await TorNodeSelection.select(chain: .main, candidates: candidates,
            checking: { index, total in calls.withLock { $0.append("\(index)/\(total)") } },
            fetch: { node in
                visited.append(node)
                return node == nodes[0] ? nil : good
            })
        try require(selected.node == nodes[1] && visited == Array(nodes.prefix(2)),
                    "Contacted a non-catalog or duplicate node, or continued after success")
        try require(calls.withLock { $0 } == ["1/3", "2/3"], "Incorrect probe progress")

        visited.removeAll()
        do {
            _ = try await TorNodeSelection.select(chain: .main, candidates: candidates,
                checking: { _, _ in }, fetch: { node in
                    visited.append(node)
                    return node == nodes[3] ? good : nil
                })
            throw CheckFailure(errorDescription: "Probe limit exceeded")
        } catch EngineError.noTorNode { }
        try require(visited == Array(nodes.prefix(3)), "Exhaustion did not stop at three distinct nodes")

        let badFields: [[String: Any]] = [
            ["status": "BUSY"], ["nettype": "stagenet"], ["synchronized": false],
            ["offline": true], ["busy_syncing": true], ["untrusted": true],
            ["height": 0], ["height": 1], ["height": -1], ["target_height": height(.main) + 3]
        ]
        var invalid = try badFields.map { try response(.main, $0) }
        invalid += [Data("{}".utf8), Data("malformed".utf8), good + Data(repeating: 32, count: 16_385 - good.count)]
        for answer in invalid {
            do {
                _ = try await TorNodeSelection.select(chain: .main, candidates: [nodes[0]],
                    checking: { _, _ in }, fetch: { _ in answer })
                throw CheckFailure(errorDescription: "Accepted a malformed, oversized or unsuitable node reply")
            } catch EngineError.noTorNode { }
        }

        // Cancel the child itself to exercise both checkpoints without timers or scheduling races.
        for beforeFetch in [true, false] {
            try await Task {
                var attempts = 0
                if beforeFetch { withUnsafeCurrentTask { $0?.cancel() } }
                do {
                    _ = try await TorNodeSelection.select(chain: .main, candidates: nodes, checking: { _, _ in },
                        fetch: { _ in
                            attempts += 1
                            withUnsafeCurrentTask { $0?.cancel() }
                            return good
                        })
                    throw CheckFailure(errorDescription: "Cancelled probe selected a node")
                } catch is CancellationError { }
                try require(attempts == (beforeFetch ? 0 : 1), "Additional probes after cancellation")
            }.value
        }
    }

    private static func height(_ chain: Chain) -> UInt64 {
        chain.restoreHeight(on: .distantFuture) + 10
    }

    private static func response(_ chain: Chain, _ overrides: [String: Any] = [:]) throws -> Data {
        var info: [String: Any] = [
            "status": "OK", "nettype": chain.rawValue.lowercased(), "height": height(chain),
            "target_height": 0, "synchronized": true
        ]
        info.merge(overrides) { _, new in new }
        return try JSONSerialization.data(withJSONObject: info)
    }
}
