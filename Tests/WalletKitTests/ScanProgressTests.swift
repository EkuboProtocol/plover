import Foundation
import WalletKit

enum ScanProgressTests {
    static func run() throws {
        // Whole-second fixtures keep time deltas exact when a short-lived
        // runner crosses a floating-point precision boundary during the test.
        let now = ProcessInfo.processInfo.systemUptime.rounded(.down)
        var provisional = ScanProgress(estimatedHead: 110)
        provisional.observe(scanned: 30, head: nil)
        try require(provisional.isEstimate && provisional.remaining == 80, "Display preliminary header estimate")
        provisional.observe(scanned: 31, head: 100)
        try require(!provisional.isEstimate && provisional.remaining == 69, "Replace estimate with actual node head")
        provisional = ScanProgress(estimatedHead: 110)
        provisional.observe(scanned: 111, head: nil)
        try require(provisional.head == nil && provisional.fraction == nil, "Estimate falsely implied completion")
        for chain in Chain.allCases {
            try require(chain.estimatedHead(on: Date(timeIntervalSince1970: 0)) == nil &&
                        chain.estimatedHead(on: .distantFuture) == nil, "Implausible clock accepted")
        }
        var scan = ScanProgress()
        try require(scan.head == nil && scan.fraction == nil && scan.eta == nil && !scan.stalled,
                    "Idle scan must not show estimates")
        scan.observe(scanned: 100, head: 0, now: now - 12)
        try require(scan.remaining == nil && scan.fraction == nil, "Unknown chain height")
        scan.observe(scanned: 1_000_100, head: 1_000_200, now: now - 10)
        try require(scan.eta == nil && scan.remaining == 100, "Fast-forward skewed scan rate")
        scan.observe(scanned: 1_000_120, head: nil, now: now - 8)
        try require(scan.head == 1_000_200 && scan.eta == nil, "Warm-up or intermittent head polling")
        scan.observe(scanned: 1_000_150, head: nil, now: now - 5)
        try require(scan.eta == 5 && scan.fraction == 1_000_050.0 / 1_000_100.0, "Session rate and fraction")
        scan.observe(scanned: 1_000_150, head: 1_000_250, now: now)
        try require(scan.eta == 20 && scan.remaining == 100, "Moving head and flat scan height")
        scan.observe(scanned: 1, head: 1, now: now - 20)
        scan.observe(scanned: 1, head: 1, now: .nan)
        try require(scan.remaining == 100, "Out-of-order or invalid timestamp")
        scan.observe(scanned: 120, head: 200, now: now + 1)
        try require(scan.eta == nil && scan.fraction == 0.2, "Rollback retained a stale rate")
        scan.observe(scanned: 80, head: 200, now: now + 2)
        try require(scan.fraction == 0, "Rollback below session origin")
        scan.observe(scanned: 80, head: 70, now: now + 3)
        try require(scan.fraction == 1 && scan.remaining == 0 && !scan.stalled, "Head behind wallet")

        scan = ScanProgress()
        scan.observe(scanned: 1, head: 200, now: now - 70)
        scan.observe(scanned: 10, head: nil, now: now - 60)
        scan.observe(scanned: 20, head: nil, now: now - 50)
        try require(scan.stalled && scan.eta == nil && (scan.secondsWithoutAdvance ?? 0) >= 50,
                    "Stale throughput without a subsequent poll")
        scan.observe(scanned: 20, head: 220, now: now - 4)
        try require(scan.stalled, "A moving target masked a stalled wallet")
        scan.observe(scanned: 40, head: nil, now: now - 3)
        try require(!scan.stalled && scan.eta == nil, "Restart reused pre-stall rates")
        scan.observe(scanned: 50, head: nil, now: now + 7)
        try require(scan.eta == 170, "Restart failed to re-estimate")
        scan.observe(scanned: 450, head: 500, now: now + 37)
        scan.observe(scanned: 480, head: nil, now: now + 67)
        scan.observe(scanned: 490, head: nil, now: now + 87)
        try require(scan.eta == 12.5, "Old throughput remained in the rolling window")

        scan = ScanProgress()
        scan.observe(scanned: .max - 2, head: .max, now: now)
        scan.observe(scanned: .max - 1, head: nil, now: now)
        try require(scan.fraction == 0.5 && scan.remaining == 1 && scan.eta == nil, "Large heights or zero interval")
        scan.observe(scanned: .max, head: 1, now: now + 2)
        try require(scan.fraction == 1 && scan.remaining == 0 && scan.eta == nil, "Maximum scan height")
        scan = ScanProgress()
        scan.observe(scanned: 0, head: .max, now: now)
        scan.observe(scanned: 1, head: nil, now: now + 1)
        scan.observe(scanned: 2, head: nil, now: now + 11)
        try require(scan.eta == nil, "Unsafe duration from implausible node height")
    }
}
