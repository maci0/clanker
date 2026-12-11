#!/usr/bin/env bash
# Bootstrap a fresh clone to a runnable build, in one command.
#
# The order below is load-bearing and was tribal knowledge until now:
# `zig build --fetch=all` extracts the pinned vaxis/zwasm trees WITHOUT
# configuring or compiling, `scripts/apply-patches.sh` re-applies
# patches/*.patch to them, and only then does any compile succeed. Run the
# two the other way round and apply-patches.sh refuses with "no <hash> tree
# under ..."; skip them and `zig build` refuses at configure time naming the
# missing patch. Both failure messages are loud, but a first-time
# contributor has to have read two sections of prose to know which of six
# commands to type.
#
# Usage: scripts/setup.sh
#   Requires: zig, git, patch. Bun and python3 are checked too and reported
#   as missing rather than fatal: `zig build` and `zig build tools` need
#   neither, but `zig build test` drives the JS suites with bun. shellcheck,
#   yamllint and ruff are reported the same way for scripts/verify.sh.
#   Runs from the repository root; pass the path if invoked elsewhere.
set -euo pipefail
cd "$(dirname "$0")/.."

missing=0
need() {
    if command -v "$1" >/dev/null 2>&1; then
        printf '  ok   %s (%s)\n' "$1" "$(command -v "$1")"
    else
        printf '  MISS %s\n' "$1" >&2
        missing=1
    fi
}

echo "== toolchain =="
need zig
need git
need patch
# python3 and bun do not gate the build, so they are reported without being
# counted against `missing`; the test step is what needs them.
for tool in python3 bun; do
    if command -v "$tool" >/dev/null 2>&1; then
        printf '  ok   %s (%s)\n' "$tool" "$(command -v "$tool")"
    else
        printf '  --   %s not found: needed by the test step, not by the build\n' "$tool" >&2
    fi
done
# The shell/YAML/Python linters gate only the full pre-push check
# (scripts/verify.sh), which exits 1 without them; say so here, at setup
# time, instead of leaving the first verify run to name them one by one.
for tool in shellcheck yamllint ruff; do
    if command -v "$tool" >/dev/null 2>&1; then
        printf '  ok   %s (%s)\n' "$tool" "$(command -v "$tool")"
    else
        printf '  --   %s not found: needed by scripts/verify.sh (full CI parity), not by the build\n' "$tool" >&2
    fi
done
if [ "$missing" -ne 0 ]; then
    echo >&2
    echo "setup: install the missing tools above, then run this again" >&2
    echo "setup: requirements are listed in CONTRIBUTING.md" >&2
    exit 1
fi

# Same pin the CI workflow and the pre-commit hook read (CONTRIBUTING.md
# spells the exact release; the hook refuses a `zig fmt` from any other one
# because it would rewrite files to that version's canonical form). This now
# refuses rather than warns, because every compile step below reached the same
# refusal at configure time and printed its message anyway: a warning that is
# followed by a hard error two lines later is a warning nobody reads. Taking a
# newer patch release is a deliberate bump of `minimum_zig_version`, which
# CI installs from this same field.
required_zig=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon | head -n1)
have_zig=$(zig version)
case "$have_zig" in
    "$required_zig") ;;
    *)
        echo "setup: zig on PATH is $have_zig, build.zig.zon pins $required_zig" >&2
        echo "setup: install that release (CI installs exactly it); a different one" >&2
        echo "setup: compiles the same tree differently" >&2
        exit 1
        ;;
esac

echo
echo "== fetch dependencies =="
# --fetch=all extracts without compiling. build.zig's configure-time patch
# gate and apply-patches.sh both need the trees on disk first, so this has
# to precede the patch step and any compile.
zig build --fetch=all

echo
echo "== apply patches/*.patch =="
./scripts/apply-patches.sh

echo
echo "== build =="
zig build
zig build tools

# The build and the test suite need none of these, but the JavaScript half of
# the contributor loop does: `bun run lint`, `bun run css:build` and the
# pre-commit hook's JS check all resolve packages out of node_modules, and a
# fresh clone has none, so each of them fails with a bare "Cannot find package"
# several steps into a loop nobody had been told was incomplete. A failure
# here is reported rather than fatal: the build above is already usable, and a
# machine without the registry should still end up with a working binary.
echo
echo "== JavaScript dev dependencies =="
if command -v bun >/dev/null 2>&1; then
    if ! bun install --frozen-lockfile; then
        echo "setup: warning: bun install failed; 'bun run lint' and the pre-commit" >&2
        echo "setup: hook's JS check need 'bun install --frozen-lockfile' to have run" >&2
    fi
else
    echo "setup: bun not found; skipping. 'bun run lint', 'bun run css:build' and" >&2
    echo "setup: the pre-commit hook's JS check need it (see CONTRIBUTING.md)" >&2
fi

cat <<'EOF'

setup: a runnable build is in place.

Next:
  zig build test              full suite (Zig + JS), minutes
  zig build test -Dtest-filter="<substring>"   one test, seconds
  zig build quick-check       fmt check + host compile, no tests
  scripts/verify.sh           everything CI checks, before a push
  ./zig-out/bin/clanker init  create local state/
  ./zig-out/bin/clanker setup guided first run: config, keys, tools

Enable the pre-commit hooks once per clone:
  git config core.hooksPath .githooks
EOF
