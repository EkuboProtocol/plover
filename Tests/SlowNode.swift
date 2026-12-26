import Darwin
import Foundation

/// A loopback-only daemon that stalls a wallet RPC refresh. After release,
/// closing each connection without a response makes even retries fail promptly.
final class SlowNode: @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var received = false
        var released = false
        var stopped = false

        func waitForRequest(on client: Int32) {
            // A TCP connect alone is not evidence that a refresh is in flight.
            // Read only a bounded request line and never record the payload.
            var line = [UInt8]()
            var byte: UInt8 = 0
            while line.count < 1024, readable(client) {
                guard recv(client, &byte, 1, MSG_DONTWAIT) == 1 else { return }
                line.append(byte)
                if byte == 10 {
                    let request = String(decoding: line, as: UTF8.self)
                    guard request.hasPrefix("POST /") || request.hasPrefix("GET /"),
                          request.hasSuffix(" HTTP/1.1\r\n") || request.hasSuffix(" HTTP/1.0\r\n") else { return }
                    condition.withLock {
                        received = true
                        while !released && !stopped { condition.wait() }
                    }
                    return
                }
            }
        }

        // Bound shutdown even if the listener is idle or a request is partial.
        func readable(_ fd: Int32, listener: Bool = false) -> Bool {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while condition.withLock({ !stopped && (listener || !released) }) {
                let count = poll(&event, 1, 50)
                if count > 0 { return event.revents & Int16(POLLIN) != 0 }
                if count < 0 && errno != EINTR { return false }
            }
            return false
        }
    }

    private let state = State()
    private let worker = DispatchGroup()
    let port: UInt16
    var received: Bool { state.condition.withLock { state.received } }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(address.sin_len)
        let listening = withUnsafeMutablePointer(to: &address) { storage in
            storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
                    bind(fd, pointer, size) == 0 && listen(fd, 8) == 0 &&
                    getsockname(fd, pointer, &size) == 0
            }
        }
        guard listening else {
            let reason = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(reason)
        }
        port = UInt16(bigEndian: address.sin_port)
        DispatchQueue(label: "SlowNode").async(group: worker) { [state] in
            defer { close(fd) }
            while state.readable(fd, listener: true) {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { continue }
                defer { close(client) }
                guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0 else { continue }
                state.waitForRequest(on: client)
            }
        }
    }

    func release() {
        state.condition.withLock {
            state.released = true
            state.condition.broadcast()
        }
    }

    func stop() {
        state.condition.withLock {
            state.stopped = true
            state.condition.broadcast()
        }
        worker.wait()
    }

    deinit { stop() }
}
