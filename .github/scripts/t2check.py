#!/usr/bin/env python3
"""Smoke test for the server and client images, over the engine's telnet console.

Proves the container really hosts a game rather than merely starting: waits for
the console, waits for $missionRunning, then asserts the launch mode, the mod
path and the configured server name -- which together show the argument order
survived console_start.cs's parser and that prefs/serverPrefs.cs was read.

With --game-port it also queries the UDP game port the way a server browser
does, which is the only check that exercises the whole path a player takes:
published port, Wine, engine, and back.

--client checks the client image instead. There is no mission to wait for, so it
waits for the shell to leave the startup screen and asserts $LaunchMode -- which
is never "DedicatedServer" on a client, and tracks how it was launched:
"Offline" under the image's default -nologin, "Connect" when CONNECT sent it
straight to a server -- plus the mod path and the generated player alias. It
needs no display of its own: the client image starts a private Xvfb when none is
bind-mounted, which is what makes this runnable on a CI runner with no GPU.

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


# The client's console answers well before the shell is usable, and the first
# thing Canvas holds is the startup screen. Treating that as "booted" would pass
# on a client that then hangs, so these names all count as still-loading.
BOOTING_GUIS = {"", "StartupGui", "LoadingGui", "-1"}


def wait_for_shell(args, sock):
    """Poll the Canvas content until the client settles on a real GUI.

    The client counterpart of wait_for_mission: same reconnect-on-starvation
    shape, because the shell's first load blocks the console the same way a
    mission load does.

    Returns (sock, gui_name), or (None, None) on timeout.
    """
    deadline = time.time() + args.timeout
    while time.time() < deadline:
        if sock is not None:
            try:
                gui = evaluate(sock, "Canvas.getContent().getName()")
                if gui is not None and gui not in BOOTING_GUIS:
                    return sock, gui
            except OSError:
                sock.close()
                sock = None
        if sock is None:
            sock = connect(args, min(30.0, max(1.0, deadline - time.time())))
        time.sleep(args.poll)
    return None, None


def query_game_port(host, port, timeout=5.0):
    """Ask the game port for its server info, the way the browser does.

    Torque's info packets are type-tagged: GameInfoRequest is 0x12 and the
    reply is GameInfoResponse (0x14), echoing the four-byte request key and
    then packing the mod, mission type and map as length-prefixed strings.
    Returned raw -- the caller only needs to find substrings in it.
    """
    pkt = b"\x12\x02" + b"\x01\x02\x03\x04"
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        sock.sendto(pkt, (host, port))
        data, _ = sock.recvfrom(4096)
    except OSError:
        return None
    finally:
        sock.close()
    if not data.startswith(b"\x14\x02\x01\x02\x03\x04"):
        return None
    return data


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
    ap.add_argument("--game-port", type=int, default=0,
                    help="also query this UDP port for server info (0 to skip)")
    ap.add_argument("--expect-map", default="Katabatic",
                    help="map name the game port should report ('' to skip)")
    ap.add_argument("--client", action="store_true",
                    help="check a client image: wait for the shell rather than "
                         "for a hosted mission")
    ap.add_argument("--expect-gui", default="",
                    help="GUI the client should settle on ('' for any, which "
                         "still requires it to leave the startup screen)")
    ap.add_argument("--expect-player", default="",
                    help="substring required in $pref::Player0 ('' to skip)")
    ap.add_argument("--expect-launch-mode", default="Offline",
                    help="required $LaunchMode for a client ('' to skip); it "
                         "tracks how the client was launched -- 'Offline' under "
                         "the image's default -nologin, 'Connect' when CONNECT "
                         "sent it straight to a server")
    args = ap.parse_args()

    sock = connect(args, 120.0)
    if sock is None:
        print(f"no telnet console on {args.host}:{args.port}", file=sys.stderr)
        return 1
    print("console is up")

    if args.client:
        sock, gui = wait_for_shell(args, sock)
        if sock is None:
            print(f"client never reached its shell within {args.timeout:.0f}s",
                  file=sys.stderr)
            return 3
        print(f"shell is up ({gui})")

        # $LaunchMode is never "DedicatedServer" here, which is what proves a
        # client is answering rather than a server. Its actual value tracks the
        # login: the image's default -nologin lands on "Offline", so that is the
        # default expectation rather than a fact about all clients.
        checks = [
            ("$LaunchMode", args.expect_launch_mode, True),
            ("Canvas.getContent().getName()", args.expect_gui, True),
            ("getModPaths()", args.expect_mod, False),
            ("$pref::Player0", args.expect_player, False),
        ]
    else:
        sock = wait_for_mission(args, sock)
        if sock is None:
            print(f"no mission running within {args.timeout:.0f}s",
                  file=sys.stderr)
            return 3
        print("mission is running")

        checks = [
            ("$LaunchMode", "DedicatedServer", True),
            ("$Host::Dedicated", "1", True),
            ("$Host::GameName", args.expect_name, True),
            ("getModPaths()", args.expect_mod, False),
        ]
    failed = False
    try:
        for expr, want, exact in checks:
            if not want:
                continue
            got = None
            # One reconnect on a silent console. A client that is joining a
            # server starves it exactly the way a mission load does, and a
            # no-answer would otherwise be reported as a failed assertion
            # rather than as the timing artefact it is.
            for attempt in (1, 2):
                try:
                    got = evaluate(sock, expr) if sock is not None else None
                except OSError:
                    got = None
                if got is not None or attempt == 2:
                    break
                if sock is not None:
                    sock.close()
                sock = connect(args, 30.0)
            ok = (got == want) if exact else (got is not None and want in got)
            print(f"  {expr} = {got!r} "
                  f"({'ok' if ok else 'EXPECTED ' + repr(want)})")
            failed |= not ok
    finally:
        if sock is not None:
            sock.close()

    if args.game_port:
        info = query_game_port(args.host, args.game_port)
        if info is None:
            print(f"  game port {args.game_port}/udp did not answer a "
                  "GameInfoRequest (EXPECTED a response)")
            failed = True
        else:
            for want in filter(None, [args.expect_mod, args.expect_map]):
                ok = want.encode("latin-1") in info
                print(f"  game port info contains {want!r} "
                      f"({'ok' if ok else 'EXPECTED it'})")
                failed |= not ok

    return 4 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
