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
            let selected = try await TorNodeSelection.select(chain: chain, candidates: [node]) { _ in answer }
            try require(selected.node == node && selected.height == height(chain), "Wrong network or height")
        }

        let nodes = Chain.main.onions
        try require(nodes.count >= 4, "Need four catalog nodes to test the probe limit")
        let unknown = String(repeating: "a", count: 56) + ".onion:18081"
        let candidates = ["127.0.0.1:18081", "example.invalid:18081", unknown, Chain.stage.preferredOnion,
                          nodes[0], nodes[0], nodes[1], nodes[2], nodes[3]]
        let good = try response(.main, ["target_height": height(.main) + 2])
        try await race(candidates, good)
        try await checkCancellation(candidates, good)

        let visited = OSAllocatedUnfairLock(initialState: [String]())
        do {
            _ = try await TorNodeSelection.select(chain: .main, candidates: candidates) { node in
                visited.withLock { $0.append(node) }
                return node == nodes[3] ? good : nil
            }
            throw CheckFailure(errorDescription: "Probe limit exceeded")
        } catch EngineError.noTorNode { }
        try require(visited.withLock { $0.sorted() } == nodes.prefix(3).sorted(),
                    "Exhaustion did not stop at three distinct nodes")

        let badFields: [[String: Any]] = [
            ["status": "BUSY"], ["nettype": "stagenet"], ["synchronized": false],
            ["offline": true], ["busy_syncing": true], ["untrusted": true],
            ["height": 0], ["height": 1], ["height": -1], ["height": 500_000_001],
            ["target_height": height(.main) + 3]
        ]
        var invalid = try badFields.map { try response(.main, $0) }
        invalid += [Data("{}".utf8), Data("malformed".utf8), good + Data(repeating: 32, count: 16_385 - good.count)]
        for answer in invalid {
            do {
                _ = try await TorNodeSelection.select(chain: .main, candidates: [nodes[0]]) { _ in answer }
                throw CheckFailure(errorDescription: "Accepted a malformed, oversized or unsuitable node reply")
            } catch EngineError.noTorNode { }
        }

        // One fast but inconsistent node must not displace two agreeing tips.
        for odd in [height(.main) - 8, height(.main) + 8] {
            let outlier = try response(.main, ["height": odd])
            let chosen = try await TorNodeSelection.select(chain: .main, candidates: candidates) { node in
                if node == nodes[0] { return outlier }
                try await Task.sleep(for: .milliseconds(30))
                return good
            }
            try require(chosen.height == height(.main), "Chose an isolated height over two agreeing nodes")
        }

        // A failed connection affects one candidate only. A repeat must
        // pass the same validation as the first status.
        let once = OSAllocatedUnfairLock(initialState: true)
        let chosen = try await TorNodeSelection.select(chain: .main, candidates: candidates) { node in
            if node == nodes[0] { throw EngineError.unavailable }
            if node == nodes[1] {
                let first = once.withLock { value in defer { value = false }; return value }
                return first ? good : Data("{}".utf8)
            }
            try await Task.sleep(for: .milliseconds(25))
            return good
        }
        try require(chosen.node == nodes[2], "Selected invalid repeat or failed to tolerate a down node")
    }

    private struct Visits: Sendable {
        var attempts = [String: Int]()
        var overlapping = false
        var cancelled = false
    }

    private static func race(_ candidates: [String], _ good: Data) async throws {
        let nodes = Chain.main.onions
        let visits = OSAllocatedUnfairLock(initialState: Visits())
        let updated = try response(.main, ["height": height(.main) + 1])
        let start = ContinuousClock.now
        let selected = try await TorNodeSelection.select(chain: .main, candidates: candidates) { node in
            let attempt = visits.withLock { state in
                state.attempts[node, default: 0] += 1
                return state.attempts[node]!
            }
            if node == nodes[0] {
                if attempt == 1 {
                    // Hold the first candidate until all three have started.
                    while visits.withLock({ $0.attempts.count < 3 }) && ContinuousClock.now < start + .seconds(1) {
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    visits.withLock { $0.overlapping = $0.attempts.count == 3 }
                } else {
                    try await Task.sleep(for: .milliseconds(200))
                }
                return good
            }
            if node == nodes[1] {
                // Let the first node win the initial round. The second node
                // must still win on the faster repeat and use its latest tip.
                if attempt == 1 {
                    while visits.withLock({ $0.attempts[nodes[0]] != 2 }) && ContinuousClock.now < start + .seconds(1) {
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    return good
                }
                return updated
            }
            defer { visits.withLock { $0.cancelled = Task.isCancelled } }
            try await Task.sleep(for: .seconds(30))
            return nil
        }
        let state = visits.withLock { $0 }
        try require(state.overlapping && state.attempts == [nodes[0]: 2, nodes[1]: 2, nodes[2]: 1],
                    "Probe set was serial, repeated a failure or exceeded the three-node cap")
        try require(selected.node == nodes[1] && selected.height == height(.main) + 1,
                    "First response beat faster repeat or stale height was used")
        try require(state.cancelled && start.duration(to: .now) < .seconds(6),
                    "A stalled node consumed the full connection timeout")
    }

    private static func checkCancellation(_ candidates: [String], _ good: Data) async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await TorNodeSelection.select(chain: .main, candidates: candidates) { _ in
                    attempts.withLock { $0 += 1 }
                    return good
                }
                throw CheckFailure(errorDescription: "Cancelled selection returned a result")
            } catch is CancellationError {}
        }.value
        try require(attempts.withLock { $0 } == 0, "Probed after cancellation")

        let pending = Task {
            try await TorNodeSelection.select(chain: .main, candidates: candidates) { _ in
                attempts.withLock { $0 += 1 }
                defer { attempts.withLock { $0 -= 1 } }
                try await Task.sleep(for: .seconds(30))
                return good
            }
        }
        let until = ContinuousClock.now + .seconds(2)
        while attempts.withLock({ $0 < 3 }) && ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(2))
        }
        let started = attempts.withLock { $0 }
        pending.cancel()
        do {
            _ = try await pending.value
            throw CheckFailure(errorDescription: "Cancellation accepted an in-flight result")
        } catch is CancellationError {}
        try require(started == 3 && attempts.withLock { $0 } == 0, "An in-flight probe survived cancellation")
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
