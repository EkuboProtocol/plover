import Foundation

enum PaymentApproval: String {
    case always, recentMac, recentUnlock
}

/// Only for explicit, reviewed payment actions. No password or LAContext is
/// stored. Capture the time of user interaction, not the end of a slow sync.
struct PaymentAuthorization {
    private var unlock: (session: UUID, policy: PaymentApproval, time: ContinuousClock.Instant)?

    mutating func clear() { unlock = nil }

    mutating func record(session: UUID, policy: PaymentApproval, usedKeychain: Bool,
                         authenticatedAt: ContinuousClock.Instant) {
        clear()
        guard policy == .recentUnlock || (policy == .recentMac && usedKeychain) else { return }
        unlock = (session, policy, authenticatedAt)
    }

    mutating func consume(for session: UUID, policy: PaymentApproval, at now: ContinuousClock.Instant = .now) -> Bool {
        defer { clear() }
        guard let unlock, session == unlock.session, policy == unlock.policy else { return false }
        let age = unlock.time.duration(to: now)
        return age >= .zero && age < .seconds(120)
    }
}
