"""Exercise the real C transport against a loopback-only SOCKS5 fixture."""
from concurrent.futures import ThreadPoolExecutor
import ctypes as c
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import threading


def run_fixture(library):
    host = b"a" * 55 + b"d.onion"
    endpoint = host + b":18081"
    cancel_type = c.CFUNCTYPE(c.c_bool, c.c_void_p)
    receive_type = c.CFUNCTYPE(c.c_bool, c.c_void_p, c.c_void_p, c.c_size_t)
    probe = c.CDLL(library).wallet_node_info
    probe.argtypes = [c.c_uint16, c.c_char_p, c.c_long, cancel_type, receive_type, c.c_void_p]
    probe.restype = c.c_bool
    stop = threading.Event()
    cancelled = cancel_type(lambda _: stop.is_set())
    bodies = []

    @receive_type
    def receive(_, data, count):
        bodies.append(c.string_at(data, count))
        return True

    def serve(response):
        connection, _ = listener.accept()
        connection.settimeout(3)
        with connection, connection.makefile("rb") as stream:
            # SOCKS5 no-auth handshake and remote hostname resolution.
            assert stream.read(3) == b"\x05\x01\x00"
            connection.sendall(b"\x05\x00")
            assert stream.read(5) == b"\x05\x01\x00\x03" + bytes([len(host)])
            assert stream.read(len(host) + 2) == host + (18081).to_bytes(2, "big")
            connection.sendall(b"\x05\x00\x00\x01" + bytes(6))
            assert stream.readline() == b"POST /get_info HTTP/1.1\r\n"
            headers = [stream.readline().strip().lower() for _ in range(4)]
            assert sorted(headers) == sorted([b"host: " + endpoint, b"accept: */*",
                                               b"content-type: application/json", b"content-length: 2"])
            assert stream.read(4) == b"\r\n{}"
            if response is None:
                stop.set()
                assert stream.read(1) == b""  # Disconnect before the five-second probe timeout.
            else:
                connection.sendall(response)

    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as worker:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(3)
        port = listener.getsockname()[1]
        local = f"http://127.0.0.1:{port}"
        os.environ.update(NO_PROXY="*", no_proxy="*", http_proxy=local, ALL_PROXY=local)
        for bad in [None, b"127.0.0.1:80", b"0" + endpoint[1:], host + b":0",
                    host + b":080", host + b":65536", endpoint + b"/path", endpoint + b"\r\n"]:
            assert not probe(port, bad, 1, cancelled, receive, None)
        assert not probe(0, endpoint, 1, cancelled, receive, None)
        stop.set()
        assert not probe(port, endpoint, 1, cancelled, receive, None)
        stop.clear()
        assert not select.select([listener], [], [], 0)[0] and not bodies

        def check(response, expected=None):
            bodies.clear()
            fixture = worker.submit(serve, response)
            result = probe(port, endpoint, 5, cancelled, receive, None)
            fixture.result()
            assert result == (expected is not None)
            assert bodies == ([] if expected is None else [expected])
            assert not select.select([listener], [], [], 0)[0], "Unexpected second connection"

        ok = b"HTTP/1.1 200 OK\r\n"
        limit = b"x" * 16384
        check(ok + b"Set-Cookie: fixture=1\r\nContent-Length: 12\r\n\r\n" + b'{"height":1}', b'{"height":1}')
        check(ok + b"Content-Length: 16384\r\n\r\n" + limit, limit)
        check(ok + b"Content-Length: 16385\r\n\r\n" + limit + b"x")
        check(ok + b"Transfer-Encoding: chunked\r\n\r\n4000\r\n" + limit + b"\r\n1\r\nx\r\n0\r\n\r\n")
        check(ok + b"Content-Length: 3\r\n\r\n{}")
        check(b"HTTP/1.1 302 Found\r\nLocation: " + local.encode() + b"/redirect\r\nContent-Length: 2\r\n\r\n{}")
        check(None)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--fixture":
        run_fixture(sys.argv[2])
        sys.exit(0)
    root = Path(__file__).resolve().parents[1]
    source = root / "Sources/CWalletTransport"
    (root / ".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root / ".build", prefix="node-check-") as scratch:
        dylib = Path(scratch) / "probe.dylib"
        subprocess.run(["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-dynamiclib", "-I", source / "include",
                        source / "Transport.c", "-lcurl", "-o", dylib], check=True)
        profile = """(version 1)(allow default)(deny network*)
                     (allow network-bind (local ip "localhost:*"))
                     (allow network-inbound (local ip "localhost:*"))
                     (allow network-outbound (remote ip "localhost:*"))"""
        subprocess.run(["/usr/bin/sandbox-exec", "-p", profile, sys.executable, "-I", __file__, "--fixture", dylib],
                       check=True, timeout=30)
    print("OK   Onion probe protocol, proxy isolation, response limits and cancellation")
