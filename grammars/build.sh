#!/usr/bin/env bash
# Build the tree-sitter grammars ast-grep needs for languages it does not ship.
#
# ast-grep has no Zig parser, so structural search over this project's own
# source is impossible without one. This compiles tree-sitter-zig into a shared
# library and drops it where sgconfig.yml expects it. The .so is a build
# artifact: it is not committed, and this script is how you get it back.
#
# Usage: grammars/build.sh [zig]
set -euo pipefail

OUT_DIR="${CLANKER_GRAMMAR_DIR:-$(cd "$(dirname "$0")" && pwd)}"
# XDG, falling back to the same ~/.cache every other script in this repo uses
# (scripts/verify-goal.sh reads XDG_CACHE_HOME first); a bare `$HOME/.cache`
# ignores a set XDG_CACHE_HOME and clones into a second copy of the source.
SRC_DIR="${CLANKER_GRAMMAR_SRC_DIR:-${XDG_CACHE_HOME:-${HOME:?set HOME, XDG_CACHE_HOME or CLANKER_GRAMMAR_SRC_DIR}/.cache}/clanker-grammars}"
REPO_ZIG="https://github.com/tree-sitter-grammars/tree-sitter-zig.git"
# Master tip that the 0.17-dev patch applies against (not crates.io 1.1.2).
# Full SHA required: short form is not a fetchable remote ref.
REF_ZIG="6479aa13f32f701c383083d8b28360ebd682fb7d"
PATCH="$OUT_DIR/0001-zig-0.17-dev-support.patch"

lang="${1:-zig}"
[ "$lang" = "zig" ] || { printf 'error: only zig is supported so far\n' >&2; exit 1; }

command -v cc >/dev/null || { printf 'error: a C compiler is required\n' >&2; exit 1; }
command -v git >/dev/null || { printf 'error: git is required to fetch tree-sitter-zig\n' >&2; exit 1; }
# tree-sitter regenerates the parser after the patch below, so it gates the
# whole run: checked here, before the clone/fetch/reset churn, rather than
# discovered after it, when the checkout has already been rewritten and the
# patch applied and both are left behind by a missing CLI.
have_tree_sitter=0
command -v tree-sitter >/dev/null && have_tree_sitter=1
if [ -n "${TREE_SITTER_BIN:-}" ] && [ -x "${TREE_SITTER_BIN:-}" ]; then have_tree_sitter=1; fi
if [ "$have_tree_sitter" -eq 0 ]; then
  printf 'error: tree-sitter CLI required to regenerate after patch\n' >&2
  printf 'hint: put it on PATH, or set TREE_SITTER_BIN to its path\n' >&2
  exit 1
fi

mkdir -p "$OUT_DIR" "$SRC_DIR"
# Refuse to reset a checkout that is not this project's clone: the
# fetch/checkout/reset --hard/clean below rewrites whatever sits at
# $SRC_DIR/tree-sitter-zig, so a stray directory there (or a CLANKER_GRAMMAR_SRC_DIR
# pointed at another checkout) would be destroyed silently. Only the remote
# this script cloned is reset.
if [ -d "$SRC_DIR/tree-sitter-zig/.git" ] && [ "$(git -C "$SRC_DIR/tree-sitter-zig" remote get-url origin 2>/dev/null || true)" != "$REPO_ZIG" ]; then
  printf 'error: %s exists but is not a clone of %s; refusing to reset it\n' "$SRC_DIR/tree-sitter-zig" "$REPO_ZIG" >&2
  printf 'hint: point CLANKER_GRAMMAR_SRC_DIR elsewhere, or remove that directory\n' >&2
  exit 1
fi
if [ ! -d "$SRC_DIR/tree-sitter-zig/.git" ]; then
  git clone --quiet "$REPO_ZIG" "$SRC_DIR/tree-sitter-zig"
  # A failed clone (network, auth) leaves no .git behind, and `set -e` does
  # not stop on it because the clone runs as a plain statement whose failure
  # is the last command of the `if` body: the fetch/checkout/reset below then
  # die on a missing directory with nothing naming the clone as the step
  # that failed.
  [ -d "$SRC_DIR/tree-sitter-zig/.git" ] || {
    printf 'error: clone of %s did not produce %s\n' "$REPO_ZIG" "$SRC_DIR/tree-sitter-zig" >&2
    exit 1
  }
fi
git -C "$SRC_DIR/tree-sitter-zig" fetch --quiet origin
git -C "$SRC_DIR/tree-sitter-zig" checkout --quiet --detach "$REF_ZIG"
git -C "$SRC_DIR/tree-sitter-zig" reset --quiet --hard "$REF_ZIG"
git -C "$SRC_DIR/tree-sitter-zig" clean -fdq

cd "$SRC_DIR/tree-sitter-zig" || {
  printf 'error: %s is not a directory; the clone did not land\n' "$SRC_DIR/tree-sitter-zig" >&2
  exit 1
}
if [ -f "$PATCH" ]; then
  git apply --check "$PATCH"
  git apply "$PATCH"
fi

# Availability was proven above, before the checkout was touched, so one of
# these two spellings runs; the missing-CLI case cannot reach here.
if command -v tree-sitter >/dev/null; then
  tree-sitter generate
else
  "$TREE_SITTER_BIN" generate
fi

srcs=(src/parser.c)
[ -f src/scanner.c ] && srcs+=(src/scanner.c)
# `cc -shared -o zig.so` loads fine on macOS too (dlopen does not care about
# the suffix), so one name serves both claimed platforms; sgconfig.yml names
# this file. Do not "fix" it to .dylib -- nothing reads that suffix.
cc -shared -fPIC -O2 -I src "${srcs[@]}" -o "$OUT_DIR/zig.so"

printf 'built %s\n' "$OUT_DIR/zig.so"
# shellcheck disable=SC2016
printf 'check it: ast-grep run --config sgconfig.yml -l zig -p "const \$A = @import(\$B);" src/main.zig\n'
