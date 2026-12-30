#!/usr/bin/env bash
# Extract the pinned dependency trees, then apply patches/*.patch to them.
#
# One transitive dependency is a git fetch from codeberg.org, which refuses
# some requests. `zig build --fetch=all` keeps what it already fetched and does
# not retry, so retry it here. Zig checks every tree against its pinned hash.
#
# Usage: scripts/fetch-deps.sh
# Exit 1: still failing after the last attempt, or a patch did not apply.
set -euo pipefail
cd "$(dirname "$0")/.."

attempts=5
for ((attempt = 1; ; attempt++)); do
    if zig build --fetch=all; then break; fi
    if [ "$attempt" -ge "$attempts" ]; then
        echo "fetch-deps: zig build --fetch=all failed $attempts times" >&2
        exit 1
    fi
    echo "fetch-deps: attempt $attempt of $attempts failed; retrying in $((attempt * 5))s" >&2
    sleep $((attempt * 5))
done
./scripts/apply-patches.sh
