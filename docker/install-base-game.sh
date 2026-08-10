#!/usr/bin/env bash
# Unattended install of the stock Sierra Tribes 2 build (tribes2gsi.exe) under
# Wine. Used by the Dockerfile; expects $WINEPREFIX and $GAME_DIR to be set.
#
# Usage: install-base-game.sh /path/to/tribes2gsi.exe
#
# tribes2gsi.exe is a Wise self-extractor wrapped around the retail CD image and
# its own Wise setup.exe, and neither half installs unattended on its own:
#
#   * The outer SFX swallows any switch it doesn't recognise, so `gsi.exe /s`
#     does NOT silence the wizard — it unpacks the CD image to %TEMP%\tempinstall
#     and then launches the wizard interactively anyway. (`/X <dir>` does exit
#     cleanly, but dumps the payload flat, losing the GameData tree, so it is
#     useless here.) The switch is still passed because the SFX needs *some*
#     argument to skip its own prompt.
#   * The inner setup.exe does honour /s and installs to its default location,
#     C:\Dynamix\Tribes2 — which is exactly $GAME_DIR.
#
# So: run the SFX far enough to unpack, kill the wizard, then drive the inner
# setup.exe directly. Neither process exits on its own under Wine (the SFX waits
# on its wizard; the silent setup.exe lingers after the copy), so both stages
# finish by watching the filesystem and then killing the prefix's processes.
set -euo pipefail

INSTALLER="${1:?usage: install-base-game.sh <tribes2gsi.exe>}"
TEMP_DIR="${WINEPREFIX}/drive_c/users/$(id -un)/AppData/Local/Temp/tempinstall"
SRC="${TEMP_DIR}/Tribes2/GameData"
DST="${GAME_DIR}/GameData"

# Total bytes of the regular files under $1, or 0 if it isn't there yet.
# Deliberately not `du`: the install creates one directory the unpacked tree
# does not have (base/lighting, empty), so directory entries would make two
# identical file sets compare unequal forever.
size_of() {
    find "$1" -type f -printf '%s\n' 2>/dev/null | awk '{ s += $1 } END { print s + 0 }'
}

# Wait until $1 stops growing for 5 consecutive seconds and is non-empty.
settle() {
    local path="$1" limit="$2" prev=-1 stable=0 now
    for _ in $(seq 1 "$limit"); do
        now="$(size_of "$path")"; now="${now:-0}"
        if [ "$now" -gt 0 ] && [ "$now" -eq "$prev" ]; then
            stable=$((stable + 1))
            [ "$stable" -ge 5 ] && return 0
        else
            stable=0
        fi
        prev="$now"
        sleep 1
    done
    return 1
}

echo ">> stage 1: unpacking the CD image with the outer SFX"
wine "$INSTALLER" /s >/dev/null 2>&1 &
if ! settle "$TEMP_DIR" 900; then
    echo "!! SFX never finished unpacking to ${TEMP_DIR}" >&2
    exit 1
fi
[ -f "${TEMP_DIR}/setup.exe" ] || { echo "!! no setup.exe in ${TEMP_DIR}" >&2; exit 1; }
echo ">> unpacked $(du -sh "$TEMP_DIR" | cut -f1); stopping the wizard"
wineserver -k || true
sleep 2

echo ">> stage 2: silent install with the inner setup.exe"
( cd "$TEMP_DIR" && wine setup.exe /s >/dev/null 2>&1 ) &
WANT="$(size_of "$SRC")"
for _ in $(seq 1 1800); do
    [ "$(size_of "$DST")" = "$WANT" ] && break
    sleep 1
done
sleep 3
wineserver -k || true
sleep 2

# The install is a straight copy of the unpacked tree, so it is worth asserting
# that literally: anything else means the copy was cut short.
if ! diff <(cd "$SRC" && find . -type f | sort) \
          <(cd "$DST" && find . -type f | sort) >/dev/null 2>&1; then
    echo "!! installed tree does not match the unpacked one" >&2
    echo "   unpacked: $(find "$SRC" -type f 2>/dev/null | wc -l) files, $(size_of "$SRC") bytes" >&2
    echo "   installed: $(find "$DST" -type f 2>/dev/null | wc -l) files, $(size_of "$DST") bytes" >&2
    exit 1
fi

grep -q 'CurrentVersion=0.25034.0.0' "${DST}/zz.ini" || {
    echo "!! unexpected game build; the TribesNEXT patch requires 25034:" >&2
    cat "${DST}/zz.ini" >&2
    exit 1
}

rm -rf "$TEMP_DIR"
echo ">> installed $(find "$DST" -type f | wc -l) files, build 25034"
