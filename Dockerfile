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
# GL and audio userspace a client image needs is deliberately absent, and Wine
# is reduced to its 32-bit half (see docker/install-wine.sh). Wine still wants a
# display to initialise its driver -- the game exits immediately without one --
# so the entrypoint starts a private Xvfb; that is the only nod to graphics.
#
# Two stages, purely so the runtime image never carries build tooling: curl and
# gpg (fetching installers and the WineHQ key), p7zip-full (the patcher's
# fallback unpack) and binutils (the strip) all stay in the builder. The final
# stage installs the same pinned Wine and copies the finished prefix across.
#
# Nothing is persisted. Prefs are regenerated from the environment on every
# start (see docker/entrypoint.sh), so a container is fully described by its
# `docker run` flags.

ARG DEBIAN_TAG=bookworm-20260713-slim

# ---------------------------------------------------------------------------
# builder: install Wine, install the game, apply the patch.
# ---------------------------------------------------------------------------
FROM debian:${DEBIAN_TAG} AS builder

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
# runtime: same Wine, the finished prefix, and nothing that only the build used.
# ---------------------------------------------------------------------------
FROM debian:${DEBIAN_TAG}

ARG WINE_VERSION=11.0.0.0~bookworm-1
ARG WINEARCH=win32

ENV WINEPREFIX=/opt/tribes2/prefix \
    WINEARCH=${WINEARCH} \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES=mscoree=d;mshtml=d \
    GAME_DIR=/opt/tribes2/prefix/drive_c/Dynamix/Tribes2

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

RUN set -eux; \
    useradd -m -u 1000 -s /bin/bash wineuser; \
    install -d -o wineuser -g wineuser /opt/tribes2

COPY docker/entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/entrypoint.sh

USER wineuser
ENV HOME=/home/wineuser

# The booted prefix, the installed game and the applied patch, in one layer.
COPY --from=builder --chown=wineuser:wineuser \
     /opt/tribes2/prefix /opt/tribes2/prefix

# Display for the private Xvfb the entrypoint starts.
ENV DISPLAY=:99

# Game traffic (UDP) and the engine's telnet console (TCP). Both are settable
# with GAME_PORT / TELNET_PORT; these are the defaults.
EXPOSE 28000/udp
EXPOSE 2323/tcp

WORKDIR /opt/tribes2/prefix/drive_c/Dynamix/Tribes2/GameData
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
