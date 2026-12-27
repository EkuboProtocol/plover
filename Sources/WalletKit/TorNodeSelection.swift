import CWalletTransport
import Foundation
import os

/// A node's public status is a hint for choosing a connection and displaying
/// progress. Only wallet2 processes blocks and establishes scan completion.
package enum TorNodeSelection {
    private static let sampleLimit = 3

    private struct Info: Decodable {
        let status: String
        let nettype: String
        let height: UInt64
        let target_height: UInt64
        let synchronized: Bool
        let offline: Bool?
        let busy_syncing: Bool?
        let untrusted: Bool?
    }

    package static func candidates(_ chain: Chain, skipping: String?) -> [String] {
        // Do not keep network activity, node histories or timing profiles on disk.
        Array(Set(chain.onions).filter { $0 != skipping && Route.validOnion($0) }.shuffled().prefix(sampleLimit))
    }

    private struct Reply: Sendable {
        let node: String
        let height: UInt64?
        let elapsed: Duration
    }

    private struct Sample {
        let node: String
        var height: UInt64
        let first: Duration
        var repeatTime: Duration?
    }

    private static func validHeight(_ response: Data?, chain: Chain) -> UInt64? {
        guard let response, response.count <= 16_384,
              let info = try? JSONDecoder().decode(Info.self, from: response),
              info.status == "OK", info.nettype == chain.rawValue.lowercased(),
              info.synchronized, info.offline != true, info.busy_syncing != true, info.untrusted != true,
              (1...500_000_000).contains(info.height), info.height >= chain.restoreHeight(on: Date()),
              info.target_height <= info.height + 2 else { return nil }
        return info.height
    }

    private static func fastest(_ samples: [Sample]) -> Sample? {
        var choices = samples.sorted { $0.height < $1.height }
        if choices.count == 3 {
            // Prefer a pair that agrees to within two blocks over a lone
            // outlier. Agreement is a routing hint, never proof of the tip.
            let middle = choices[1].height
            let lowMatches = middle - choices[0].height <= 2
            let highMatches = choices[2].height - middle <= 2
            if lowMatches != highMatches { choices.remove(at: lowMatches ? 2 : 0) }
        }
        return choices.min { a, b in
            // The first request includes Tor circuit setup. A repeat request
            // better approximates the route's latency during a long scan.
            if let x = a.repeatTime, let y = b.repeatTime, x != y { return x < y }
            if (a.repeatTime == nil) != (b.repeatTime == nil) { return a.repeatTime != nil }
            return a.first < b.first
        }
    }

    package static func select(chain: Chain, candidates: [String],
                               fetch: @escaping @Sendable (String) async throws -> Data?)
        async throws -> (node: String, height: UInt64) {
        try Task.checkCancellation()
        let catalog = Set(chain.onions)
        var seen = Set<String>()
        let eligible = candidates.filter {
            catalog.contains($0) && Route.validOnion($0) && seen.insert($0).inserted
        }.prefix(sampleLimit)
        guard !eligible.isEmpty else { throw EngineError.noTorNode }
        let probe: @Sendable (String) async throws -> Reply = { node in
            try Task.checkCancellation()
            let start = ContinuousClock.now
            let data: Data?
            do { data = try await fetch(node) }
            catch is CancellationError { throw CancellationError() }
            catch { data = nil }
            let elapsed = start.duration(to: .now)
            try Task.checkCancellation()
            return Reply(node: node, height: validHeight(data, chain: chain), elapsed: elapsed)
        }

        let selection = try await withThrowingTaskGroup(of: Reply?.self) { group in
            // Both rounds share one deadline. Stop early once every node has
            // finished, or two seconds after the first usable status. A nil
            // event is a deadline, not a failed request.
            defer { group.cancelAll() }
            let limit = ContinuousClock.now + .seconds(10)
            var deadline = limit
            group.addTask { try await Task.sleep(until: limit, clock: .continuous); return nil }
            for node in eligible {
                try Task.checkCancellation()
                group.addTask { try await probe(node) }
            }
            var pending = eligible.count
            var samples = [String: Sample]()
            while pending > 0, let event = try await group.next(), let reply = event {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { break }
                pending -= 1
                let node = reply.node
                guard let height = reply.height else {
                    // An explicit failure on the repeat invalidates the first
                    // response. A repeat still pending at cutoff can fall back.
                    samples.removeValue(forKey: node)
                    continue
                }
                if samples[node] != nil {
                    samples[node]?.height = height
                    samples[node]?.repeatTime = reply.elapsed
                    continue
                }
                samples[node] = Sample(node: node, height: height, first: reply.elapsed)
                guard eligible.count > 1 else { break }
                if deadline == limit {
                    let cutoff = ContinuousClock.now + .seconds(2)
                    if cutoff < limit {
                        deadline = cutoff
                        group.addTask { try await Task.sleep(until: cutoff, clock: .continuous); return nil }
                    }
                }
                pending += 1
                group.addTask { try await probe(node) }
            }
            return fastest(Array(samples.values))
        }
        try Task.checkCancellation()
        guard let selection else { throw EngineError.noTorNode }
        return (selection.node, selection.height)
    }
}

/// The only outgoing socket permitted for this fixed public status request
/// connects to the current session's Tor listener on loopback.
package final class TorStatusRequest: @unchecked Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    // Accessed only by the synchronous libcurl callback on the worker thread.
    private var data = Data()
    private init() {}

    package static func fetch(node: String, proxy: UInt16) async throws -> Data? {
        guard proxy > 0, Route.validOnion(node) else { throw EngineError.route }
        let request = TorStatusRequest()
        let result: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let ok = wallet_node_info(proxy, node, 10, { opaque in
                        guard let opaque else { return true }
                        return Unmanaged<TorStatusRequest>.fromOpaque(opaque).takeUnretainedValue()
                            .cancelled.withLock { $0 }
                    }, { opaque, bytes, count in
                        guard let opaque, let bytes else { return false }
                        let probe = Unmanaged<TorStatusRequest>.fromOpaque(opaque).takeUnretainedValue()
                        guard count >= 0, count <= 16_384 - probe.data.count else { return false }
                        probe.data.append(bytes, count: count)
                        return true
                    }, Unmanaged.passUnretained(request).toOpaque())
                    continuation.resume(returning: ok ? request.data : nil)
                }
            }
        } onCancel: {
            request.cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return result
    }
}
