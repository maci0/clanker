#!/usr/bin/env bash
# Fetches the WASI-sandboxed CPython interpreter the `kernel` tool uses
# (agent.kernel in config.toml). Not run by `zig build`: this pulls ~25 MB
# over the network, and not every checkout uses the kernel tool. Run once:
#     ./scripts/setup-python-wasi.sh
#
# Idempotent: skips the download if the pinned version is already present
# and its checksum matches.
set -euo pipefail

release_tag='python/3.12.0+20231211-040d5a6'
archive='python-3.12.0-wasi-sdk-20.0.tar.gz'
sha256='6c1cddbb69ae09e87eee2906bdc70539bff5f2969818a6f8457d4e6a6eb67d4d'
url="https://github.com/vmware-labs/webassembly-language-runtimes/releases/download/${release_tag//+/%2B}/${archive}"

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dest="${repo_root}/vendor/python-wasi"
wasm_binary="${dest}/bin/python-3.12.0.wasm"
# Records the archive checksum the current extraction came from, so a
# re-run against a moved pin refuses instead of silently keeping the old
# interpreter under the new pin's name.
stamp="${dest}/.pinned-sha256"

# sha256sum is GNU coreutils; macOS ships the Perl Digest::SHA shasum instead,
# with the same --check/--status interface and <hash>  <file> input format, so
# pick whichever exists rather than requiring the GNU tool on a macOS checkout.
if command -v sha256sum >/dev/null 2>&1; then
    check_cmd=(sha256sum --check --status)
elif command -v shasum >/dev/null 2>&1; then
    check_cmd=(shasum -a 256 --check --status)
else
    echo "setup-python-wasi: sha256sum (Linux) or shasum (macOS) is required" >&2
    exit 1
fi

verify() {
    printf '%s  %s\n' "$sha256" "$1" | "${check_cmd[@]}"
}

if [ -f "$wasm_binary" ]; then
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$sha256" ]; then
        echo "already present: $wasm_binary"
        exit 0
    fi
    echo "setup-python-wasi: $wasm_binary exists but was not installed from the pinned archive" >&2
    echo "setup-python-wasi: (missing or stale $stamp; the pin is ${release_tag})" >&2
    echo "setup-python-wasi: remove $dest and re-run to install the pinned release" >&2
    exit 1
fi

command -v tar >/dev/null || { echo "setup-python-wasi: tar is required" >&2; exit 1; }
# curl fetches the archive below, so it is checked with tar rather than
# discovered at the fetch: a missing curl used to die there as a bare
# `command not found` (127) after the scratch dir was already created.
command -v curl >/dev/null || { echo "setup-python-wasi: curl is required (Debian/Ubuntu: apt install curl; macOS: ships it)" >&2; exit 1; }

# Not `mktemp -d` with no template: that lands in $TMPDIR, a tmpfs on a stock
# Linux box, and this script's payload is a ~25 MB archive plus its extraction.
# Staging it in RAM is what the project rule in AGENTS.md rules out, and the
# same reason scripts/verify-backup.sh stages beside the store. Scratch goes
# under the gitignored .scratch/ at the project root; CLANKER_SCRATCH_DIR
# overrides it.
scratch_root="${CLANKER_SCRATCH_DIR:-$repo_root/.scratch}"
mkdir -p "$scratch_root"
work="$(mktemp -d "$scratch_root/python-wasi.XXXXXXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "fetching $archive ..."
curl -fsSL -o "$work/$archive" "$url"

echo "verifying checksum ..."
if ! verify "$work/$archive"; then
    echo "setup-python-wasi: checksum mismatch for $archive" >&2
    exit 1
fi

mkdir -p "$dest"
tar xzf "$work/$archive" -C "$dest"
printf '%s\n' "$sha256" > "$stamp"

echo "installed: $wasm_binary"
echo "set [kernel] enabled = true in config.local.toml to use it"
