#!/usr/bin/env bash
# Download an installer, trying each URL in turn, and refuse anything that is
# obviously not the installer.
#
# Usage: fetch-installer.sh <output-path> <min-bytes> <url> [url ...]
#
# Both mirrors sit behind Cloudflare and the-construct returns 403 to some cloud
# egress ranges -- GitHub Actions runners among them -- while serving the file
# happily to a home connection. So a failed download here is normal and not a
# reason to stop; only running out of URLs is.
#
# The size floor matters as much as the fallback: a host that answers a blocked
# request with a courtesy HTML page returns 200, and `curl -f` has nothing to
# object to. Without the floor that page would be handed to Wine as a Windows
# installer, and the failure would surface much later and much less clearly.
set -euo pipefail

OUT="${1:?usage: fetch-installer.sh <output> <min-bytes> <url> [url ...]}"
MIN="${2:?missing minimum size in bytes}"
shift 2
[ "$#" -gt 0 ] || { echo "!! no URLs given" >&2; exit 1; }

for url in "$@"; do
    echo ">> fetching ${url}"
    if ! curl -fL --retry 3 --retry-delay 5 --connect-timeout 30 \
              -o "$OUT" "$url"; then
        echo ">> ${url} failed to download"
        continue
    fi
    size="$(stat -c %s "$OUT" 2>/dev/null || echo 0)"
    if [ "$size" -lt "$MIN" ]; then
        echo ">> ${url} returned ${size} bytes, expected at least ${MIN}" \
             "-- probably an error page, not the installer"
        rm -f "$OUT"
        continue
    fi
    echo ">> got $(( size / 1048576 )) MiB from ${url}"
    exit 0
done

echo "!! every source failed; tried: $*" >&2
exit 1
