#!/usr/bin/env bash
# Container entrypoint: configure and launch the Tribes 2 game client.
#
# The client counterpart of entrypoint.sh, and deliberately the same shape. Where
# that one writes prefs/serverPrefs.cs from the environment before the engine
# boots, this one writes prefs/ClientPrefs.cs -- and additionally has to set up
# the two things a server never needs, a display and a GL stack.
#
# Everything is derived from the environment at start, so a container is fully
# described by its `docker run` flags and nothing has to persist between runs.
# That includes the Wine registry settings below, which are ordinarily baked
# into a prefix at build time.
set -euo pipefail

GAME_DATA="${GAME_DIR}/GameData"

# --- configuration ------------------------------------------------------------
# Note MOD uses ${MOD-...} rather than ${MOD:-...}: MOD="" is a meaningful
# value, meaning "stock base, no -mod switch at all".
MOD="${MOD-Classic}"

PLAYER_NAME="${PLAYER_NAME:-Player}"
PLAYER_RACE="${PLAYER_RACE:-Human Male}"
PLAYER_SKIN="${PLAYER_SKIN:-baseb}"
PLAYER_VOICE="${PLAYER_VOICE:-Male1}"

# host:port of a server to join on boot. Empty means stop at the shell.
CONNECT="${CONNECT:-}"

SCREEN_SIZE="${SCREEN_SIZE:-1024x768}"
SCREEN_DEPTH="${SCREEN_DEPTH:-32}"
REQUIRE_HW_ACCEL="${REQUIRE_HW_ACCEL:-0}"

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
# Either a host display was bind-mounted in -- which is the point of this image
# -- or we start a private Xvfb so the client still boots headless. Headless is
# not useless: it is how CI smoke-tests this image, and how you drive the client
# over the telnet console without watching it.
d="${DISPLAY#:}"; d="${d%%.*}"
XSOCK="/tmp/.X11-unix/X${d}"

# Which of the two cases we are in is decided by whether /tmp/.X11-unix is a bind
# mount, and *not* by whether the socket file happens to exist. That distinction
# matters more than it looks:
#
# A private Xvfb leaves two files behind that outlive it, and both are stale on
# the second start of a container -- the socket, which is indistinguishable from
# a live display by name alone, and /tmp/.X<n>-lock, which holds the pid of the
# server that made it and makes Xvfb refuse to start ("Server is already active
# for display 99"). Clearing them is necessary for `docker restart` to work.
#
# But clearing them against a *mounted* host display destroys the host's socket.
# It is tempting to assume the container cannot: it is not root, and the
# directory belongs to root. It can. /tmp/.X11-unix is world-writable with the
# sticky bit, the socket belongs to the desktop user, and this container runs as
# uid 1000 -- the same uid -- so the sticky bit permits exactly this unlink.
# Observed doing it: the host's X socket vanished, a private Xvfb bound the path
# in its place, and killing the container left a dead socket file behind that
# refused connections. Host GUI apps kept working only because libX11 prefers the
# abstract socket, so nothing looked wrong until the next container tried to use
# the display.
if grep -q ' /tmp/\.X11-unix ' /proc/self/mountinfo 2>/dev/null; then
    # A host display was mounted in. Touch nothing, and insist it is actually
    # there: silently falling back to a private Xvfb would put a window nobody
    # can see on a display nobody asked for.
    if [ ! -S "$XSOCK" ]; then
        echo "!! /tmp/.X11-unix is mounted from the host but has no ${XSOCK}." >&2
        echo "!! DISPLAY is ${DISPLAY}; check it matches the host's." >&2
        exit 1
    fi
    echo ">> using the host display on ${DISPLAY}"
else
    # Our own /tmp, so the leftovers here are ours to clear.
    rm -f "$XSOCK" "/tmp/.X${d}-lock" 2>/dev/null || true

    # Depth 24, not ${SCREEN_DEPTH}. Xvfb cannot create a depth-32 root screen at
    # all -- it dies with "Fatal server error: Couldn't add screen 0", with or
    # without -pixdepths -- and it does not need to: it offers a 32-bit visual
    # alongside a depth-24 root, which is what ScreenDepth below selects.
    echo ">> no display bind-mounted; starting a private Xvfb at ${SCREEN_SIZE}"
    Xvfb "${DISPLAY}" -screen 0 "${SCREEN_SIZE}x24" &
    for _ in $(seq 1 50); do
        [ -S "$XSOCK" ] && break
        sleep 0.1
    done
    # Wine's failure here is a one-line complaint about XDG_RUNTIME_DIR that says
    # nothing about X, so say what actually went wrong.
    [ -S "$XSOCK" ] || { echo ">> Xvfb never came up on ${DISPLAY}"; exit 1; }
fi

# --- 32-bit NVIDIA driver -----------------------------------------------------
# /opt/nvidia-lib32, when mounted, is the host's 32-bit NVIDIA driver directory,
# and it has to be mounted because asking the container runtime for it does not
# work. Measured against nvidia-container-toolkit 1.19.1 in its default
# mode = "auto": --gpus all injects only the 64-bit driver, the generated CDI
# spec contains no 32-bit library at all, `nvidia-ctk cdi generate` does not
# discover /usr/lib32 either, and adding compat32 to NVIDIA_DRIVER_CAPABILITIES
# changes nothing because CDI mode never reads it. The symptom is a container
# where `nvidia-smi` cheerfully reports the GPU while the 32-bit game gets
# llvmpipe.
#
# Only the NVIDIA libraries are linked out of that mount, never the directory
# itself: it is the host distribution's complete 32-bit library tree, and putting
# a foreign glibc on this container's search path is a far worse problem than the
# one being solved.
if [ -d /opt/nvidia-lib32 ]; then
    NV32=/tmp/nvidia-lib32
    mkdir -p "$NV32"
    for f in /opt/nvidia-lib32/lib{GLX,EGL,GLESv1_CM,GLESv2}_nvidia.so* \
             /opt/nvidia-lib32/libnvidia-*.so*; do
        if [ -e "$f" ]; then ln -sf "$f" "$NV32/"; fi
    done
    export LD_LIBRARY_PATH="${NV32}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
fi

# --- GL probe -----------------------------------------------------------------
# Deliberately the 32-bit glxinfo: a container can have a perfectly good 64-bit
# NVIDIA stack and no 32-bit one, and Tribes2.exe can only use the latter.
#
# Software rendering is reported, not refused. It is slow but it works, it is the
# only thing available on a machine without a GPU, and it is how this image is
# smoke-tested. Set REQUIRE_HW_ACCEL=1 to turn it into a startup failure.
#
# Bounded, because a reachable display is not the same as a usable one and the
# failure mode is a hang rather than an error. A proxied or forwarded X socket
# is the case that bites: GLX direct rendering passes file descriptors over the
# socket with SCM_RIGHTS, nothing that relays bytes can carry those, and glxinfo
# then waits forever. Without the timeout the container sits there producing no
# output at all, which looks like a slow boot rather than a broken display.
set +e
GL_PROBE="$(timeout 20 glxinfo -B 2>&1)"
GL_RC=$?
set -e
if [ "$GL_RC" = "124" ]; then
    echo ">> the GL probe timed out: ${DISPLAY} answers but cannot serve GLX."
    echo ">> An X socket that only relays bytes -- an ssh forward, or a socat"
    echo ">> proxy -- cannot pass the file descriptors direct rendering needs."
fi
GL_RENDERER="$(printf '%s\n' "$GL_PROBE" | sed -n 's/^OpenGL renderer string: //p')"
GL_RENDERER="${GL_RENDERER:-unknown}"

GL_SOFTWARE=0
case "$GL_RENDERER" in
    *llvmpipe*|*softpipe*|*swrast*|*"Software Rasterizer"*|unknown) GL_SOFTWARE=1 ;;
esac
case "$GL_PROBE" in
    *"direct rendering: Yes"*) ;;
    *) GL_SOFTWARE=1 ;;
esac

if [ "$GL_SOFTWARE" = "1" ]; then
    echo ">> no hardware acceleration (renderer: ${GL_RENDERER})"
    echo ">> the game will run, slowly. For the host GPU, pass --gpus all and"
    echo ">> mount the host's 32-bit NVIDIA libraries:"
    echo ">>   -v /usr/lib32:/opt/nvidia-lib32:ro   (or /usr/lib/i386-linux-gnu)"
    echo ">> On AMD/Intel, --device /dev/dri is enough. If the host has the"
    echo ">> NVIDIA driver but not its 32-bit half, install that first"
    echo ">> (lib32-nvidia-utils on Arch, libnvidia-gl-NNN:i386 on Debian):"
    echo ">> Tribes2.exe is a 32-bit binary and cannot use the 64-bit driver."
    if [ "$REQUIRE_HW_ACCEL" != "0" ]; then
        echo "!! REQUIRE_HW_ACCEL is set; refusing to start." >&2
        exit 1
    fi
else
    echo ">> rendering on ${GL_RENDERER}"
fi

if [ -z "${PULSE_SERVER:-}" ]; then
    echo ">> PULSE_SERVER is unset; the game will run silently."
fi

# --- Wine registry ------------------------------------------------------------
# Two settings, written at every start rather than baked into the prefix so that
# screen size and depth stay environment variables like everything else here.
# Both need the display to already exist, hence the ordering.
#
# Explorer\Desktop + Explorer\Desktops is winecfg's "Emulate a virtual desktop":
# the game gets one fixed-size host window and its mode switches stay inside it
# instead of resizing the real display.
#
# X11 Driver\ScreenDepth is what gives the client a 32-bit visual, and it has to
# be a Wine setting because the X server cannot be asked for one: Xvfb refuses a
# depth-32 root screen outright. Wine's X11 driver reads this value and uses it
# to choose its default visual -- verified with WINEDEBUG=+x11drv, where
# init_visuals picks the depth-24 visual without it and the 32-bit ARGB visual
# with it. It applies equally to a real X server, to Xwayland and to Xvfb, all
# three of which offer a 32-bit visual regardless of their root depth.
wine reg add 'HKCU\Software\Wine\Explorer' \
    /v Desktop /t REG_SZ /d Default /f >/dev/null 2>&1
wine reg add 'HKCU\Software\Wine\Explorer\Desktops' \
    /v Default /t REG_SZ /d "${SCREEN_SIZE}" /f >/dev/null 2>&1
wine reg add 'HKCU\Software\Wine\X11 Driver' \
    /v ScreenDepth /t REG_SZ /d "${SCREEN_DEPTH}" /f >/dev/null 2>&1
wineserver -w

# --- stale bytecode -----------------------------------------------------------
# The engine prefers a .dso to its source when the .dso is newer, so a stale one
# silently shadows an edited script -- the reason every launcher Sierra shipped
# starts by deleting them. Only the scripts/ trees: base/console_end.cs.dso has
# no source in the install and deleting it would break the boot.
if [ "$CLEAN_DSO" != "0" ]; then
    for moddir in base ${MOD:+"$MOD"}; do
        for sub in "" /autoexec /packs /turrets /vehicles /weapons; do
            rm -f "${GAME_DATA}/${moddir}/scripts${sub}"/*.dso 2>/dev/null || true
        done
    done
fi

# --- client prefs -------------------------------------------------------------
# Written into the first directory on the mod path so it wins the lookup, the
# same way entrypoint.sh places serverPrefs.cs. This supersedes the placeholder
# the Dockerfile writes at build time.
PREF_DIR="${GAME_DATA}/${MOD:-base}/prefs"
mkdir -p "$PREF_DIR"

# TorqueScript string literals are double-quoted with backslash escapes.
esc() { printf '%s' "${1:-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

{
    echo '// Generated by entrypoint-client.sh from the environment at container start.'
    echo '// Edits made here are lost on restart -- set the env vars instead.'
    # Without this the client picks its audio provider by enumerating them at
    # startup, and in a container with no sound card that enumeration comes up
    # empty and the engine calls through a null pointer: an access violation at
    # eip=00000000 seconds into boot, long before the console opens. Naming the
    # provider skips the enumeration, so a run with no PulseAudio socket is
    # merely silent.
    echo '$pref::Audio::activeDriver = "Miles";'
    # Otherwise the client stops at the Sierra license dialog, a modal over the
    # shell that blocks the menus and everything behind them.
    echo '$pref::AcceptedEULA = 1;'
    # Likewise the "New Warrior" dialog: a stock install has no player alias and
    # the shell demands one before it will go anywhere. Tab-separated fields.
    printf '$pref::Player0 = "%s\\t%s\\t%s\\t%s";\n' \
        "$(esc "$PLAYER_NAME")" "$(esc "$PLAYER_RACE")" \
        "$(esc "$PLAYER_SKIN")" "$(esc "$PLAYER_VOICE")"
    echo '$pref::Player::Count = 1;'
    echo '$pref::Player::Current = "0";'
    # Raw TorqueScript escape hatch for the client prefs not exposed above.
    # One statement per line.
    [ -n "${CLIENT_PREFS_EXTRA:-}" ] && printf '%s\n' "$CLIENT_PREFS_EXTRA"
} > "${PREF_DIR}/ClientPrefs.cs"

echo ">> ${MOD:-base} client as '${PLAYER_NAME}' at ${SCREEN_SIZE}"
[ -n "$CONNECT" ] && echo ">> joining ${CONNECT} on boot"
echo ">> telnet console on TCP ${TELNET_PORT}"

# --- launch -------------------------------------------------------------------
# Argument order is not cosmetic. console_start.cs parses these in a loop where:
#
#   -telnetParams consumes three tokens (port, password, listen password) but
#                 only checks that two exist -- given two it eats the next switch
#                 as the listen password. Always pass the third.
#   -mod          does `$i += 2` on top of the increment the loop already does,
#                 so it swallows whatever follows the mod name. It goes LAST,
#                 the way Sierra's own launchers write it.
#
# -nologin is the default here, and unlike on the server it is doing real work.
# It sets $SkipLogin, which takes the client past the login flow with
# $PlayingOnline = false and lands it in the shell. Without it the client runs
# the TribesNEXT login path, which wants an account -- that is what TN_LOGIN and
# TN_PASSWORD are for, and setting them replaces -nologin with -login. NO_LOGIN=0
# is the third case: no account and no -nologin either.
ARGS=()
if [ -n "${TN_LOGIN:-}" ]; then
    ARGS+=(-login "$TN_LOGIN" "${TN_PASSWORD:-}")
elif [ "${NO_LOGIN:-1}" != "0" ]; then
    ARGS+=(-nologin)
fi
ARGS+=(-telnetParams "$TELNET_PORT" "$TELNET_PASSWORD" "$TELNET_LISTEN_PASSWORD")
[ -n "$CONNECT" ] && ARGS+=(-connect "$CONNECT")

# Word-split on purpose: EXTRA_ARGS is a command-line fragment, not one token.
[ -n "${EXTRA_ARGS:-}" ] && ARGS+=(${EXTRA_ARGS})
# Anything after the image name on `docker run` lands here.
[ "$#" -gt 0 ] && ARGS+=("$@")
[ -n "$MOD" ] && ARGS+=(-mod "$MOD")

cd "$GAME_DATA"
exec wine Tribes2.exe "${ARGS[@]}"
