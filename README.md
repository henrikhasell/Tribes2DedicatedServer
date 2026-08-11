# Tribes 2 dedicated server in Docker

[![Build and publish](https://github.com/henrikhasell/Tribes2DedicatedServer/actions/workflows/docker-publish.yml/badge.svg)](https://github.com/henrikhasell/Tribes2DedicatedServer/actions/workflows/docker-publish.yml)
[![Docker Hub](https://img.shields.io/docker/v/henrikhasell/tribes2-dedicated-server?label=docker%20hub&sort=date)](https://hub.docker.com/r/henrikhasell/tribes2-dedicated-server)

A headless [Tribes 2](https://en.wikipedia.org/wiki/Tribes_2) (2001) dedicated server,
running the stock Sierra build under Wine with the
[TribesNEXT](https://www.tribesnext.com/) 2025 QOL preview patch applied, and the
engine's telnet console exposed for administration.

You do not need to own or install Tribes 2 to run it — the image contains the game.

## Getting it

The image is published on Docker Hub as
[`henrikhasell/tribes2-dedicated-server`](https://hub.docker.com/r/henrikhasell/tribes2-dedicated-server).
Nothing else needs installing; Docker is the only requirement.

```sh
docker pull henrikhasell/tribes2-dedicated-server:latest
```

| Tag | What it is |
|---|---|
| `latest` | Newest build from `main` |
| `sha-<short>` | The build from one specific commit — pin this if you want reproducibility |
| `1.2`, `1.2.3` | Published when a `v*` tag is pushed |

It is about 675 MB to download and ~1.7 GB on disk: it carries a 32-bit Wine
installation plus the game.

## Running it

The minimum that gets you a playable server:

```sh
docker run -d --name tribes2 \
  -p 28000:28000/udp \
  henrikhasell/tribes2-dedicated-server:latest
```

That publishes the game port and nothing else, which is the safe default — the telnet
console stays inside the container. Players find the server at your machine's address on
UDP 28000.

A more realistic one, with a name, an admin password and the console reachable from the
host only:

```sh
docker run -d --name tribes2 \
  --restart unless-stopped \
  -p 28000:28000/udp \
  -p 127.0.0.1:2323:2323 \
  -e SERVER_NAME="My Tribes 2 Server" \
  -e MAP=Katabatic -e MISSION_TYPE=CTF \
  -e MAX_PLAYERS=32 \
  -e ADMIN_PASSWORD=change-me \
  -e TELNET_PASSWORD=secret \
  henrikhasell/tribes2-dedicated-server:latest
```

Or with the included [`compose.yaml`](compose.yaml): `docker compose up -d`.

The server hosts a mission on its own as soon as it boots — there is nothing to type.
Give it a minute or two on first start; loading a mission is not fast. Watch it come up
with `docker logs -f tribes2`, and check it is really serving with:

```sh
docker exec tribes2 sh -c 'cat /proc/net/udp6' | grep 6D60   # 0x6D60 == 28000
```

Some things you might want next:

```sh
# Stock Tribes 2 instead of the Classic mod
docker run -d -p 28000:28000/udp -e MOD="" henrikhasell/tribes2-dedicated-server:latest

# A different mission, bots on, private server
docker run -d -p 28000:28000/udp \
  -e MAP=Damnation -e MISSION_TYPE=CTF \
  -e BOTS_ENABLED=1 -e BOT_COUNT=8 \
  -e SERVER_PASSWORD=friends-only \
  henrikhasell/tribes2-dedicated-server:latest

# Two servers on one host
docker run -d --name t2-ctf   -p 28000:28000/udp -e MISSION_TYPE=CTF   henrikhasell/tribes2-dedicated-server
docker run -d --name t2-siege -p 28001:28000/udp -e MISSION_TYPE=Siege -e MAP=Gauntlet henrikhasell/tribes2-dedicated-server
```

Every setting is an environment variable — see [Configuration](#configuration) below.
There are no volumes and no config files to edit: restart the container with different
`-e` flags and that is the new configuration.

To update: `docker pull` the image again, then `docker rm -f tribes2` and re-run it.
Nothing is stored in the container that you would lose.

Contents of the image:

| Piece | Source |
|---|---|
| Base game (build 25034) | <https://www.the-construct.net/downloads/tribes2/tribes2gsi.exe> |
| QOL patch (2025-09-22) | <https://www.tribesnext.com/files/TribesNEXT_20250922_preview.exe> |

## Configuration

Everything is set through the environment. On every start the entrypoint writes
`prefs/serverPrefs.cs` from these variables, so a container is fully described by its
`docker run` flags and nothing needs to persist between restarts.

(The running game rewrites that file itself — `server.cs` calls
`export("$Host::*", ...)` — so once it has booted the file contains the full expanded
set of ~120 settings rather than what the entrypoint wrote. That copy is discarded with
the container; the environment stays the source of truth.)

| Variable | Default | Meaning |
|---|---|---|
| `SERVER_NAME` | `Tribes 2 Dedicated Server` | Name in the server browser (`$Host::GameName`) |
| `SERVER_INFO` | *(a one-liner)* | Description shown with the server |
| `MOD` | `Classic` | Mod to launch; set to `""` for stock `base` |
| `MAP` | `Katabatic` | Starting mission |
| `MISSION_TYPE` | `CTF` | `CTF`, `DM`, `TeamHunters`, `CnH`, `Siege`, … |
| `MAX_PLAYERS` | `32` | |
| `GAME_PORT` | `28000` | UDP port the game binds (`$Host::Port`) |
| `SERVER_PASSWORD` | *(empty)* | Password required to join |
| `ADMIN_PASSWORD` | *(empty)* | In-game admin password |
| `ADMIN_LIST` / `SUPER_ADMIN_LIST` | *(empty)* | Auto-admin these players on join |
| `TIME_LIMIT` | `30` | Minutes per mission |
| `BOTS_ENABLED` / `BOT_COUNT` | `0` / `2` | |
| `TEAM_DAMAGE` | `0` | |
| `TOURNAMENT_MODE` | `0` | |
| `PURE_SERVER` | `0` | A modded server cannot be PURE |
| `SERVER_PREFS_EXTRA` | *(empty)* | Raw TorqueScript appended to `serverPrefs.cs`, one statement per line — the escape hatch for the ~40 `$Host::` settings not listed here |
| `TELNET_PORT` | `2323` | Console port |
| `TELNET_PASSWORD` | *(generated)* | Full console access; generated and logged if unset |
| `TELNET_LISTEN_PASSWORD` | `listen` | Read-only console access |
| `TN_LOGIN` / `TN_PASSWORD` | *(empty)* | Boot under a TribesNEXT account (`-login`) instead of anonymously |
| `EXTRA_ARGS` | *(empty)* | Extra `Tribes2.exe` switches |
| `CLEAN_DSO` | `1` | Delete stale compiled scripts at start |

Anything after the image name on `docker run` is passed to `Tribes2.exe` too.

## The telnet console

`-telnetParams` opens a TCP port that **evaluates arbitrary TorqueScript** — it is
remote code execution on the container, and there is no transport security. Bind it to
localhost (as the examples do) or to a private network, never to the internet. If
`TELNET_PASSWORD` is unset a random one is generated and printed to the log, so no
image ever ships with a known default.

Connect with any telnet client, or use the non-interactive client from the
[tribes2-modding skill](https://github.com/henrikhasell/tribes2-modding-skill):

```sh
python3 scripts/t2console.py --port 2323 --password secret \
  'echo($Host::GameName);' 'echo($Host::Map);' 'echo($missionRunning);'

# Change map without restarting the container:
python3 scripts/t2console.py --port 2323 --password secret \
  'CreateServer("Damnation", "CTF");' --until '$missionRunning'
```

`.github/scripts/t2check.py` in this repo is a self-contained version of the same
protocol handling, used as the CI smoke test. It also queries the UDP game port with a
Torque `GameInfoRequest` the way a server browser does, which is the one check that
exercises the whole path a player takes:

```sh
python3 .github/scripts/t2check.py --port 2323 --password secret --game-port 28000
```

## Building it yourself

```sh
docker build -t tribes2-dedicated-server .
```

Expect this to take a while: it downloads a 564 MB installer and drives two Windows
installers under Wine. The finished image is around 1.68 GB. To iterate without
re-downloading, serve a local copy of the installer and point the build at it:

```sh
docker build --build-arg BASE_INSTALLER_URL=http://192.168.1.10:8000/tribes2gsi.exe .
```

Other build args: `PATCH_URL`, `WINE_VERSION`, `WINEARCH`, `DEBIAN_TAG`, `SLIM_ASSETS`.

### Why the image is not bigger

Most of what a naive build installs is unreachable for a headless server, so the
Dockerfile removes it. Build with `--build-arg SLIM_ASSETS=0` to keep the full game tree.

- **Wine's PE builtins are shipped with DWARF debug sections.** Stripping them, together
  with dropping the 64-bit half below, takes `/opt/wine-stable` from 1.5 GB to 250 MB.
  The strip happens *before* `wineboot`, because the prefix gets its own copy of those
  DLLs — stripping afterwards would pay for them twice.
- **The client-side dependency world is skipped.** `--no-install-recommends` on
  `winehq-stable` drops Mesa (and LLVM behind it), the ffmpeg codecs, SDL2, CUPS and
  TIFF. Freetype, fontconfig and GnuTLS are named explicitly because they do get used.
- **Pure render assets are deleted.** `skins.vl2` and `textures.vl2` contain nothing but
  `.png`/`.bm8`/`.ifl`/`.dml` image data, and `voice.vl2`/`audio.vl2` nothing a server
  plays. The consequence: the game tree in this image is **not** a usable client install.
- **Wine is 32-bit only.** Tribes 2 is a 32-bit game, and `wine-stable-i386` ships a real
  32-bit loader at `lib/wine/i386-unix/wine`. Pointing a `/usr/local/bin/wine` shim at it
  lets both `x86_64-windows` and `x86_64-unix` go, another 245 MB. The packaged
  `/opt/wine-stable/bin/wine` is 64-bit and drives even a `win32` prefix through
  new-WoW64, which is the only reason those trees were needed. The shim must `exec` the
  loader in place — a copy in `bin/` cannot find `ntdll.so`, which it resolves relative
  to itself. `wineserver` stays the packaged 64-bit binary; a 32-bit one is not shipped
  and is not needed.
- **Build tooling never reaches the runtime image.** `curl`, `gpg`, `p7zip-full` and
  `binutils` live in the builder stage only; the runtime stage copies the finished prefix
  across. Purging them in a later layer would only write whiteouts.

Two things that look removable and are not, both established by watching them fail:

- **Xvfb.** Wine initialises a display driver even with nothing to draw, and the game
  exits immediately with no X server, `XDG_RUNTIME_DIR` set or not — which is the whole
  content of Wine's complaint when the display is missing. Xvfb stays.
- **`TR2final105-client.vl2`.** Named like a client asset, but it carries scripts the
  server loads; without it `Tribes2.exe` does not start at all.

Because Wine's SDK binaries and `winedbg`'s symbols are stripped out, Wine itself cannot
be debugged inside the container. Build with `--build-arg SLIM_ASSETS=0` if you want the
full game tree back; the Wine reductions are unconditional.

### Why the install is not just `setup.exe /S`

`tribes2gsi.exe` is a Wise self-extractor wrapped around the retail CD image and its own
`setup.exe`. The outer SFX swallows switches it doesn't recognise, so `/s` does **not**
silence it — it unpacks to `%TEMP%\tempinstall` and launches the wizard anyway. The
inner `setup.exe` *does* honour `/s`. Neither process exits on its own under Wine, so
`docker/install-base-game.sh` runs the SFX far enough to unpack, kills it, drives the
inner installer, then verifies the installed tree matches the unpacked one and that the
build is 25034 — the version the patch expects.

The TribesNEXT patcher is NSIS. Its silent modes are unreliable here and can leave the
payload half-applied, so `docker/apply-tribesnext.sh` verifies the result against the
files only the patcher ships and unpacks the payload with `7z` if anything is missing.

## Notes on how the engine behaves

Details worth knowing before changing the launch code — all of them verified against
this build, most of them non-obvious:

- **The launch line is `-dedicated -telnetParams … -mod …` and nothing else.** Neither
  `-online` nor `-nologin` is passed, and hosting online does not need either — tested by
  booting this image with and without each of them, comparing the globals over the console
  and querying the game port the way a browser does. The two bullets below are why.
- **`-online` only sets `$fromLauncher`** (`console_start.cs:393`), and that flag is read in
  exactly one place: the 2001 anti-piracy nag on the *client* path,
  `if ($LaunchMode $= "Normal" && !$fromLauncher)` then "you must launch the game using the
  supplied shortcuts" (`console_start.cs:1096`). What decides LAN versus online is
  `$HostGameType`, which `console_end.cs:102` hardcodes to `"Online"` for `-dedicated`; the
  master-list heartbeat keys off that plus `$pref::Net::DisplayOnMaster`
  (`Classic/scripts/server.cs:204`). The LAN/online pair of shipped shortcuts is the
  **listen-server** case: `Base_LAN.bat` passes `-nologin`, which sets `$SkipLogin` and so
  `$PlayingOnline = false`, and `GameGui.cs:735` then picks `"LAN"`; `Base_online.bat`
  passes `-online` so the login path is not stopped by the nag. Sierra's own
  `Classic_dedicated_server.bat` passes `-online` nowhere either.
- **`-nologin` is not what makes it boot, and skipping the login costs you something.** It
  sets `$SkipLogin`, and the dedicated branch of `console_start.cs` (1134-1156) then goes
  straight to `console_end.cs` with `$PlayingOnline = false`. On a stock install the other
  path is `WONServerLogin()` against Sierra's long-dead auth service, which ends in
  `ERROR STARTING DEDICATED SERVER` (`console_start.cs:517-534`) — but under the TribesNEXT
  patch that path succeeds, so a plain `-dedicated` server boots and hosts with
  `$PlayingOnline` true, which is what the online-account server bits want
  (`$PlayingOnline && $Host::NoSmurfs` in `Classic/scripts/server.cs:657`,
  `savePlayerDatabase()` on exit). Set `EXTRA_ARGS="-nologin"` to go back to
  `$PlayingOnline` false; `TN_LOGIN`/`TN_PASSWORD` goes the other way, `-login` with a real
  account.
- **`-mod` must be the last switch.** `console_start.cs` does `$i += 2` for it on top of
  the increment its parse loop already does, so it swallows whatever token follows the
  mod name. Sierra's own `Classic_dedicated_server.bat` puts it last for the same reason.
- **`-telnetParams` takes three tokens** — port, password *and* listen password — but
  only checks that two exist. Given two, it eats the next switch as the listen password.
- **The server starts its own mission.** In dedicated mode `console_end.cs` sets
  `$Host::Dedicated`, calls `setNetPort($Host::Port)` and then
  `CreateServer($Host::Map, $Host::MissionType)`.
- **Stale `.dso` files shadow edited scripts.** Compiled bytecode wins when it is newer,
  which is why the entrypoint deletes it under `scripts/` at start — but only there:
  `base/console_end.cs.dso` has no source in the install and removing it breaks the boot.
- **No graphics stack is installed.** Wine still initialises a display driver, so the
  entrypoint starts a private Xvfb; nothing is rendered.
- **An X socket outlives the process that made it**, and so does `/tmp/.X99-lock`. Both are
  still there on the second start of a container: the socket is indistinguishable from a
  live display by name alone, so Xvfb got skipped and Wine had nothing to talk to, and the
  lock makes Xvfb refuse to start at all (`Server is already active for display 99`).
  Together they are why `docker restart` used to leave a container dead. The entrypoint now
  clears both instead of trusting them, which cannot touch a display bind-mounted in from
  the host — `rm` is refused there, so mounting in a real display still works.

## CI

`.github/workflows/docker-publish.yml` builds on every push to `main`, on `v*` tags and
on pull requests, runs the smoke test against the built image, and pushes to Docker Hub
as `henrikhasell/tribes2-dedicated-server` (`latest`, `sha-<short>`, and semver tags for
releases). Pull requests build and test but do not push.

It needs two repository secrets: `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (a Docker Hub
personal access token with write access).

## Licensing

Tribes 2 is proprietary software that Sierra/VU Games released for free download, and
both installers above are open community downloads. This repository contains only build
scripts; the resulting image contains the game, which is why the game files are fetched
at build time rather than vendored here.
