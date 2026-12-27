import Foundation

/// One activity for the whole catch-up, independent of window and lock state.
/// .userInitiated suppresses App Nap and idle system sleep while allowing the
/// display to sleep. The reason appears in system diagnostics, so keep it generic.
@MainActor final class ScanActivity {
    private var token: NSObjectProtocol?
    var isActive: Bool { token != nil }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        if active {
            token = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
                                                          reason: "Completing sync")
        } else if let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }

    deinit {
        if let token { ProcessInfo.processInfo.endActivity(token) }
    }
}
