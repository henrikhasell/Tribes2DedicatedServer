# check=skip=FromPlatformFlagConstDisallowed
# (The amd64 pins are deliberate: the game installers and box64's cross-compile
# run on amd64 whatever the target is.)
#
# Tribes 2 (2001) dedicated server: stock Sierra build + the TribesNEXT 2025 QOL
# preview patch, running under Wine.
#
#   base game : https://www.the-construct.net/downloads/tribes2/tribes2gsi.exe
#   patch     : https://www.tribesnext.com/files/TribesNEXT_20250922_preview.exe
#   game exe  : $WINEPREFIX/drive_c/Dynamix/Tribes2/GameData/Tribes2.exe
#
# Build with BuildKit (the default builder), which picks the runtime stage for
# the target architecture. The two installers are fetched and deleted inside
# their own RUN, so neither the 564 MB CD image nor the patcher ends up in a
# layer:
#
#   docker build -t tribes2-dedicated-server .
#
# For arm64 (a Raspberry Pi 4, say), from an amd64 machine with QEMU binfmt:
#
#   docker buildx build --platform linux/arm64 -t tribes2-dedicated-server:arm64 .
#
# The game is installed by an amd64 stage on every platform, since the
# installers have to run under Wine. On arm64 the server then runs x86_64 Wine
# under box64, see the runtime-arm64 stage.
#
# To avoid re-downloading the big one on every rebuild, serve a local copy:
#   docker build --build-arg BASE_INSTALLER_URL=http://host:8000/tribes2gsi.exe .
#
# This is a *server* image: it renders nothing and plays nothing, so the 32-bit
# GL and audio userspace a client image needs is deliberately absent, and Wine
# is reduced to its 32-bit half (see docker/install-wine.sh). Wine still wants a
# display to initialise its driver -- the game exits immediately without one --
# so the entrypoint starts a private Xvfb; that is the only nod to graphics.
#
# Several stages, so the runtime image never carries build tooling: curl and
# gpg (fetching installers and the WineHQ key), p7zip-full (the patcher's
# fallback unpack) and binutils (the strip) all stay in the builder. The
# runtime stage installs the same pinned Wine (runtime-amd64), or box64 and the
# x86_64 build of that Wine (runtime-arm64), and the final stage copies the
# finished prefix across.
#
# Nothing is persisted. Prefs are regenerated from the environment on every
# start (see docker/entrypoint.sh), so a container is fully described by its
# `docker run` flags.

ARG DEBIAN_TAG=bookworm-20260713-slim
# Set by BuildKit to the architecture being built; selects the runtime stage.
ARG TARGETARCH

# ---------------------------------------------------------------------------
# builder: install Wine, install the game, apply the patch.
# Always amd64: the prefix it makes is the same data on every platform.
# ---------------------------------------------------------------------------
FROM --platform=linux/amd64 debian:${DEBIAN_TAG} AS builder

# WineHQ stable for bookworm. Pinned: winehq-stable pulls its wine-stable /
# wine-stable-i386 / wine-stable-amd64 deps at the exact same version, and the
# final stage must install this same version -- the prefix built here is copied
# forward, so its PE builtins have to match the Wine that will run them.
ARG WINE_VERSION=11.0.0.0~bookworm-1
# Tribes 2 is a 32-bit game, so the prefix is win32 and the i386 Wine packages
# are mandatory. Override with --build-arg WINEARCH=win64 to use WoW64 instead.
ARG WINEARCH=win32

ENV WINEPREFIX=/opt/tribes2/prefix \
    WINEARCH=${WINEARCH} \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES=mscoree=d;mshtml=d \
    GAME_DIR=/opt/tribes2/prefix/drive_c/Dynamix/Tribes2

# The WineHQ apt repo, plus the tools only the build needs. 7z is here for the
# TribesNEXT patcher's payload, which apply-tribesnext.sh unpacks by hand when
# the installer misbehaves.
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
        > /etc/apt/sources.list.d/winehq.list

COPY docker/install-wine.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/install-wine.sh \
    && install-wine.sh "${WINE_VERSION}"

# Wine refuses to behave sanely as root, so everything below runs unprivileged.
# uid 1000 keeps bind-mounted mod directories writable without extra fiddling.
RUN set -eux; \
    useradd -m -u 1000 -s /bin/bash wineuser; \
    install -d -o wineuser -g wineuser /opt/tribes2

COPY docker/fetch-installer.sh docker/install-base-game.sh \
     docker/apply-tribesnext.sh \
     /usr/local/bin/
RUN chmod +x /usr/local/bin/fetch-installer.sh \
             /usr/local/bin/install-base-game.sh \
             /usr/local/bin/apply-tribesnext.sh

USER wineuser
ENV HOME=/home/wineuser

# Create the prefix up front so a failure here is distinguishable from a
# failure in the (much slower) install step. `wine wineboot` rather than plain
# `wineboot`, because that packaged symlink points at the 64-bit loader and so
# would bypass the 32-bit shim install-wine.sh put on the PATH.
RUN xvfb-run -a wine wineboot --init && wineserver -w

# The stock game. Neither half of tribes2gsi.exe installs unattended on its own;
# install-base-game.sh explains why and drives both. It also asserts the result
# is build 25034, which is what the patch below expects.
#
# Two sources for the same 564 MB file: the-construct is the canonical one, but
# it answers some cloud egress ranges (GitHub Actions runners included) with a
# 403, so the tribes2.net depot backs it up. Set BASE_INSTALLER_URL to a local
# copy to iterate without re-downloading.
#
# The client-only assets are dropped in this same RUN, because deleting them in
# a later layer would whiteout rather than reclaim. They are removed by content,
# not by name: skins.vl2 and textures.vl2 hold nothing but .png/.bm8/.ifl/.dml
# image data, and a dedicated server rasterizes nothing. Verified by smoke test.
# Note that the two archives which *sound* client-side are not touched --
# TR2final105-client.vl2 carries scripts the server needs, and removing it stops
# Tribes2.exe from starting at all.
ARG BASE_INSTALLER_URL=https://www.the-construct.net/downloads/tribes2/tribes2gsi.exe
ARG BASE_INSTALLER_MIRROR_URL=https://depot.tribes2.net/legacy/tribes2gsi.exe
ARG SLIM_ASSETS=1
RUN set -eu; \
    fetch-installer.sh /tmp/tribes2gsi.exe 500000000 \
        "${BASE_INSTALLER_URL}" ${BASE_INSTALLER_MIRROR_URL:+"${BASE_INSTALLER_MIRROR_URL}"}; \
    xvfb-run -a install-base-game.sh /tmp/tribes2gsi.exe; \
    wineserver -w; \
    rm -f /tmp/tribes2gsi.exe; \
    if [ "${SLIM_ASSETS}" = "1" ]; then \
        cd "${GAME_DIR}"; \
        before="$(du -sm . | cut -f1)"; \
        rm -f GameData/base/textures.vl2 \
              GameData/base/skins.vl2 \
              GameData/base/voice.vl2 \
              GameData/base/audio.vl2 \
              GameData/base/textures/T2IntroC15.avi; \
        rm -rf Manual; \
        echo ">> dropped client-only assets: ${before} MB -> $(du -sm . | cut -f1) MB"; \
    fi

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

# ---------------------------------------------------------------------------
# runtime-amd64: the same 32-bit Wine the builder used.
# ---------------------------------------------------------------------------
FROM debian:${DEBIAN_TAG} AS runtime-amd64

ARG WINE_VERSION=11.0.0.0~bookworm-1
ARG WINEARCH=win32

# The prefix's architecture; set here, not in the final stage, because the
# arm64 runtime's WoW64 Wine refuses WINEARCH=win32 outright.
ENV WINEARCH=${WINEARCH}

# The repo definition is copied rather than re-fetched, which is what keeps curl
# and gpg out of this stage.
COPY --from=builder /etc/apt/keyrings/winehq-archive.gpg /etc/apt/keyrings/
COPY --from=builder /etc/apt/sources.list.d/winehq.list /etc/apt/sources.list.d/
COPY docker/install-wine.sh /usr/local/bin/

RUN set -eux; \
    dpkg --add-architecture i386; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates xvfb xauth procps; \
    chmod +x /usr/local/bin/install-wine.sh; \
    install-wine.sh "${WINE_VERSION}"

# ---------------------------------------------------------------------------
# box64: x86_64 emulator for the arm64 image, cross-compiled on amd64.
# ---------------------------------------------------------------------------
FROM --platform=linux/amd64 debian:${DEBIAN_TAG} AS box64

# Pinned to a release tag. ARM64 is the generic target: it runs on the Cortex-A53
# and A72 of Pi-class boards as well as on newer cores, where a board-specific
# target would assume CPU features the older ones lack. ARM64 turns the dynarec
# on. BOX32 (32-bit Linux programs) is off: the game's 32-bit code runs through
# Wine's WoW64, which needs only box64.
ARG BOX64_VERSION=v0.4.4

# The install also leaves desktop and shell helpers nothing here uses, which go.
# Its binfmt.d entry stays as a record; a container cannot register it, so the
# wrappers in runtime-arm64 call box64 directly.

RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates git cmake make python3 \
        gcc-aarch64-linux-gnu g++-aarch64-linux-gnu libc6-dev-arm64-cross; \
    git clone --depth 1 --branch "${BOX64_VERSION}" \
        https://github.com/ptitSeb/box64 /src/box64; \
    cmake -S /src/box64 -B /src/build \
        -D CMAKE_SYSTEM_NAME=Linux \
        -D CMAKE_SYSTEM_PROCESSOR=aarch64 \
        -D CMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
        -D CMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
        -D CMAKE_BUILD_TYPE=RelWithDebInfo \
        -D ARM64=ON -D BOX32=OFF; \
    make -C /src/build -j"$(nproc)"; \
    make -C /src/build install DESTDIR=/out; \
    aarch64-linux-gnu-strip --strip-debug /out/usr/local/bin/box64; \
    rm -rf /out/usr/local/share/applications /out/usr/local/bin/box64-configurator \
           /out/usr/local/bin/box64-bash /out/usr/local/bin/box64-python \
           /out/usr/local/share/box64

# ---------------------------------------------------------------------------
# wine-wow64: x86_64 Wine for the arm64 image, unpacked where it can run.
# ---------------------------------------------------------------------------
FROM --platform=linux/amd64 debian:${DEBIAN_TAG} AS wine-wow64

ARG WINE_VERSION=11.0.0.0~bookworm-1

COPY --from=builder /etc/apt/keyrings/winehq-archive.gpg /etc/apt/keyrings/
COPY --from=builder /etc/apt/sources.list.d/winehq.list /etc/apt/sources.list.d/
COPY docker/install-wine-wow64.sh /usr/local/bin/

RUN set -eux; \
    dpkg --add-architecture i386; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates xvfb xauth; \
    chmod +x /usr/local/bin/install-wine-wow64.sh; \
    install-wine-wow64.sh "${WINE_VERSION}" /opt/box64-libs

# The arm64 image's own prefix. This Wine runs only in WoW64 mode, which
# refuses a win32 prefix like the builder's, so it boots a 64-bit one here,
# natively and with the Wine that will run it. The installed game is then
# copied in from the builder (prefix-arm64 below): Tribes 2 runs from its own
# folder and needs nothing the installers put in the registry.
RUN set -eux; \
    useradd -m -u 1000 -s /bin/bash wineuser; \
    install -d -o wineuser -g wineuser /opt/tribes2

USER wineuser
ENV HOME=/home/wineuser \
    WINEPREFIX=/opt/tribes2/prefix \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES=mscoree=d;mshtml=d

RUN xvfb-run -a /opt/wine-stable/bin/wine wineboot --init \
    && /opt/wine-stable/bin/wineserver -w

# ---------------------------------------------------------------------------
# prefix: the finished prefix for each architecture. amd64 uses the builder's
# own; arm64 has the WoW64 one above, with the builder's game folder in it.
# ---------------------------------------------------------------------------
FROM builder AS prefix-amd64

FROM wine-wow64 AS prefix-arm64
COPY --from=builder --chown=wineuser:wineuser \
     /opt/tribes2/prefix/drive_c/Dynamix /opt/tribes2/prefix/drive_c/Dynamix

FROM prefix-${TARGETARCH} AS prefix

# ---------------------------------------------------------------------------
# runtime-arm64: box64 running the x86_64 Wine above, in WoW64 mode.
# ---------------------------------------------------------------------------
FROM debian:${DEBIAN_TAG} AS runtime-arm64

# The arm64 builds of the libraries box64 wraps for Wine: it calls these in
# place of the x86_64 ones, which is most of why emulated Wine is usable. X11
# is here for winex11.drv and the private Xvfb, FreeType and Fontconfig for
# Wine's font setup, GnuTLS for secur32/bcrypt.
RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates xvfb xauth procps \
        libfreetype6 libfontconfig1 libgnutls30 \
        libx11-6 libxext6 libxrender1 libxrandr2 libxi6 libxcursor1 \
        libxinerama1 libxcomposite1 libxfixes3 libxxf86vm1; \
    rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/*

# The x86_64 fallback libraries first, so that box64's own copies of any
# library both provide win.
COPY --from=wine-wow64 /opt/box64-libs/ /usr/lib/box64-x86_64-linux-gnu/
COPY --from=box64 /out/ /
COPY --from=wine-wow64 /opt/wine-stable /opt/wine-stable

# Everything calls plain `wine` and `wineserver`, as on amd64. Without binfmt
# they have to name box64 themselves. Processes Wine starts from there
# (wineserver, a wineboot) are x86_64 too, and box64 runs those itself.
RUN set -eux; \
    for bin in wine wineserver; do \
        printf '%s\n' '#!/bin/sh' "exec /usr/local/bin/box64 /opt/wine-stable/bin/${bin} \"\$@\"" \
            > "/usr/local/bin/${bin}"; \
        chmod +x "/usr/local/bin/${bin}"; \
    done; \
    box64 --version

# No banner on every process Wine starts. STRONGMEM emulates x86's stricter
# memory ordering where Wine's threads need it: box64's documentation gives it
# for Pi 4 and Pi 5 to stop Wine hanging. Set it to 0 to trade that for speed.
ENV BOX64_NOBANNER=1 \
    BOX64_LOG=0 \
    BOX64_DYNAREC_STRONGMEM=1

# ---------------------------------------------------------------------------
# final: the finished prefix on top of the runtime for this architecture, and
# nothing that only the build used.
# ---------------------------------------------------------------------------
FROM runtime-${TARGETARCH}

ENV WINEPREFIX=/opt/tribes2/prefix \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES=mscoree=d;mshtml=d \
    GAME_DIR=/opt/tribes2/prefix/drive_c/Dynamix/Tribes2

RUN set -eux; \
    useradd -m -u 1000 -s /bin/bash wineuser; \
    install -d -o wineuser -g wineuser /opt/tribes2

COPY docker/entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/entrypoint.sh

USER wineuser
ENV HOME=/home/wineuser

# The booted prefix, the installed game and the applied patch, in one layer.
COPY --from=prefix --chown=wineuser:wineuser \
     /opt/tribes2/prefix /opt/tribes2/prefix

# Display for the private Xvfb the entrypoint starts.
ENV DISPLAY=:99

# Game traffic (UDP) and the engine's telnet console (TCP). Both are settable
# with GAME_PORT / TELNET_PORT; these are the defaults.
EXPOSE 28000/udp
EXPOSE 2323/tcp

WORKDIR /opt/tribes2/prefix/drive_c/Dynamix/Tribes2/GameData
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
