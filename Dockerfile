# Tribes 2 (2001) dedicated server: stock Sierra build + the TribesNEXT 2025 QOL
# preview patch, running under Wine.
#
#   base game : https://www.the-construct.net/downloads/tribes2/tribes2gsi.exe
#   patch     : https://www.tribesnext.com/files/TribesNEXT_20250922_preview.exe
#   game exe  : $WINEPREFIX/drive_c/Dynamix/Tribes2/GameData/Tribes2.exe
#
# Build (classic builder is fine; no BuildKit features are used). The two
# installers are fetched and deleted inside their own RUN, so neither the
# 564 MB CD image nor the patcher ends up in a layer:
#
#   docker build -t tribes2-dedicated-server .
#
# To avoid re-downloading the big one on every rebuild, serve a local copy:
#   docker build --build-arg BASE_INSTALLER_URL=http://host:8000/tribes2gsi.exe .
#
# This is a *server* image: it renders nothing and plays nothing, so the 32-bit
# GL and audio userspace a client image needs is deliberately absent. Wine still
# wants a display to initialise its driver, so the entrypoint starts a private
# Xvfb; that is the only concession to graphics here.
#
# Nothing is persisted. Prefs are regenerated from the environment on every
# start (see docker/entrypoint.sh), so a container is fully described by its
# `docker run` flags.

ARG DEBIAN_TAG=bookworm-20260713-slim
FROM debian:${DEBIAN_TAG}

# WineHQ stable for bookworm. Pinned: winehq-stable pulls its wine-stable /
# wine-stable-i386 / wine-stable-amd64 deps at the exact same version.
ARG WINE_VERSION=11.0.0.0~bookworm-1
# Tribes 2 is a 32-bit game, so the prefix is win32 and the i386 Wine packages
# are mandatory. Override with --build-arg WINEARCH=win64 to use WoW64 instead.
ARG WINEARCH=win32

ENV WINEPREFIX=/opt/tribes2/prefix \
    WINEARCH=${WINEARCH} \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES=mscoree=d;mshtml=d \
    GAME_DIR=/opt/tribes2/prefix/drive_c/Dynamix/Tribes2

# Wine, a virtual framebuffer, and 7z (the TribesNEXT patcher's payload is
# unpacked with it when the installer misbehaves -- see apply-tribesnext.sh).
# --no-install-recommends is deliberately NOT used for winehq-stable: the
# recommends are what pull in the i386 halves.
RUN set -eux; \
    dpkg --add-architecture i386; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl gpg xvfb xauth procps p7zip-full; \
    install -d -m 0755 /etc/apt/keyrings; \
    curl -fsSL https://dl.winehq.org/wine-builds/winehq.key \
        | gpg --dearmor -o /etc/apt/keyrings/winehq-archive.gpg; \
    printf '%s\n' \
        'deb [signed-by=/etc/apt/keyrings/winehq-archive.gpg] https://dl.winehq.org/wine-builds/debian/ bookworm main' \
        > /etc/apt/sources.list.d/winehq.list; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        winehq-stable="${WINE_VERSION}"; \
    rm -rf /var/lib/apt/lists/*

# Wine refuses to behave sanely as root, so everything below runs unprivileged.
# uid 1000 keeps bind-mounted mod directories writable without extra fiddling.
RUN set -eux; \
    useradd -m -u 1000 -s /bin/bash wineuser; \
    install -d -o wineuser -g wineuser /opt/tribes2

COPY docker/fetch-installer.sh docker/install-base-game.sh \
     docker/apply-tribesnext.sh docker/entrypoint.sh \
     /usr/local/bin/
RUN chmod +x /usr/local/bin/fetch-installer.sh \
             /usr/local/bin/install-base-game.sh \
             /usr/local/bin/apply-tribesnext.sh \
             /usr/local/bin/entrypoint.sh

USER wineuser
ENV HOME=/home/wineuser

# Create the prefix up front so a failure here is distinguishable from a
# failure in the (much slower) install step.
RUN xvfb-run -a wineboot --init && wineserver -w

# The stock game. Neither half of tribes2gsi.exe installs unattended on its own;
# install-base-game.sh explains why and drives both. It also asserts the result
# is build 25034, which is what the patch below expects.
#
# Two sources for the same 564 MB file: the-construct is the canonical one, but
# it answers some cloud egress ranges (GitHub Actions runners included) with a
# 403, so the tribes2.net depot backs it up. Set BASE_INSTALLER_URL to a local
# copy to iterate without re-downloading.
ARG BASE_INSTALLER_URL=https://www.the-construct.net/downloads/tribes2/tribes2gsi.exe
ARG BASE_INSTALLER_MIRROR_URL=https://depot.tribes2.net/legacy/tribes2gsi.exe
RUN set -eu; \
    fetch-installer.sh /tmp/tribes2gsi.exe 500000000 \
        "${BASE_INSTALLER_URL}" ${BASE_INSTALLER_MIRROR_URL:+"${BASE_INSTALLER_MIRROR_URL}"}; \
    xvfb-run -a install-base-game.sh /tmp/tribes2gsi.exe; \
    wineserver -w; \
    rm -f /tmp/tribes2gsi.exe

# The TribesNEXT 2025 QOL preview patch, verified file-by-file against what the
# patcher ships -- a half-applied patch is its documented failure mode.
ARG PATCH_URL=https://www.tribesnext.com/files/TribesNEXT_20250922_preview.exe
RUN set -eu; \
    fetch-installer.sh /tmp/tribesnext.exe 5000000 "${PATCH_URL}"; \
    xvfb-run -a apply-tribesnext.sh /tmp/tribesnext.exe; \
    wineserver -w; \
    rm -f /tmp/tribesnext.exe

# A dedicated server never shows the EULA or the player-select screen, but
# console_start.cs execs prefs/ClientPrefs.cs unconditionally and the shipped
# boot path is happier when these exist. Server-side prefs are *not* baked in --
# entrypoint.sh writes prefs/serverPrefs.cs from the environment at every start.
RUN printf '%s\n' \
        '// Written at build time by the Dockerfile; server config lives in serverPrefs.cs.' \
        '$pref::AcceptedEULA = 1;' \
        '$pref::Player0 = "Player\tHuman Male\tbaseb\tMale1";' \
        '$pref::Player::Count = 1;' \
        '$pref::Player::Current = "0";' \
        > "${GAME_DIR}/GameData/base/prefs/ClientPrefs.cs"

# Display for the private Xvfb the entrypoint starts.
ENV DISPLAY=:99

# Game traffic (UDP) and the engine's telnet console (TCP). Both are settable
# with GAME_PORT / TELNET_PORT; these are the defaults.
EXPOSE 28000/udp
EXPOSE 2323/tcp

WORKDIR /opt/tribes2/prefix/drive_c/Dynamix/Tribes2/GameData
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
