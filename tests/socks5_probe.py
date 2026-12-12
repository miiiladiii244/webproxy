#!/usr/bin/env python3
"""Minimal SOCKS5 client for the end-to-end tests in tests/e2e.sh.

Commands (all exit 0 on the expected behaviour, 1 otherwise):
  idle-closed PORT MIN MAX
      Connect without sending anything; the proxy must close the connection
      between MIN and MAX seconds later (handshake deadline).
  auth-survives PORT USER PASS HOST HPORT DELAY
      Authenticate and CONNECT, wait DELAY seconds, then send an HTTP request;
      it must succeed (the deadline must not cut authenticated tunnels).
  cap PORT USER PASS HOST HPORT LIMIT
      Hold LIMIT idle connections; one more proxied request must fail.
      After releasing them, a proxied request must succeed again.
  host-header-blocked PORT USER PASS HOST HPORT BLOCKED_HOST BLOCKED_PORT
      CONNECT to an allowed HOST, then send HTTP with Host: BLOCKED_HOST.
      Titanium routes plain HTTP by its Host header, so this must still fail.

Plain HTTP inside the tunnel is routed by its Host header, so requests send
Host: <ip>:<port> of the intended target.
"""
import socket
import sys
import time


def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise ConnectionError("connection closed by proxy")
        data += chunk
    return data


def socks5_connect(port, user, password, host, hport, timeout=10):
    sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    sock.sendall(b"\x05\x01\x02")
    if recv_exact(sock, 2) != b"\x05\x02":
        raise ConnectionError("username/password method not accepted")
    u, p = user.encode(), password.encode()
    sock.sendall(bytes([1, len(u)]) + u + bytes([len(p)]) + p)
    if recv_exact(sock, 2) != b"\x01\x00":
        raise ConnectionError("authentication failed")
    sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(host) + int(hport).to_bytes(2, "big"))
    reply = recv_exact(sock, 10)
    if reply[1] != 0:
        raise ConnectionError(f"CONNECT refused (REP={reply[1]})")
    return sock


def http_get_ok(sock, host_header):
    sock.sendall(f"GET / HTTP/1.0\r\nHost: {host_header}\r\n\r\n".encode())
    data = b""
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    return data.startswith(b"HTTP/1.") and b" 200 " in data.split(b"\r\n", 1)[0]


def proxied_get(port, user, password, host, hport):
    try:
        with socks5_connect(port, user, password, host, hport) as sock:
            return http_get_ok(sock, f"{host}:{hport}")
    except OSError:
        return False


def idle_closed(port, min_s, max_s):
    start = time.monotonic()
    with socket.create_connection(("127.0.0.1", int(port)), timeout=float(max_s) + 5) as sock:
        try:
            while sock.recv(1024):
                pass
        except socket.timeout:
            print(f"connection still open after {time.monotonic() - start:.1f}s")
            return False
        except OSError:
            pass
    elapsed = time.monotonic() - start
    print(f"idle connection closed after {elapsed:.1f}s")
    return float(min_s) <= elapsed <= float(max_s)


def auth_survives(port, user, password, host, hport, delay):
    with socks5_connect(int(port), user, password, host, hport) as sock:
        time.sleep(float(delay))
        return http_get_ok(sock, f"{host}:{hport}")


def cap(port, user, password, host, hport, limit):
    port = int(port)
    idle = [socket.create_connection(("127.0.0.1", port), timeout=10) for _ in range(int(limit))]
    try:
        time.sleep(1)  # let the proxy admit the idle connections
        if proxied_get(port, user, password, host, hport):
            print("request beyond the connection cap was accepted")
            return False
    finally:
        for sock in idle:
            sock.close()
    for _ in range(20):  # slots are released once the handlers finish
        time.sleep(0.5)
        if proxied_get(port, user, password, host, hport):
            return True
    print("request still failing after releasing the idle connections")
    return False


def host_header_blocked(port, user, password, host, hport, blocked_host, blocked_port):
    if not proxied_get(int(port), user, password, host, hport):
        print("control: allowed destination not reachable")
        return False
    try:
        with socks5_connect(int(port), user, password, host, hport) as sock:
            if http_get_ok(sock, f"{blocked_host}:{blocked_port}"):
                print("request with a blocked Host header was relayed")
                return False
    except OSError:
        pass
    return True


COMMANDS = {
    "idle-closed": idle_closed,
    "auth-survives": auth_survives,
    "cap": cap,
    "host-header-blocked": host_header_blocked,
}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(0 if COMMANDS[sys.argv[1]](*sys.argv[2:]) else 1)
