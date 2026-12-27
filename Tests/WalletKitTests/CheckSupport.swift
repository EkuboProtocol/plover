import Foundation

struct CheckFailure: LocalizedError {
    let errorDescription: String?
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(errorDescription: message) }
}

// Avoid an unbounded Foundation run-loop wait even after a child exits.
func waitForTestProcess(_ process: Process, timeout: Duration = .seconds(5)) throws {
    let deadline = ContinuousClock.now + timeout
    while process.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    guard process.isRunning else { return }
    let name = process.executableURL?.lastPathComponent ?? "child process"
    kill(process.processIdentifier, SIGKILL)
    let limit = ContinuousClock.now + .seconds(2)
    while process.isRunning && ContinuousClock.now < limit { Thread.sleep(forTimeInterval: 0.01) }
    try require(!process.isRunning, "Could not stop \(name) after timeout.")
    throw CheckFailure(errorDescription: "Timed out waiting for \(name) to exit.")
}
