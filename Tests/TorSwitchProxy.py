#!/usr/bin/python3 -I
"""Disposable SOCKS endpoint for TorSwitchTests. No forwarding or DNS."""
from pathlib import Path
import re
import socket
import sys


def handle(connection):
    connection.settimeout(3)
    with connection.makefile("rb") as stream:
        version = stream.read(1)
        if version == b"\x05":
            # Both libcurl and Monero can use SOCKS5 with domain addresses.
            methods = stream.read(int.from_bytes(stream.read(1), "big"))
            assert b"\x00" in methods
            connection.sendall(b"\x05\x00")
            assert stream.read(5) == b"\x05\x01\x00\x03\x3e"
            host, port = stream.read(62), stream.read(2)
            accept = b"\x05\x00\x00\x01" + bytes(6)
        else:
            # Monero also supports SOCKS4a with a null-terminated domain.
            assert version == b"\x04" and stream.read(1) == b"\x01"
            port = stream.read(2)
            assert stream.read(5) == b"\x00\x00\x00\x01\x00"
            host = stream.read(62)
            assert stream.read(1) == b"\x00"
            accept = b"\x00\x5a" + bytes(6)
        assert re.fullmatch(rb"[a-z2-7]{56}\.onion", host)
        if not Path("probing").exists():
            # Capture only the destination of a disposable wallet's request.
            # Drop the connection before wallet data can be sent.
            with Path("attempts").open("a") as log:
                print(host.decode() + ":" + str(int.from_bytes(port, "big")), file=log)
            return
        connection.sendall(accept)
        assert stream.readline(1024) == b"POST /get_info HTTP/1.1\r\n"
        for _ in range(16):
            if stream.readline(1024) == b"\r\n":
                break
        assert stream.read(2) == b"{}"
        info = b'{"status":"OK","nettype":"stagenet","height":5000000,"target_height":0,"synchronized":true}'
        connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: " + str(len(info)).encode() + b"\r\n\r\n" + info)


if __name__ == "__main__":
    assert "--ClientOnly" in sys.argv and "--SocksPort" in sys.argv
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(30)
        print("[notice] Opened Socks listener connection (ready) on 127.0.0.1:" + str(listener.getsockname()[1]))
        print("[notice] Bootstrapped 100% (done): Done", flush=True)
        while True:
            connection, _ = listener.accept()
            with connection:
                handle(connection)
