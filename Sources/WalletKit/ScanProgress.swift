import Foundation

/// Display estimates for a single scan. The selected node reports the head.
/// Never use these estimates to allow spending or decide when to stop scanning.
public struct ScanProgress: Sendable {
    private struct Sample: Sendable {
        let height: UInt64
        let time: TimeInterval
    }

    private static let stallInterval: TimeInterval = 45
    private var origin: UInt64 = 0
    private var latest: Sample?
    private var lastMovement: TimeInterval = 0
    private var advances = [Sample]()
    public private(set) var head: UInt64?

    public private(set) var isEstimate: Bool

    public init(estimatedHead: UInt64? = nil) {
        head = estimatedHead
        isEstimate = estimatedHead != nil
    }

    public mutating func discardEstimate() {
        if isEstimate { head = nil; isEstimate = false }
    }

    /// The first positive report supersedes the rough offline target.
    public mutating func observe(scanned: UInt64, head: UInt64?,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard now.isFinite, latest.map({ now >= $0.time }) ?? true else { return }
        let wasComplete = remaining == 0
        if let head, head > 0 {
            if isEstimate { advances.removeAll() } // header and block throughput differ
            self.head = head
            isEstimate = false
        } else if isEstimate, let target = self.head, scanned >= target {
            discardEstimate()
        }
        let sample = Sample(height: scanned, time: now)
        defer { latest = sample }
        guard let previous = latest else {
            origin = scanned
            lastMovement = now
            return
        }
        if scanned < previous.height || wasComplete {
            // A rollback can take the wallet below its original starting point.
            origin = min(origin, scanned)
            lastMovement = now
            advances.removeAll()
            return
        }
        if now - lastMovement >= Self.stallInterval { advances.removeAll() }
        advances.removeAll { now - $0.time > 60 }
        guard scanned > previous.height else { return }
        lastMovement = now
        // The first advance can skip years of headers to reach the restore
        // date. Use it as the rate baseline, never as measured throughput.
        if advances.count == 64 { advances.removeFirst() }
        advances.append(sample)
    }

    public var remaining: UInt64? {
        guard let head, let latest else { return nil }
        return head > latest.height ? head - latest.height : 0
    }

    public var fraction: Double? {
        guard let head, let latest else { return nil }
        guard latest.height < head else { return 1 }
        // Subtract before converting to preserve small differences at high heights.
        return min(Double(1).nextDown, Double(latest.height - origin) / Double(head - origin))
    }

    /// An unchanged local height can include time spent downloading a batch.
    public var secondsWithoutAdvance: TimeInterval? {
        guard let latest, remaining != 0 else { return nil }
        return max(latest.time, ProcessInfo.processInfo.systemUptime) - lastMovement
    }

    public var stalled: Bool {
        (secondsWithoutAdvance ?? 0) >= Self.stallInterval
    }

    /// Estimated seconds left. Avoid speculative or unrepresentable durations.
    public var eta: TimeInterval? {
        guard let remaining, remaining > 0, !stalled, let latest,
              let first = advances.first, latest.height > first.height else { return nil }
        let elapsed = latest.time - first.time
        guard elapsed >= 4 else { return nil }
        let seconds = Double(remaining) * elapsed / Double(latest.height - first.height)
        return seconds.isFinite && seconds < Double(Int.max) ? seconds : nil
    }
}
