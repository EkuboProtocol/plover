import Foundation
import os

/// Runs one private Tor client for the lifetime of an unlocked session.
/// The app reuses its Tor data directory so Tor can retain its entry guards.
public actor TorService {
    public enum Failure: LocalizedError {
        case busy, directory, launch, disconnected, timedOut

        public var errorDescription: String? {
            switch self {
            case .busy: return "Tor is already starting or stopping."
            case .directory: return "Could not secure the Tor data folder."
            case .launch: return "Could not launch the bundled Tor client."
            case .disconnected: return "Tor stopped before connecting."
            case .timedOut: return "Tor could not connect in time. Check your connection and retry."
            }
        }
    }

    private let executable: URL
    private let dataDirectory: URL
    private var child: Process?
    private var shutdown: Task<Void, Never>?

    public init(executable: URL, dataDirectory: URL) {
        self.executable = executable
        self.dataDirectory = dataDirectory
    }

    public var isRunning: Bool { child?.isRunning == true && shutdown == nil }

    /// The port is assigned by the OS to the bundled client itself. Never
    /// adopt a preexisting SOCKS service on a known or guessed port.
    public func start(progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> UInt16 {
        try Task.checkCancellation()
        guard !isRunning, shutdown == nil else { throw Failure.busy }
        try prepareDirectory()

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = dataDirectory
        process.environment = ["HOME": dataDirectory.path, "LC_ALL": "C"]
        process.arguments = Self.arguments(directory: dataDirectory)
        // Read both configuration files from an empty stdin. Never inherit
        // a system torrc, user proxies, controller, exit policy or log target.
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let status = OSAllocatedUnfairLock(initialState: TorBootstrap())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            status.withLock { $0.consume(chunk) }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw Failure.launch
        }
        child = process
        let deadline = ContinuousClock.now + .seconds(120)
        var lastProgress = -1
        do {
            while .now < deadline {
                try Task.checkCancellation()
                guard child === process, isRunning else { throw Failure.disconnected }
                let (percent, port) = status.withLock { ($0.percent, $0.port) }
                if percent != lastProgress {
                    progress(percent)
                    lastProgress = percent
                }
                if percent == 100, let port { return port }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.timedOut
        } catch {
            if child === process { await stop() }
            throw error
        }
    }

    public func stop() async {
        if let shutdown { return await shutdown.value }
        guard let process = child else { return }
        child = nil
        // Cleanup must also complete if the calling task was cancelled.
        let task = Task.detached {
            guard process.isRunning else { return }
            process.terminate()
            for _ in 0..<40 {
                if !process.isRunning { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            for _ in 0..<20 {
                if !process.isRunning { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        shutdown = task
        await task.value
        shutdown = nil
    }

    deinit {
        if let child, child.isRunning { child.terminate() }
    }

    private func prepareDirectory() throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let attributes = try manager.attributesOfItem(atPath: dataDirectory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700
            else { throw Failure.directory }
        } catch {
            throw Failure.directory
        }
    }

    static func arguments(directory: URL) -> [String] {
        [
            "--defaults-torrc", "-", "-f", "-",
            "--ClientOnly", "1", "--DataDirectory", directory.path,
            "--SocksPort", "127.0.0.1:auto OnionTrafficOnly IsolateDestAddr IsolateDestPort IsolateSOCKSAuth",
            "--SafeSocks", "1", "--SafeLogging", "1", "--Log", "notice stdout",
            "--AvoidDiskWrites", "1",
            "--__OwningControllerProcess", String(getpid())
        ]
    }
}

/// Retain only the numeric bootstrap state and at most one partial notice.
/// Keep draining the pipe after bootstrap so Tor never blocks on a log write.
struct TorBootstrap {
    private var partial = Data()
    private(set) var port: UInt16?
    private(set) var percent = 0

    mutating func consume(_ chunk: Data) {
        guard percent != 100 || port == nil else { return }
        partial.append(chunk)
        while let end = partial.firstIndex(of: 10) {
            let line = String(decoding: partial[..<end], as: UTF8.self)
            partial.removeSubrange(...end)
            if let range = line.range(of: "[notice] Opened Socks listener connection (ready) on 127.0.0.1:"),
               let value = UInt16(line[range.upperBound...]), value > 0 {
                port = value
            } else if let range = line.range(of: "[notice] Bootstrapped "),
                      let end = line[range.upperBound...].firstIndex(of: "%"),
                      let value = Int(line[range.upperBound..<end]), value > percent, value <= 100 {
                percent = value
            }
        }
        if partial.count > 4096 || (percent == 100 && port != nil) { partial.removeAll() }
    }
}
