import Darwin
import Foundation
import WalletKit

/// Exercise the production sandbox with two short-lived listeners owned by
/// this test. Both endpoints are numeric IPv4 loopback, with DNS disabled.
enum PolicyTests {
    static func run() async throws {
        let first = try Listener()
        let second = try Listener()
        let rpc = try Listener()
        let offline = Backend.profile(port: rpc.port, outgoing: nil)
        let routeA = Backend.profile(port: rpc.port, outgoing: first.port)
        let routeB = Backend.profile(port: rpc.port, outgoing: second.port)

        // Each listener must succeed when selected, but be unreachable when
        // the other is selected. A dead listener cannot fake this result.
        try first.check(profile: routeA, allowed: true)
        try second.check(profile: routeA, allowed: false)
        try second.check(profile: routeB, allowed: true)
        try first.check(profile: routeB, allowed: false)

        // An invalid sandbox profile also causes a nonzero exit. Verify
        // offline mode can launch a child before testing its denials.
        let control = Process()
        control.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        control.arguments = ["-p", offline, "/usr/bin/true"]
        try control.run()
        try waitForTestProcess(control)
        try require(control.terminationStatus == 0, "Offline sandbox profile did not load")
        try first.check(profile: offline, allowed: false)
        try second.check(profile: offline, allowed: false)
        // The inbound RPC permission must not also authorize outbound calls.
        try rpc.check(profile: offline, allowed: false)
    }

    private final class Listener {
        let descriptor: Int32
        let port: UInt16

        init() throws {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            try require(fd >= 0, "Cannot create loopback socket")
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            var size = socklen_t(address.sin_len)
            let ready = withUnsafeMutablePointer(to: &address) { storage in
                storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                    fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 &&
                        bind(fd, pointer, size) == 0 && listen(fd, 4) == 0 &&
                        getsockname(fd, pointer, &size) == 0
                }
            }
            if !ready { close(fd) }
            try require(ready, "Cannot listen on loopback")
            descriptor = fd
            port = UInt16(bigEndian: address.sin_port)
        }

        deinit { close(descriptor) }

        func check(profile: String, allowed: Bool) throws {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-p", profile, "/usr/bin/nc",
                               "-4", "-n", "-G", "1", "-w", "1", "-z", "127.0.0.1", String(port)]
            child.environment = ["LC_ALL": "C"]
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            try waitForTestProcess(child)
            try require(child.terminationReason == .exit, "Policy check terminated abnormally")

            // Check the receiving side as well as the client's exit status.
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let count = poll(&event, 1, 0)
            if allowed {
                try require(child.terminationStatus == 0 && count == 1 && event.revents == POLLIN,
                            "Sandbox blocked its selected loopback route")
                let connection = accept(descriptor, nil, nil)
                try require(connection >= 0, "Loopback client did not connect")
                close(connection)
            } else {
                try require(child.terminationStatus == 1 && count == 0,
                            "Sandbox did not deny the unselected loopback route")
            }
        }
    }
}
