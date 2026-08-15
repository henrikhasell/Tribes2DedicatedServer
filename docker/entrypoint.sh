#!/usr/bin/env bash
# Container entrypoint: configure and launch the Tribes 2 dedicated server.
#
# The game reads its server configuration from $Host::* globals, which
# console_start.cs loads by exec'ing "prefs/serverPrefs.cs" through the mod path
# stack. So configuration here means writing that file from the environment
# before the engine boots, which is what makes a container fully described by
# its `docker run` flags.
#
# In dedicated mode console_end.cs does the rest by itself: it sets
# $Host::Dedicated, calls setNetPort($Host::Port) and then
# CreateServer($Host::Map, $Host::MissionType). There is no console command to
# send -- the server hosts a mission as soon as it finishes booting.
set -euo pipefail

GAME_DATA="${GAME_DIR}/GameData"

# --- configuration ------------------------------------------------------------
# Note MOD uses ${MOD-...} rather than ${MOD:-...}: MOD="" is a meaningful
# value, meaning "stock base, no -mod switch at all".
MOD="${MOD-Classic}"

SERVER_NAME="${SERVER_NAME:-Tribes 2 Dedicated Server}"
SERVER_INFO="${SERVER_INFO:-Running on Docker with the TribesNEXT 2025 QOL patch.}"
MAP="${MAP:-Katabatic}"
MISSION_TYPE="${MISSION_TYPE:-CTF}"
MAX_PLAYERS="${MAX_PLAYERS:-32}"
GAME_PORT="${GAME_PORT:-28000}"
SERVER_PASSWORD="${SERVER_PASSWORD:-}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
ADMIN_LIST="${ADMIN_LIST:-}"
SUPER_ADMIN_LIST="${SUPER_ADMIN_LIST:-}"
TIME_LIMIT="${TIME_LIMIT:-30}"
BOTS_ENABLED="${BOTS_ENABLED:-0}"
BOT_COUNT="${BOT_COUNT:-2}"
TEAM_DAMAGE="${TEAM_DAMAGE:-0}"
TOURNAMENT_MODE="${TOURNAMENT_MODE:-0}"
# A modded server cannot be PURE (a PURE server refuses clients whose scripts
# don't match Sierra's), and -mod sets $PureServer = false for you anyway.
PURE_SERVER="${PURE_SERVER:-0}"

TELNET_PORT="${TELNET_PORT:-2323}"
TELNET_LISTEN_PASSWORD="${TELNET_LISTEN_PASSWORD:-listen}"
CLEAN_DSO="${CLEAN_DSO:-1}"

# The telnet console evaluates arbitrary TorqueScript, so it is remote code
# execution on this container. A well-known default password would be a
# back door on every published image, so generate one and say what it is.
if [ -z "${TELNET_PASSWORD:-}" ]; then
    TELNET_PASSWORD="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    echo ">> TELNET_PASSWORD was not set; generated one for this run:"
    echo ">>   ${TELNET_PASSWORD}"
fi

# --- display ------------------------------------------------------------------
# Nothing is rendered, but Wine still initialises a display driver, so give it a
# framebuffer to talk to unless one was bind-mounted in.
d="${DISPLAY#:}"; d="${d%%.*}"
XSOCK="/tmp/.X11-unix/X${d}"

# Xvfb leaves two files behind that outlive it, and both are stale on the second
# start of a container -- the reason `docker restart` used to fail:
#
#   the socket, /tmp/.X11-unix/X99, is indistinguishable from a live display by name
#   alone, so the test below skipped Xvfb and Wine quit with the unhelpful
#   "XDG_RUNTIME_DIR is invalid or not set in the environment";
#   the lock, /tmp/.X99-lock, holds the pid of the server that made it, and Xvfb
#   refuses to start over it with "Server is already active for display 99".
#
# Clearing them is only safe in our own /tmp. An earlier version of this did it
# unconditionally, on the theory that a mounted host display is protected by its
# permissions -- it is not. /tmp/.X11-unix is world-writable with the sticky bit
# and the host's socket belongs to the desktop user, so a container running as
# that same uid may unlink it, and one was observed doing exactly that: the
# host's socket vanished, a private Xvfb bound the path in its place, and the
# leftover file refused connections after the container died. Nothing on the host
# appeared broken, because libX11 prefers the abstract socket -- only the next
# container to mount the display found out.
if ! grep -q ' /tmp/\.X11-unix ' /proc/self/mountinfo 2>/dev/null; then
    rm -f "$XSOCK" "/tmp/.X${d}-lock" 2>/dev/null || true
fi

if [ ! -S "$XSOCK" ]; then
    Xvfb "${DISPLAY}" -screen 0 640x480x16 &
    for _ in $(seq 1 50); do
        [ -S "$XSOCK" ] && break
        sleep 0.1
    done
    # Wine's failure here is a one-line complaint about XDG_RUNTIME_DIR that says
    # nothing about X, so say what actually went wrong.
    [ -S "$XSOCK" ] || { echo ">> Xvfb never came up on ${DISPLAY}"; exit 1; }
fi

# --- stale bytecode -----------------------------------------------------------
# The engine prefers a .dso to its source when the .dso is newer, so a stale one
# silently shadows an edited script -- the reason every launcher Sierra shipped
# starts by deleting them. Only the scripts/ trees, exactly like
# Classic_dedicated_server.bat: base/console_end.cs.dso has no source in the
# install and deleting it would break the boot.
if [ "$CLEAN_DSO" != "0" ]; then
    for moddir in base ${MOD:+"$MOD"}; do
        for sub in "" /autoexec /packs /turrets /vehicles /weapons; do
            rm -f "${GAME_DATA}/${moddir}/scripts${sub}"/*.dso 2>/dev/null || true
        done
    done
fi

# --- server prefs -------------------------------------------------------------
# Written into the first directory on the mod path so it wins the lookup.
PREF_DIR="${GAME_DATA}/${MOD:-base}/prefs"
mkdir -p "$PREF_DIR"

# TorqueScript string literals are double-quoted with backslash escapes.
esc() { printf '%s' "${1:-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

{
    echo '// Generated by entrypoint.sh from the environment at container start.'
    echo '// Edits made here are lost on restart -- set the env vars instead.'
    echo "\$Host::GameName = \"$(esc "$SERVER_NAME")\";"
    echo "\$Host::Info = \"$(esc "$SERVER_INFO")\";"
    echo "\$Host::Map = \"$(esc "$MAP")\";"
    echo "\$Host::MissionType = \"$(esc "$MISSION_TYPE")\";"
    echo "\$Host::MaxPlayers = ${MAX_PLAYERS};"
    echo "\$Host::Port = ${GAME_PORT};"
    echo "\$Host::Password = \"$(esc "$SERVER_PASSWORD")\";"
    echo "\$Host::AdminPassword = \"$(esc "$ADMIN_PASSWORD")\";"
    echo "\$Host::AdminList = \"$(esc "$ADMIN_LIST")\";"
    echo "\$Host::SuperAdminList = \"$(esc "$SUPER_ADMIN_LIST")\";"
    echo "\$Host::TimeLimit = ${TIME_LIMIT};"
    echo "\$Host::BotsEnabled = ${BOTS_ENABLED};"
    echo "\$Host::BotCount = ${BOT_COUNT};"
    echo "\$Host::TeamDamageOn = ${TEAM_DAMAGE};"
    echo "\$Host::TournamentMode = ${TOURNAMENT_MODE};"
    echo "\$Host::PureServer = ${PURE_SERVER};"
    echo "\$Host::Dedicated = 1;"
    # Raw TorqueScript escape hatch for the $Host:: settings not exposed above
    # (serverDefaults.cs has ~40 of them). One statement per line.
    [ -n "${SERVER_PREFS_EXTRA:-}" ] && printf '%s\n' "$SERVER_PREFS_EXTRA"
} > "${PREF_DIR}/serverPrefs.cs"

echo ">> ${MOD:-base} server '${SERVER_NAME}' on UDP ${GAME_PORT}, ${MISSION_TYPE} on ${MAP}"
echo ">> telnet console on TCP ${TELNET_PORT}"

# --- launch -------------------------------------------------------------------
# Argument order is not cosmetic. console_start.cs parses these in a loop where:
#
#   -telnetParams consumes three tokens (port, password, listen password) but
#                 only checks that two exist -- given two it eats the next switch
#                 as the listen password. Always pass the third.
#   -mod          does `$i += 2` on top of the increment the loop already does,
#                 so it swallows whatever follows the mod name. It goes LAST,
#                 the way Sierra's own Classic_dedicated_server.bat writes it.
#
# Two switches this deliberately does NOT pass, both of them boot-time habits from
# 2001 that a dedicated server on the TribesNEXT patch does not need:
#
#   -online    sets $fromLauncher (console_start.cs:393) and nothing else. Its one
#              reader is the anti-piracy nag on the client path
#              (console_start.cs:1096); LAN versus online is $HostGameType, which
#              console_end.cs:102 hardcodes to "Online" for -dedicated.
#   -nologin   sets $SkipLogin, which takes the dedicated branch
#              (console_start.cs:1134-1156) past the login path with
#              $PlayingOnline = false. Stock, that path ran WONServerLogin() against
#              Sierra's dead auth service and quit with "ERROR STARTING DEDICATED
#              SERVER"; here it succeeds, so skipping it only costs the
#              $PlayingOnline features -- $Host::NoSmurfs
#              (Classic/scripts/server.cs:657) and savePlayerDatabase() on exit.
#
# Both were verified by booting this image with and without each of them: the server
# hosts and answers a browser query on the game port either way. EXTRA_ARGS="-nologin"
# puts that one back for anyone who wants $PlayingOnline false; TN_LOGIN/TN_PASSWORD
# is the other direction, -login with a real TribesNEXT account.
ARGS=(-dedicated)
[ -n "${TN_LOGIN:-}" ] && ARGS+=(-login "$TN_LOGIN" "${TN_PASSWORD:-}")
ARGS+=(-telnetParams "$TELNET_PORT" "$TELNET_PASSWORD" "$TELNET_LISTEN_PASSWORD")

# Word-split on purpose: EXTRA_ARGS is a command-line fragment, not one token.
[ -n "${EXTRA_ARGS:-}" ] && ARGS+=(${EXTRA_ARGS})
# Anything after the image name on `docker run` lands here.
[ "$#" -gt 0 ] && ARGS+=("$@")
[ -n "$MOD" ] && ARGS+=(-mod "$MOD")

cd "$GAME_DATA"
exec wine Tribes2.exe "${ARGS[@]}"
