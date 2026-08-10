#!/usr/bin/env bash
# Apply the official TribesNEXT 2025 QOL preview patch to a stock Tribes 2
# install. Used by the Dockerfile; expects $GAME_DIR to be set.
#
# Usage: apply-tribesnext.sh /path/to/TribesNEXT_20250922_preview.exe
#
# The patcher is an NSIS 3.10 installer. Running it under Wine is the vendor
# path and is tried first (/S, then -d, the flag PlayT2's bundle uses). It is
# not reliable here: the PlayT2 image ships the same patcher and its -d run
# leaves the payload half-applied, which is the bug this image exists to avoid.
# So the result is always verified against the patcher's own contents, and if
# anything is missing the payload is unpacked with 7z instead and copied into
# place. The archive layout maps 1:1 onto GameData/ — root files to GameData/,
# base/ to GameData/base/, .cache/ to GameData/.cache/ — so the copy is exact,
# not a reconstruction.
#
# Nothing else is needed to wire the patch in: the patched IFC22.dll execs
# console_client_patches.cs and console_client_discord.cs itself, so there is no
# console_start.cs edit to reproduce.
set -euo pipefail

PATCHER="${1:?usage: apply-tribesnext.sh <TribesNEXT_*.exe>}"
DST="${GAME_DIR}/GameData"

# Files only the patcher ships. Every one of these is missing from the PlayT2
# image, which is how a half-applied patch shows up.
EXPECTED=(
    IFC22.dll SDL3.dll soft_oal.dll libcurl.dll curl-ca-bundle.crt
    Mss32.dll discord_game_sdk.dll
    console_client_patches.cs console_client_discord.cs
    base/t2csri.vl2 base/t2csri_eula.txt .cache/readme.txt
)

missing() {
    local f
    for f in "${EXPECTED[@]}"; do
        [ -e "${DST}/${f}" ] || { echo "$f"; }
    done
}

echo ">> applying patcher under Wine"
cp "$PATCHER" "${GAME_DIR}/$(basename "$PATCHER")"
for args in "/S" "-d"; do
    ( cd "$GAME_DIR" && timeout 300 wine "$(basename "$PATCHER")" "$args" >/dev/null 2>&1 ) || true
    wineserver -w || true
    [ -z "$(missing)" ] && break
    echo ">> '${args}' left these missing: $(missing | tr '\n' ' ')"
done

if [ -n "$(missing)" ]; then
    echo ">> falling back to unpacking the patcher payload"
    tmp="$(mktemp -d)"
    7z x -y -o"$tmp" "$PATCHER" >/dev/null
    rm -f "${tmp}/uninstall_TribesNEXT.exe.nsis"
    cp -a "${tmp}/." "${DST}/"
    rm -rf "$tmp"
fi

still="$(missing)"
if [ -n "$still" ]; then
    echo "!! patch incomplete, missing:" >&2
    echo "$still" >&2
    exit 1
fi

# Marker that makes Windows load IFC22.dll from the game directory rather than
# anywhere on the search path. Wine resolves it that way regardless, but the
# patcher creates it and the file is what the retail loader keys off.
: > "${DST}/Tribes2.exe.local"

rm -f "${GAME_DIR}/$(basename "$PATCHER")"
echo ">> patch applied: $(cd "$DST" && ls -l IFC22.dll console_client_patches.cs base/t2csri.vl2 | awk '{print $9"="$5}' | tr '\n' ' ')"
