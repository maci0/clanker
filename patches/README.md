# Local dependency patches

Patches applied to packages under `zig-pkg/` (which is gitignored and
hash-pinned in `build.zig.zon`). A fresh checkout fetches the pristine
upstream tarball, so **none of these are active until re-applied or
upstreamed**. `scripts/apply-patches.sh` is that re-application: run it
after the trees are extracted (a bare `zig build --fetch=all` extracts
without compiling) and after any later fetch of pristine trees — it is
idempotent and skips what is already applied. `build.zig` refuses to
configure against an unpatched tree (it checks one marker line per patch
in the extracted sources, so a missing patch is a loud build failure
naming this script, not a green build with the fixes compiled out);
`scripts/verify.sh` and CI run extraction + this script before any
compile for the same reason. Each entry says what breaks without it.

**The `.patch` file in this directory is the canonical record of each
change.** It must always apply with `patch -p1` to the pristine upstream
package at the pinned commit, with no other input — never treat a fork
branch as the source: branches (the `ywy50/libvaxis` ones below included)
are one-way mirrors pushed *from* these files so an upstream PR has
somewhere to come from, and nothing keeps them alive or current. If a
branch and its patch file ever disagree, the file wins; recreate the branch
by applying the file to the pinned commit and committing the result.

To verify the set is still self-contained: check out the pinned commit of
the dependency (`build.zig.zon` names it), apply every patch that targets
it in the order listed here, and `diff -r` the result's `src/` against the
`zig-pkg/` copy — it must come back empty. Get pristine sources from a git
checkout of the pinned commit, **not** from `zig fetch`: run inside this
project, `zig fetch` of the pinned URL materializes the tarball from the
already-patched `zig-pkg/` copy (the content hash is never re-verified
after extraction), so it silently returns the patched tree. Verified for
both vaxis patches against `82cec0db` on 2026-08-17.

## vaxis-sixel-graphics.patch

Target: vaxis 0.6.0 (`zig-pkg/vaxis-0.6.0-*`). Apply with `patch -p1` inside
that directory.

Adds SIXEL raster graphics to libvaxis: the capability, the encoder, and an
image lifecycle owned by the renderer. Without it the mascot has kitty
graphics and unicode half-blocks only — [ADR 0013](../docs/adrs/0013-sixel-precedes-unicode-mascot-fallback.md)
and [PRD 0036](../docs/prds/0036-sixel-mascot-rendering.md) describe why the
middle renderer is worth having: a terminal with SIXEL but not kitty can show
the real artwork in the same number of cells, where half-blocks have two
colour samples per cell.

Nothing in clanker breaks without the patch. `mascot.zig` gates every SIXEL
path behind `sixel_supported`, which is `@hasField(vaxis.Vaxis.Capabilities,
"sixel_graphics")`, so an unpatched dependency compiles the path out and the
mascot falls back to cells exactly as it did before. That is what makes a
patch (rather than a pinned fork) safe here: a fresh clone builds and passes
`zig build test` and `clanker gate` with one fewer renderer.

The e2e pty journeys (`zig build e2e`) used to be the exception, and it cost
two investigation records before anyone connected them to this paragraph. Their
shared harness *required* an answer to the sixel geometry query, which only the
patched query phase sends, and it gated its DA1 answer behind having sent that
answer — so on an unpatched dependency DA1 went unanswered too, even though it
had arrived, and both journeys failed at the handshake. Since `patches/` lands
in gitignored `zig-pkg/`, every fresh worktree is unpatched, which is why this
read first as a headless-session problem
([2026-08-22-pty-e2e-capability-queries-unanswered.md](../docs/reports/investigations/2026-08-22-pty-e2e-capability-queries-unanswered.md))
and then as a worktree problem
([2026-08-22-pty-e2e-fails-in-a-worktree.md](../docs/reports/investigations/2026-08-22-pty-e2e-fails-in-a-worktree.md)).
`answerQueries` now answers that query when it arrives and skips it when it does
not, so both journeys complete their handshake either way.

What a green `zig build e2e` on a pristine tree does **not** mean: with
`sixel_supported` false every SIXEL path is compiled out, so those journeys then
exercise strictly less than the same journeys in a patched checkout. It is not
evidence about sixel. `pty_resize_test` is the sharper case — it is the
regression test for the SIGWINCH crash that `vaxis-winch-self-pipe.patch` fixes,
so on a pristine tree it reproduces that crash and fails by design
(`error.ReplStoppedReadingTty`, whose message names this file). Run
`scripts/apply-patches.sh` before reading anything into an e2e result.

What the patch contains:

- `Capabilities.sixel_graphics`, set only when the primary device attributes
  claim attribute 4 **and** the terminal answered the XTSMGRAPHICS geometry
  query. The geometry query is sent before DA1, which is what ends the query
  phase, so both answers are in hand when the decision is made. A terminal
  name is never consulted; a multiplexer that forwards the attribute bit
  without implementing the protocol fails the second half.
- `src/sixel.zig`: a deterministic 6x6x6 cube quantizer and a DCS encoder that
  defines only the registers a raster uses, keeps transparent pixels
  untouched, and bounds decoded dimensions, palette size and output bytes
  before anything is written.
- `Vaxis.loadSixelImage` / `hasSixelImage` / `clearSixelImages`, plus
  `Cell.sixel`. Applications place a raster on a cell; only `Vaxis.render`
  writes DCS. It erases the rectangle before each frame (so a transparent
  frame cannot reveal the one it replaces), saves and restores the cursor
  around the payload, and drops every raster on resize and teardown because a
  payload is only valid for the cell geometry it was encoded at.

Status: local-only, and upstreamable as-is. This file is what survives a
`zig-pkg` wipe until the fix lands upstream and the pin in `build.zig.zon`
moves. A mirror of the same change is pushed to `github.com/ywy50/libvaxis`
on the `sixel-graphics` branch, which is where a PR to `rockorager/libvaxis`
would come from; the branch is derived from this file (apply it to
the commit `build.zig.zon` pins, and commit), never the other
way around.

## vaxis-ss3-keypad-enter.patch

Target: vaxis 0.6.0 (`zig-pkg/vaxis-0.6.0-*`). Apply with `patch -p1` inside
that directory.

Adds `'M' => kp_enter` to `Parser.zig`'s SS3 table. `ESC O M` is keypad Enter,
and it is also what Konsole's default keytab sends for Shift+Return
(`key Return+Shift : "\EOM"`); the unpatched parser drops the sequence with
`warning(vaxis_parser): unhandled ss3: 4d` and no key event, so Shift+Enter in
`clanker repl` on Konsole could never reach the line-break handler and each
press painted a stderr warning over the alt-screen instead (that painting is
fixed separately by `std_options.logFn` in `src/main.zig`, which this patch
does not depend on).

Without the patch nothing in clanker breaks: on terminals speaking the kitty
keyboard protocol Shift+Enter arrives as `enter` + shift mods and the repl's
line-break handler fires; the repl also matches `kp_enter` so the patched
legacy path lands in the same branch. A fresh clone or CI merely loses
Shift+Enter on legacy-Konsole-style terminals.

The patch also carries a `parse: ss3 keypad enter` test beside the other
parser tests. It never runs inside clanker's build (vendored dependency
tests are not part of `zig build test`); it exists for the upstream PR, and
vaxis's own `zig build test` passes with the patch applied at the pinned
commit.

Status: local-only, upstreamable as-is. This file is what survives a
`zig-pkg` wipe until the fix lands upstream and the pin moves. A mirror is
pushed to `github.com/ywy50/libvaxis` on the `ss3-keypad-enter` branch —
same arrangement as `sixel-graphics` above: derived from this file, never
its source.

## vaxis-winch-self-pipe.patch

Target: vaxis 0.6.0 (`zig-pkg/vaxis-0.6.0-*`). Apply with `patch -p1` inside
that directory, after the two patches above — it touches `src/main.zig`, which
`vaxis-sixel-graphics.patch` also edits.

The pinned libvaxis already dispatches SIGWINCH through a nonblocking
self-pipe. The local patch coalesces resize notifications and keeps panic
recovery off `std.Io`. `recover()` writes the terminal reset sequence with
`write(2)` and restores termios with `tcsetattr`. Clanker's one-shot guard
in `src/main.zig` prevents repeated recovery if another panic occurs.

The original resize failure and reproduction are recorded in the
[TUI SIGWINCH bug report](../docs/reports/bugs/2026-08-17-tui-resize-crash-sigwinch-in-signal-handler.md).

## zwasm checksum guard

zwasm 2.9.0 includes the former `zwasm-lazy-mem-cksum.patch` at all six
interpreter and JIT/WASI call sites. It hashes guest memory for diagnostics
only when `ZWASM_DEBUG=mem.cksum` enables the trace. `build.zig` checks that
both the interpreter and JIT/WASI sources have a guard.
[Upstream fix](https://github.com/zwasm/zwasm/commit/c64f724a)

## zwasm-musl-worker-stack.patch

The interpreter and JIT check the current native stack before entering a
WASM call. Linux labels only the main thread's stack in `/proc/self/maps`.
Use the bundled musl pthread queries for worker threads and keep the
`RLIMIT_STACK` calculation for the main thread, whose stack can grow.

## zwasm-thread-stack-cache.patch

Cache the interpreter's native stack limit on the executing thread. The Web
UI guest is shared by HTTP workers, and a limit read on one worker can trap
a call on another worker or miss its real guard threshold.
