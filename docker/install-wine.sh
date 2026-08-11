#!/usr/bin/env bash
# Install WineHQ stable and cut it down to what a 32-bit dedicated server needs.
#
# Usage: install-wine.sh <wine-version>
#
# Run by both Dockerfile stages, which is the point: the builder has to produce
# the same Wine the final image runs, because the prefix it boots is copied
# forward and the PE builtins in it must match.
#
# Assumes the WineHQ apt repo and its keyring are already in place, and that
# i386 has been added with `dpkg --add-architecture`.
#
# Three reductions happen here, all of them verified against this build:
#
#  1. The PE builtins ship with DWARF debug sections, which is most of their
#     1.5 GB. Stripping runs *before* the caller boots a prefix, because
#     wineboot copies these files into drive_c/windows -- strip afterwards and
#     the debug info is paid for twice. --strip-debug only, so export tables
#     are untouched; the cost is that winedbg has no symbols.
#  2. Tribes 2 is 32-bit, so the x86_64 PE and unix trees are dead weight --
#     but only once nothing invokes the 64-bit loader. See the shim below.
#  3. winegcc's import libraries and the Wine SDK binaries are build tooling.
set -euo pipefail

WINE_VERSION="${1:?usage: install-wine.sh <wine-version>}"
LOADER=/opt/wine-stable/lib/wine/i386-unix/wine

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    binutils \
    winehq-stable="${WINE_VERSION}" \
    libfreetype6:i386 libfontconfig1:i386 libgnutls30:i386

echo ">> wine installed: $(du -sh /opt/wine-stable | cut -f1)"

find /opt/wine-stable/lib/wine -type f \
     \( -name '*.dll' -o -name '*.exe' -o -name '*.drv' -o -name '*.sys' \
        -o -name '*.so' -o -name '*.ocx' -o -name '*.cpl' -o -name '*.acm' \) \
     -exec strip --strip-debug {} + 2>/dev/null || true

# Debian's /opt/wine-stable/bin/wine is 64-bit and drives a win32 prefix in
# new-WoW64 mode, which is why it needs the x86_64 trees at all. wine-stable-i386
# also ships a genuine 32-bit loader, and that one runs the prefix on its own.
# Fail loudly if a Wine upgrade ever moves it, rather than silently shipping an
# image whose 64-bit half has been deleted out from under the loader.
if [ ! -x "${LOADER}" ]; then
    echo "!! no 32-bit loader at ${LOADER}; Wine's layout changed" >&2
    exit 1
fi

rm -rf /opt/wine-stable/lib/wine/x86_64-windows \
       /opt/wine-stable/lib/wine/x86_64-unix
rm -f /opt/wine-stable/lib/wine/*/lib*.a
rm -f /opt/wine-stable/bin/widl /opt/wine-stable/bin/winebuild \
      /opt/wine-stable/bin/winedump /opt/wine-stable/bin/winegcc \
      /opt/wine-stable/bin/winemaker /opt/wine-stable/bin/wmc \
      /opt/wine-stable/bin/wrc /opt/wine-stable/bin/function_grep.pl

# Everything calls plain `wine`, so redirect it at the 32-bit loader here rather
# than touching the scripts. It has to exec the loader *in place*: the loader
# finds ntdll.so relative to its own directory, so a copy in bin/ dies with
# "could not load ntdll.so: /opt/wine-stable/bin/ntdll.so". /usr/local/bin
# precedes /usr/bin on the default PATH, so this shadows the packaged symlink.
printf '%s\n' '#!/bin/sh' "exec ${LOADER} \"\$@\"" > /usr/local/bin/wine
chmod +x /usr/local/bin/wine

# wineserver stays the packaged 64-bit binary: wine-stable-i386 ships no
# wineserver of its own, and a 64-bit one serves a 32-bit prefix fine.
DEBIAN_FRONTEND=noninteractive apt-get purge -y binutils
DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge
rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/*

echo ">> wine reduced to: $(du -sh /opt/wine-stable | cut -f1) (32-bit only)"
