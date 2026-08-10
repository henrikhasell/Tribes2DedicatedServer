#!/usr/bin/env python3
"""Smoke test for the dedicated server image, over the engine's telnet console.

Proves the container really hosts a game rather than merely starting: waits for
the console, waits for $missionRunning, then asserts the launch mode, the mod
path and the configured server name -- which together show the argument order
survived console_start.cs's parser and that prefs/serverPrefs.cs was read.

The console greets with "Enter Password:" and then evaluates TorqueScript at a
"% " prompt. Output is asynchronous and sprinkled with NUL bytes, so every read
runs until the stream goes idle. A successful TCP connect proves nothing while
the game boots -- Docker publishes the port immediately and the connection is
reset later -- so only the banner counts as "the console is up".

Exit codes: 0 ok, 1 no console, 2 bad password, 3 timed out, 4 assertion failed.
"""
import argparse
import socket
import sys
import time


def read_until_idle(sock, idle=1.0, max_wait=15.0):
    sock.settimeout(idle)
    buf = b""
    deadline = time.time() + max_wait
    while time.time() < deadline:
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return buf
        if not chunk:
            return buf
        buf += chunk
    return buf


def connect(args, timeout):
    """Return an authenticated socket, or None if the console never answered."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            sock = socket.create_connection((args.host, args.port), timeout=2)
        except OSError:
            time.sleep(1.0)
            continue
        banner = read_until_idle(sock, 0.5, 5.0)
        if b"Enter Password" not in banner:
            sock.close()
            time.sleep(1.0)
            continue
        sock.sendall(args.password.encode("latin-1") + b"\r\n")
        if b"Enter Password" in read_until_idle(sock, 0.5, 5.0):
            print("console password rejected", file=sys.stderr)
            sys.exit(2)
        return sock
    return None


def evaluate(sock, expr):
    """Evaluate a TorqueScript expression and return its value as a string.

    The marker is split across a concatenation so that the console's echo of
    the input line can never contain the contiguous marker matched below.
    """
    sock.sendall(('echo("__T2" @ "V__" @ (%s));' % expr).encode("latin-1")
                 + b"\r\n")
    out = read_until_idle(sock).replace(b"\x00", b"").decode("latin-1")
    for line in out.replace("\r\n", "\n").split("\n"):
        line = line.lstrip("% ")
        if line.startswith("__T2V__"):
            return line[len("__T2V__"):].strip()
    return None


def wait_for_mission(args, sock):
    """Poll $missionRunning, reconnecting when the mission load starves it."""
    deadline = time.time() + args.timeout
    while time.time() < deadline:
        if sock is not None:
            try:
                if evaluate(sock, "$missionRunning") == "1":
                    return sock
            except OSError:
                sock.close()
                sock = None
        if sock is None:
            sock = connect(args, min(30.0, max(1.0, deadline - time.time())))
        time.sleep(args.poll)
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--host", default="localhost")
    ap.add_argument("--port", type=int, default=2323)
    ap.add_argument("--password", default="password")
    ap.add_argument("--timeout", type=float, default=420.0,
                    help="seconds to wait for a mission to be running")
    ap.add_argument("--poll", type=float, default=3.0)
    ap.add_argument("--expect-mod", default="Classic",
                    help="substring required in getModPaths() ('' to skip)")
    ap.add_argument("--expect-name", default="CI smoke test",
                    help="required value of $Host::GameName ('' to skip)")
    args = ap.parse_args()

    sock = connect(args, 120.0)
    if sock is None:
        print(f"no telnet console on {args.host}:{args.port}", file=sys.stderr)
        return 1
    print("console is up")

    sock = wait_for_mission(args, sock)
    if sock is None:
        print(f"no mission running within {args.timeout:.0f}s", file=sys.stderr)
        return 3
    print("mission is running")

    checks = [
        ("$LaunchMode", "DedicatedServer", True),
        ("$Host::Dedicated", "1", True),
        ("$Host::GameName", args.expect_name, True),
        ("getModPaths()", args.expect_mod, False),
    ]
    failed = False
    with sock:
        for expr, want, exact in checks:
            if not want:
                continue
            got = evaluate(sock, expr)
            ok = (got == want) if exact else (got is not None and want in got)
            print(f"  {expr} = {got!r} "
                  f"({'ok' if ok else 'EXPECTED ' + repr(want)})")
            failed |= not ok

    return 4 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
