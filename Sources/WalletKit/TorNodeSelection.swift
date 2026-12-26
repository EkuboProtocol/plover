import CWalletTransport
import Foundation
import os

/// A node's public status is a hint for choosing a connection and displaying
/// progress. Only wallet2 processes blocks and establishes scan completion.
package enum TorNodeSelection {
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
        Array(Set(chain.onions).filter { $0 != skipping && Route.validOnion($0) }.shuffled().prefix(3))
    }

    package static func select(chain: Chain, candidates: [String],
                               checking: @Sendable (Int, Int) -> Void,
                               fetch: (String) async throws -> Data?) async throws -> (node: String, height: UInt64) {
        let catalog = Set(chain.onions)
        var seen = Set<String>()
        let eligible = candidates.filter {
            catalog.contains($0) && Route.validOnion($0) && seen.insert($0).inserted
        }.prefix(3)
        // Probe sequentially. Once one is usable, do not contact other nodes.
        for (index, node) in eligible.enumerated() {
            try Task.checkCancellation()
            checking(index + 1, eligible.count)
            let response = try await fetch(node)
            try Task.checkCancellation()
            guard let response, response.count <= 16_384,
                  let info = try? JSONDecoder().decode(Info.self, from: response),
                  info.status == "OK", info.nettype == chain.rawValue.lowercased(),
                  info.synchronized, info.offline != true, info.busy_syncing != true, info.untrusted != true,
                  info.height > 0, info.height >= chain.restoreHeight(on: Date()),
                  info.target_height <= info.height || info.target_height - info.height <= 2 else { continue }
            return (node, info.height)
        }
        throw EngineError.noTorNode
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
