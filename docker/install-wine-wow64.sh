#!/usr/bin/env bash
# Install WineHQ stable for the arm64 image, where box64 runs it.
#
# Usage: install-wine-wow64.sh <wine-version> <lib-dir>
#
# Runs in an amd64 stage. Its /opt/wine-stable is copied into the arm64 image,
# along with the x86_64 libraries it links against, which go to <lib-dir>.
#
# box64 emulates x86_64 only, not i386, so the 32-bit loader install-wine.sh keeps
# is no use here. This keeps the other half instead: the 64-bit loader, which runs
# in new-WoW64 mode, and so needs a 64-bit prefix of its own (it refuses
# WINEARCH=win32; see the Dockerfile). The 32-bit game code still runs, through
# Wine's own WoW64 layer inside one x86_64 process, which box64 handles without
# box86 or box32. So the i386-unix tree is the dead weight here, and the
# x86_64-unix, x86_64-windows and i386-windows trees all stay.
#
# Assumes the WineHQ apt repo and its keyring are already in place, and that
# i386 has been added with `dpkg --add-architecture`: winehq-stable depends on
# wine-stable-i386, which carries the i386 PE builtins WoW64 needs.
set -euo pipefail

WINE_VERSION="${1:?usage: install-wine-wow64.sh <wine-version> <lib-dir>}"
LIB_DIR="${2:?usage: install-wine-wow64.sh <wine-version> <lib-dir>}"
WINE=/opt/wine-stable

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    binutils \
    winehq-stable="${WINE_VERSION}"

echo ">> wine installed: $(du -sh "${WINE}" | cut -f1)"

# The same debug strip as install-wine.sh, for the same reason.
find "${WINE}/lib/wine" -type f \
     \( -name '*.dll' -o -name '*.exe' -o -name '*.drv' -o -name '*.sys' \
        -o -name '*.so' -o -name '*.ocx' -o -name '*.cpl' -o -name '*.acm' \) \
     -exec strip --strip-debug {} + 2>/dev/null || true

# The entrypoint's `wine` becomes `box64 /opt/wine-stable/bin/wine`, which only
# works if that is the x86_64 loader and not a script or the i386 one. Check the
# ELF header: class 2 (64-bit) at byte 4, machine 0x3e (x86_64) at byte 18.
for bin in wine wineserver; do
    real="$(readlink -f "${WINE}/bin/${bin}")"
    head="$(od -An -tx1 -N20 "${real}" | tr -d ' \n')"
    if [ "${head:0:8}" != "7f454c46" ] || [ "${head:8:2}" != "02" ] \
       || [ "${head:36:2}" != "3e" ]; then
        echo "!! ${WINE}/bin/${bin} -> ${real} is not an x86_64 ELF; Wine's layout changed" >&2
        exit 1
    fi
done
for dir in x86_64-unix x86_64-windows i386-windows; do
    [ -d "${WINE}/lib/wine/${dir}" ] || {
        echo "!! no ${WINE}/lib/wine/${dir}; WoW64 cannot work" >&2; exit 1; }
done

rm -rf "${WINE}/lib/wine/i386-unix"
rm -f "${WINE}"/lib/wine/*/lib*.a
rm -f "${WINE}/bin/widl" "${WINE}/bin/winebuild" "${WINE}/bin/winedump" \
      "${WINE}/bin/winegcc" "${WINE}/bin/winemaker" "${WINE}/bin/wmc" \
      "${WINE}/bin/wrc" "${WINE}/bin/function_grep.pl"

# The x86_64 libraries Wine links against, for box64 to fall back on. box64
# replaces the ones it wraps (glibc, X11, FreeType, GnuTLS and many more) with
# the arm64 build of the same library, and loads the x86_64 copy of any other.
# glibc is left out: it is always wrapped, and an x86_64 copy next to the
# wrapped one would break it. Libraries Wine dlopens are not seen by ldd; the
# ones a server needs are all wrapped, and their arm64 builds are installed in
# the arm64 stage.
mkdir -p "${LIB_DIR}"
{
    ldd "$(readlink -f "${WINE}/bin/wine")" "$(readlink -f "${WINE}/bin/wineserver")" \
        "${WINE}"/lib/wine/x86_64-unix/*.so 2>/dev/null || true
} | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u \
  | grep -v -E '/(libc|libm|libdl|libpthread|librt|libresolv|libutil|ld-linux-x86-64)\.so' \
  | while read -r lib; do
        cp -L "${lib}" "${LIB_DIR}/"
        echo ">> x86_64 fallback library: $(basename "${lib}")"
    done

DEBIAN_FRONTEND=noninteractive apt-get purge -y binutils
DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge
rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/*

echo ">> wine reduced to: $(du -sh "${WINE}" | cut -f1) (x86_64 loader, WoW64)"
