# Change and verification ledger

Append dated changes with their request, evidence, and verification.

## 2026-12-11: CI/CD infra audit — linter pins, patch-tool guard, release rollback, timer jitter

- `.github/workflows/ci.yml`: shellcheck and yamllint were inherited from
  the runner image unpinned; a runner re-image could turn lint red on an
  unchanged tree. Both now install the ubuntu-24.04 (noble) package
  versions (shellcheck 0.9.0-1, yamllint 1.33.0-1), the same treatment
  ruff/uv already had. `release-publish` gains an `if: failure()` rollback
  step guarded on the Create step's outcome, deleting a half-published
  Release (tag preserved) so a failed Verify does not leave a public
  partial release for the operator to repair by hand.
- `scripts/apply-patches.sh`: missing `patch` tool was reported as four
  "patch neither applies nor reverse-applies" mismatches against an
  untouched tree; now checked at the top naming the package to install,
  same shape as the rsync gate in backup-state.sh. Reproduced with a
  PATH whose patch exits 127 (misdiagnosed) vs no patch at all (refused
  by name); patched tree still reports 4 already up to date.
- `grammars/build.sh`: the fetch/checkout/reset --hard/clean sequence
  rewrote whatever sat at $CLANKER_GRAMMAR_SRC_DIR/tree-sitter-zig; it now
  refuses unless that directory's origin is the pinned clone URL.
  Verified against a stray git repo holding a sentinel file, which
  survives with the refusal naming the fix.
- `scripts/systemd/clanker-state-*.timer`: RandomizedDelaySec added
  (2m backup, 15m verify) so a fleet sharing an off-site destination does
  not fire in lockstep at :00/:30 and Sat 03:17.
- Verified: shellcheck clean on both edited shell scripts; ci.yml parses
  (PyYAML) with the rollback step's failure+outcome condition present;
  systemd-analyze verify accepts both timers (only the not-yet-installed
  ExecStart paths warn, as before); scripts/test_release_checksum.py
  6/6, test_install_state_backup.py 10/10. test_backup_state.py /
  test_verify_backup.py fail on this host for missing rsync (pre-existing
  environment gap, unrelated to these edits); no zig test was run to
  completion here (filtered build exceeded the 120s tool timeout).

## 2026-12-11: cap and inventory the opencv tool's runtime-fetched packages

- `tools/zig/opencv.zig`: `uv run --with` specs narrowed from
  `opencv-python-headless~=4.14` / `numpy>=1.26,<3` to
  `>=4.14,<4.15` / `>=1.26,<2`. `uv run --with` carries no lockfile, so
  an exact pin with hashes is not expressible there; the caps keep a
  new minor/major out and a new patch inside the range still enters
  unreviewed, recorded in `THIRD_PARTY_LICENSES.md`.
- `src/sandbox/host.zig` `uvVerbAllowed`: previously checked only the
  verb and script name, so a guest could add `--with <any-package>` on
  the same line. Both specs must now be present byte-identical and no
  third `--with` is admitted; `execDenial` test covers the widened,
  foreign, and missing-spec shapes.
- `scripts/sbom.py` / `scripts/test_sbom.py`: `opencv_packages()` reads
  the specs out of the guest (same pattern as the ACP adapters) and
  inventories both as optional BSD-3-Clause PyPI components; the test
  asserts the caps and that the host pins the same bytes.
- Verified: `scripts/test_sbom.py` 26/26; `zig build tools` rebuilds
  `opencv.wasm` carrying the new specs; filtered `execDenial` tests
  2/2 via the built test binary; `zig fmt --check` clean on both Zig
  files. No advisory scanner was run (none installed, and none may be
  installed); lockfiles were read in-tree instead.

## 2026-12-11: numeric correctness — finite prices, saturating totals, byte units

- `src/config.zig`: `validateModelParams` gains an explicit `isFinite`
  check on temperature/top_p/cost rates (every comparison on NaN is false,
  and `inf >= 0` passed the only cost guard); catalog fills in
  `applyCatalogSpecs` now refuse non-finite or negative rates, since
  validation ran before the fill. Note `jsonFloat` already refused
  non-finite TOML floats at parse time, so the finite checks are the
  programmatic/catalog defence-in-depth, not the parse path.
- `src/stats/tokens.zig`: `aggregateFold` and `totals` fold every u64
  counter with saturating `+|` instead of `+=` (wrap in ReleaseFast, panic
  in Debug on a near-max log line; a wrapped total reads as near-zero
  usage and breaks every derived rate).
- `ui/app/core/utils.js`: `fmtBytes` gains the gigabyte rung (6 GiB read
  "6144 MB") and substitutes 0 for negative/non-finite counts like the
  other formatters in the file.
- Verified: `bun test ui/app/core/utils.test.mjs` 48 pass; `zig build
  test -Dtest-filter` for `near-max`, `model NaN`, and
  `unset model specs fill` green; `zig fmt --check` clean. Full
  `zig build test` not run to completion (host contention across lanes;
  filtered runs above cover every touched test).

## 2026-12-11: trim unreachable work from the REPL draw loop

- `src/tui/repl.zig` `typeErasedDrawFn`: reuse the full-width
  `topWindowEnd` as the scroll floor when no scrollbar shows (same width,
  same value) instead of re-walking every visible line; `streamRows`
  stops at the transcript-height cap its only caller mins against;
  the live-stream dupe moves under its first reader and is skipped
  while scrolled back, where both readers are guarded off. Output
  unchanged: exact values below the cap, mins above it.
- Verified: `zig build test -Dtest-filter` for `topWindowEnd`,
  `streamRows`, `tailWindow`, `scrollWheelEnd` green; `zig fmt --check`
  clean. Full `zig build test` exceeds the 2-minute tool timeout on
  this host both before and after (514 passes, 0 fails reached).

## 2026-12-11: back up workflows, hooks and cursor fallback

- `scripts/backup-state.sh`: `checkout-data` omitted `workflows/`
  (`agent.workflows_dir`, default `workflows`), `hooks/` + default
  `hooks.json` (`hooks.config_path`), and `.cursor/workflows/` (the
  `workflows` guest's fallback, `tools/zig/workflows.zig`); added all four.
  Non-default/absolute config paths stay documented restore inputs.
  `scripts/README.md` and `docs/runbooks/state-restore.md` list them.
- Test: `test_workflows_hooks_and_cursor_fallback_are_in_the_snapshot`
  drives the shipped backup script and asserts all four trees in the
  snapshot. Verified: `py_compile`/`bash -n` clean; the drill itself needs
  `rsync` (absent on this host, pre-existing 40 failures in
  `test_backup_state`/`test_verify_backup` for that reason alone).

## 2026-12-11: error-handling hardening (silent discards, gate timeouts)

- `src/toolhost/usage.zig`: pre-existing compile break (`keyIterator` removed
  in Zig 0.16's `ArrayHashMap`); switched to `iterator()`/`key_ptr`, and
  dropped `try` on the infallible `record` wrapper in the sort test. The host
  and both test files could not compile before this.
- `src/sandbox/host.zig`: `ck_fs_write`/`ck_fs_write_if`/`ck_fs_copy` parent-dir
  creation swallowed `createDirPath` errors (`catch {}`) — now `ensureDir`
  (symlinked `state/` included) with the cause logged and `Err.invalid`/
  `Err.too_large` returned. `ck_exec` main path had no timeout while its
  stdin sibling had 60s — same 60s ceiling via `process.run`'s deadline,
  `error.Timeout` returns the conventional 124 with a note instead of hanging
  a tool worker forever. `childSandbox`'s network-host merge dropped the
  merged grant silently on OOM — now falls back to the descriptor list with a
  warn naming the tool.
- `src/gate/checks.zig` + `src/toolhost/builder.zig`: every gate child
  (`zig build`/`test`/`tools`/`fmt`) ran with no timeout, so a wedged
  compiler pinned the improve engine for the life of the process. Both now
  carry a 15-minute deadline; `error.Timeout` surfaces as a failed gate
  naming the label (`process.run` kills the child). `builder.runZig`'s
  failure log raised from debug to warn with the exit term.
- `src/autoresearch/loop.zig`, `src/improve/worktree.zig`: research-dir and
  `.clanker-worktrees`/`state/history` creation used swallowed plain
  `createDirPath` (fails on symlinked `state/`); now `ensureDir` with the
  cause logged and surfaced (`error.WorktreeCreateFailed` for the worktrees
  dir, which `git worktree add` would otherwise fail on downstream).
- `src/improve/engine.zig`: gate needle/shape tables updated to the timed
  `runZigArgs(..., gate_timeout_ms)` call text (fixtures included); the
  `lintGate` entry now allows its honest `zig_count == 0` no-work return,
  which the live-shape test had been failing on HEAD — verified by stashing
  this pass's diff and re-running `live checks.zig`, which failed identically.
- Tests: `runZigArgs kills a child that overruns its deadline` (200ms vs 5s
  sleep, label + budget in detail), `fsWriteIfImpl refuses when a parent
  component is a plain file`. Verified: filtered runs for `runZigArgs kills`,
  `fsWrite`, `Usage`, `gate`, `live checks.zig`, `every gate` green;
  `zig build quick-check` green.

## 2026-12-11: ck_tool callee sandbox enrichment parity

`childSandbox` (`src/sandbox/host.zig`) copied the caller's sandbox and
overwrote the raw descriptor fields, while `sandboxFor` — the single
derivation every top-level caller uses — also enriches four of them from
config: `network_allow` gains `network_from_config` hosts plus
`cfg.web.allow` for research tools, `fs_prefixes` gains the
`agent.tools_dir`/`skills_dir` extras, and `config_json` is replaced by
`toolConfigFor` (exec-policy injection for exec tools, project room for
board tools). A nested callee therefore ran with the caller's `config_json`
and lacked its own research hosts and fs extras. `childSandbox` now
re-derives each of those from the callee the same way `sandboxFor` does,
and the duplicate `network_from_config` merge in `ckToolCall` was removed.
Verified with the existing `a ck_tool callee runs under its own
descriptor, not the caller's` test (filtered and `sandbox`-filtered runs
green) and `zig build`.

## 2026-10-22: license and private security reporting

The user selected GPL-3.0-or-later for Clanker and requested security scanner
enrollment. Added the GPL version 3 text, an explicit or-later grant in
`README.md`, package metadata, and the security mailbox in `SECURITY.md`.
Corrected the undeclared-license statement in `THIRD_PARTY_LICENSES.md`;
third-party licenses remain unchanged. Included the license in Zig package
paths. Verified the license text against the existing Katamaran license and
reviewed the diff. No runtime code changed.

## 2026-10-22: security documentation consistency

Updated `docs/THREAT_MODEL.md` to reference the new private reporting contact;
it previously said `SECURITY.md` was absent. Recorded license, reporting and
ledger ownership in `AGENTS.md`. Evidence: the reporting policy and the
explicit GPL-3.0-or-later grant in `README.md`.

## 2026-10-22: refresh threat-model source locations

The reporting checks found 215 stale references in the existing threat model.
Mapped cited lines from revision `110cc199` to identical source lines in the
current tree and updated the checker's asserted-location keys without changing
their expected text or validation logic. All 532 references now resolve, with
zero skipped or unverified references; all 16 checker tests pass. The mapping
had no unmatched lines. Runtime code and security claims are unchanged.

## 2026-10-22: isolate process-registry test cleanup

The enrollment build reproduced a SIGTERM failure in `clanker gate` after
the direct test run passed. A syscall trace showed the unit-test executable
calling `kill(42, SIGTERM)`; PID 42 was a build-runner thread in that container.
The `register and get by session+kind` fixture registered that numeric PID,
and registry teardown signaled it. Replaced numeric PID fixtures in
`src/agent/subprocess.zig`, `src/cli.zig`, and `src/sandbox/kernel.zig` with
owned child processes, retaining the existing assertions and bounded cleanup.
Production functions are unchanged. Updated shifted source citations and
recorded the fixture ownership rule in `AGENTS.md`; all 532 citations and
16 checker tests pass. Full candidate gate verification is recorded below
when complete.

## 2026-10-22: deterministic file-view test imports

After isolating registry cleanup, the full gate completed 2,587 native tests
with seven skips but exposed a file-view fixture failure. Three renders used
`Date.now()` in their import URLs; two calls within one millisecond reused the
module cache and never registered the view in the new test registry. Replaced
the timestamp with a monotonically increasing render ID in
`ui/plugins/files/icons.test.mjs`. Existing rendering assertions are unchanged.

The lint gate rejects mutable module-level setup outside a test hook, so the
import URL now uses `crypto.randomUUID()` instead of a shared counter. It
retains unique imports without adding shared fixture state.

## 2026-10-22: fixture verification

The candidate passed all 16 `clanker gate` checks and `zig build e2e -j2`
with networking disabled, two CPUs and 8 GiB RAM (container exit 0).
Formatting and all 532 citation checks passed; the 16 checker tests passed.
The file-view suite passed 20 consecutive runs, and JavaScript lint and types
passed without changing the lint baseline. Verification used read-only mounts
of the candidate files over the cached enrollment environment. No production
code, live provider, real credentials, or production service was exercised.

## 2026-12-11: infra script guards (fail-fast tool checks, no /tmp staging)

A DevOps/infra audit of the CI and deployment scripts found four gaps, each
matching a rule the tree already states: scripts/clanker-merge-worktree.sh
took values for --base/--message/--remove-worktree unguarded, so a trailing
flag died as a bare "$2: unbound variable" (clanker-improve.sh carries a
need_arg guard for exactly this); scripts/setup-python-wasi.sh checked tar
but not the curl that fetches the archive, so a missing curl surfaced as a
bare 127 after the scratch dir existed; scripts/verify-goal.sh ran rg with
no check at all; and two scratch paths staged in $TMPDIR (a tmpfs on stock
Linux) instead of the gitignored .scratch/ the other scripts use --
mark_roadmap_done in clanker-improve.sh (a same-dir temp now, so its mv is
a rename, not a cross-filesystem copy) and the conflict worktree path
printed by clanker-merge-worktree.sh (checkout-sized, so RAM staging risks
swap/OOM). Verified: each guard fires by name on a PATH without the tool,
shellcheck is clean on all four scripts, and the sbom/release-checksum
suites pass except three pre-existing failures from a missing node_modules
in this worktree (bun install not run).

## 2026-12-11: arena3d per-frame GPU work (gpubench-lane review)

`ui/plugins/arena3d/app.js` is the only WebGL surface (three.js owns the
frame; the plugin supplies the scene). Per-move Bolt/Shield/Pillar/Halo
geometries were allocated and uploaded per effect; they now share one
instance each via `effectGeo`. Every bolt carried its own PointLight plus
an uncapped flash light (each light reprices lit shaders and a count
change recompiles programs); the trail light is gone and live effect
lights are capped at 2 via `fxLight`. Avatar rebuilds removed groups
without disposing geometry/materials/label CanvasTextures; the outgoing
subtree is now traversed and disposed (shared effect geometry excepted),
label textures are cached per (label, colour), and unmount disposes them.
The renderer now requests `powerPreference: "low-power"` and
`preserveDrawingBuffer: false` (nothing reads the buffer back), and
`resize()` reapplies the devicePixelRatio so a display change takes
effect. Verified: `bun test ui` 485 pass, `bun build --no-bundle` clean;
`bun run lint` could not run (node_modules absent in this worktree).

## 2026-12-11: DX review pass

DX-review pass: gated the 51 bun JS suites and the clispec check in build.zig behind an empty -Dtest-filter (a filtered run previously spawned all of them and failed with FileNotFound on a bun-less PATH, verified both); named `zig build --fetch=all` in the configure-time patch refusal and the dep-patches gate detail (fresh-clone `zig build` named only apply-patches.sh, which cannot patch unextracted trees); listed yamllint alongside shellcheck/ruff in setup.sh's toolchain report, verify.sh's header and CONTRIBUTING (verify.sh hard-requires it, setup never mentioned it). Verified: filtered test run passes without bun, unfiltered spot suites pass, shellcheck clean.

## 2026-12-11: threat-model citation refresh (attack-surface review)

`docs/THREAT_MODEL.md` had drifted 250 of 534 file:line citations stale against the current tree (the shipped-model test failed, and the header claim was false again). Re-resolved every citation to its current definition/call site in `src/cli.zig` and neighbours, updated the `ASSERTED` table in `scripts/check-threat-model.py` to the new lines (same asserted text, re-read at each new line), and dated the model 2026-12-11. Added the surfaces the model omitted: `GET /health/live|ready`, `GET /api/mcp/servers` handler row already present is now bound to its predicate, `GET|POST /api/feedback`, and `GET|POST|DELETE /api/workspaces`. Corrected three stale attributions found while re-reading: the 5-per-turn chatroom inbox cap is the agent loop's `inbox_limit` (`src/agent/loop.zig:991`), not a chatrooms constant; the mesh pending-join clamp (8) sits at `src/serve/mesh_net.zig:705` over `[mesh] max_pending_joins` (`src/config.zig:995`); `runCodingBackendCtx` is defined at `src/cli.zig:4909` and called from the run handler at `:18382`. `SECURITY.md` checked against `RELEASES.md` and `build.zig.zon` (0.15.0): private contact, current `0.MINOR` support line, and no-backport note all accurate; no claim needed correcting there. Verified: `python3 scripts/check-threat-model.py` 539 references, 0 stale; `python3 -B -m unittest scripts.test_check_threat_model` 16 pass. No vulnerability was fixed here; gaps remain threats for sec-review as recorded.

## 2026-12-11: observability pass (serve/proxy blind spots)

`clanker serve` already booked every request in its RED counters and logged
faults with a `request_id` correlation context; the gaps were at the edges
of that path. `accept(2)` failures logged but were uncounted; a connection
thread spawn/allocation failure fell back to the accept thread with no
line and no number, reading as ordinary latency; and a failed goal-resume
read discarded its error silently. The standalone `clanker-proxy` diverged
further: saturation refusals and spawn/allocation failures were uncounted
and unlogged, read failures were debug-only with no counter, `/metrics`
lacked `read_errors_total`/`in_flight`/`connection_limit`, and there was
no `/health/ready`. Both surfaces now count `accept_errors_total` and
`saturated_total` (main serve also `inline_fallback_total`) through their
`/api/metrics` / `/metrics` bodies, the standalone proxy gained
`/health/ready` degraded at the thread cap, and the resume read logs at
error. Verified: `zig build proxy`, filtered metric tests, `zig build test`,
`zig fmt --check` on the three files.

## 2026-12-11: backup coverage gaps (records, retention floor, drill freshness)

- `scripts/backup-state.sh`: the five record stores and runbooks under
  `docs/` (`reports`, `rfcs`, `adrs`, `prds`, `research`, `runbooks`) are
  now in `checkout-data`. The record guests write there at run time, so an
  uncommitted record existed only on the checkout disk until committed --
  the same case `skills/`/`themes/` already covered. Retention pruning
  gains `CLANKER_BACKUP_MIN_KEEP` (default 7): the newest snapshots survive
  the age cutoff however old, so a mistyped `RETENTION_DAYS` cannot
  collapse the point-in-time window. `0` disables the floor.
- `scripts/verify-backup.sh`: naming `latest` explicitly now still checks
  freshness (it names the newest snapshot, not a chosen old one); naming
  the snapshot directory itself remains a deliberate choice past the bound.
- `src/doctor.zig`: a remote off-site mirror is now a warning, not an ok --
  configured but unread from this host, so it is not a pass the check
  earned. Its test expects one warning.
- `scripts/install-state-backup.sh` templates `CLANKER_BACKUP_MIN_KEEP=7`;
  `scripts/README.md` and `docs/runbooks/state-restore.md` list the new
  coverage and floor. Tests: `test_docs_record_stores_are_in_the_snapshot`,
  `test_retention_floor_keeps_the_newest_snapshots`,
  `test_explicit_latest_still_checks_freshness`. Verified: backup test
  suites (56 tests) pass under an rsync shim (no rsync on this host);
  `zig build` and the remote-mirror doctor test pass; `zig fmt --check`
  clean on `src/doctor.zig`.

## 2026-12-11: spec-status corrections (PRD/ADR drift audit)

- Request: requirements/decision records contradicted by code. Audit of 59 PRDs, 50 ADRs, 28 RFCs; indexes matched files, all RFCs Decided with ADRs, no proposed-ADRs found. Most unchecked boxes in Shipped PRDs were already documented as deferred/open in their Status lines (0013 ttsr_fires, 0019 gh config/ETag, 0021 commit.model, 0026 e2e, 0034/0050/0051 Draft unbuilt cases verified absent in tree).
- Fixes: `docs/prds/0005-repl-tui.md` gained the Known-issues section its Status promised (first-run hint gap per ADR 0016; drag-drop open per PRD 0041; truecolor shipped per its checked box/`theme.truecolorSupported`); `docs/prds/README.md` 0005 row corrected (truecolor shipped, hint+drag-drop open); `docs/prds/0012-surface-plugins.md` status lead normalized to `Shipped` to match inventory; `docs/prds/0030-acp-server.md` concurrent-prompt box checked (`prompt_busy` guard + test in `src/acp/server.zig`); `docs/prds/0046-anthropic-cache-cold-warning.md` phase-2 clarified (cache-hit-rate segment shipped in turn_stats, cold-warning segment open; warn/miss via `warnIfCacheCold`/`afterUsage` logs); `docs/prds/0016-eval-kernel.md` JS-engine and loopback-bridge boxes annotated Not shipped (kernel.zig is python3-only, no bridge/auth in tree); `docs/prds/0011-clanker-mesh.md` LEAVE box annotated (codec unit-tested, live disappearance not e2e-proven).
- Verification: each claim checked with `rg` against the named code path before editing; `python3 .scratch/check*.py` inventory/status cross-checks; gate/tests per below. No code changed.

## 2026-12-11: arena3d GPU key gains driver version and clock admission

`ui/plugins/arena3d/app.js` `gpuKeyOf` is the stage's stored key (logged
once at mount since `6a48a5bf`); it named vendor and renderer only, so a
later timing stored under it would compare across driver updates and
read as pinned when WebGL exposes no clock. The key now also records
`version` from `gl.VERSION` (the only browser-visible driver string,
`"(unknown)"` where unreadable) and `clock: "unpinned"`, and the mount
log line carries both. `param(pname)` now honours its argument (it
read `UNMASKED_RENDERER_WEBGL`/`RENDERER` regardless). No timer query,
budget, or comparison reads the key; nothing rescaled. Verified:
`bun test ui/plugins/arena3d` 10 pass (new assertions failed first on
the missing fields), `bun test` with `features/arena` 15 pass, and
`bun build --no-bundle` clean. No GPU run: WebGL cannot be timed or
clock-pinned from here, and none was started.

## 2026-12-11: threat model re-resolution after 34-commit drift

- `docs/THREAT_MODEL.md`: 340 of 566 file:line citations were stale (the shipped-model test failed; header claim false again). Re-resolved every citation to its current definition/call site, rekeyed the `ASSERTED` table in `scripts/check-threat-model.py` to the new lines (same asserted text, re-read at each new line), and corrected three claims the intervening commits overtook: mesh HTTP admission is now source-host gated (`meshHttpAllowed`/`meshHttpAuthor`, `src/peers/mesh.zig:284`/`:298`) for `POST /api/chat/message` and the session-events pair (was recorded as unauthenticated owner-string trust); peer wire message ids are validated (`validMessageId`, `src/peers/chatrooms.zig:991`); unanswered requests answer/book 500 (`unansweredStatus`, `src/cli.zig:10442`). Also recorded: schedule `add` replay-safety (`findSame`, `tools/zig/schedule_logic.zig:170`), backup scope now including `workflows/`/`hooks/`/`hooks.json`, and Skills/Learnings/Alarms neutralized in `src/agent/system_prompt.zig`. `SECURITY.md` checked against `RELEASES.md` and `build.zig.zon` (0.15.0): private contact, current `0.MINOR` support line, and no-backport note all accurate; no claim needed correcting there. Verified: `python3 scripts/check-threat-model.py` 583 references, 0 stale; `python3 -B -m unittest scripts.test_check_threat_model` 16 pass. No vulnerability was fixed here; gaps remain threats for sec-review as recorded.


## 2026-12-11: backup coverage gaps (home-config tools, fetched interpreter, launchd)

- `scripts/backup-state.sh`: `copy_home_config` now rsyncs the whole
  `$HOME/.config/clanker/` instead of only the backup env file, so
  out-of-tree tools under `plugins/` (PRD 0022, `agent.tools_dir`) survive
  a restore. `vendor/python-wasi/` (gitignored fetched WASI CPython) added
  to `checkout_data_dirs`, hardlinked like the rest.
- `scripts/launchd/com.clanker.state-{backup,verify}.plist` (new) and an
  `install-state-backup.sh` launchctl branch: a no-systemd macOS host now
  gets scheduled backups instead of "schedule them yourself". Both scripts
  read the env file named by `CLANKER_BACKUP_ENV_FILE` as KEY=value lines
  (never sourced, matching doctor.zig `envFileLookup`).
- Tests: two new cases in `scripts/test_backup_state.py`, two in
  `scripts/test_install_state_backup.py` (12 pass). Backup/verify suites
  could not run here (no rsync on this host; they fail at the rsync gate,
  same as baseline); verified end-to-end with a flag-compatible rsync
  stand-in: snapshot carries both new entries, second run hardlinks,
  `verify-backup.sh` restores and byte-compares them, hostile env-file
  line does not execute.

## 2026-12-11: minimalism — delete provably dead exports, fix gzip slot crash

- `tools/zig/lib.zig`: deleted `httpLastFailure`/`HttpFailure` (zero
  callers in `tools/zig`, `src`, `tests`; the last consumer moved to
  `ck_http_ex`/`httpEx`, which parks status in its own result). The
  `ck_http` collapse note now states the fact without naming the reader.
- `ui/app/core/ui.js`: deleted `VIEW_CLASS` (no importer, no
  `className` assignment; `makeViewShell` in `plugins.js` styles its
  panel by attributes, plugin sections by their own CSS) and its
  vestigial stub in `plugins.test.mjs`.
- `ui/app/core/run-metrics.js`: deleted `formatRunMetrics`, a wrapper
  whose only other caller was its own test; `app.js` already uses
  `formatRunMetricsParts`. The test now composes Parts itself.
- `src/serve/webui_assets.zig`: fixed a pre-existing crash in
  "a gzip slot answers only the bytes it compressed" — `gzipAlloc`
  sized its dest to `raw.len`, so the gzip envelope overflowed every
  body shorter than the fixed overhead and fell back to identity
  encoding. The dest is now bounded by input plus 64 bytes of framing
  slack via an allocating writer. The
  test now frees its two slots (it leaked under `std.testing`).
- Verified: filtered `gzip slot` test passes (was a crash);
  `zig build tools` clean; `zig fmt --check` clean on both Zig files;
  `bun test ui/app/core/run-metrics.test.mjs ui/app/core/plugins.test.mjs`
  26/26; full `zig build test` progressed through the JS suites with
  no failures before the tool timeout. `bun run lint` could not run
  (node_modules missing in this worktree; not installed per rules).
## 2026-12-11: three red-green fixes — gzip buffer, credential tail, dotenv hash-in-quotes

- `src/serve/webui_assets.zig` `gzipAlloc`: dest was allocated at exactly
  `raw.len`, but a gzip stream is always longer (18-byte header/footer plus
  stored-block headers), so `finish` failed WriteFailed on small bodies and
  `Compress.init`'s >8-byte assert panicked on inputs of 8 bytes or fewer.
  Dest now carries framing slack; the existing slot test (which crashed at
  `gzipCached(...).?`) passes, with the test's cache writes moved to an arena
  it owns since a published slot is never freed. Verified red first:
  `zig build test -Dtest-filter="a gzip slot answers only the bytes it
  compressed"` crashed with "attempt to use null value" before the fix.
- `src/util/redact.zig`: credential scrubbing stopped masking at a 96-byte
  run bound, leaving the tail of a JWT or long key (the signature half) in
  log/stat records verbatim. The bound is removed; the minimum-run rule and
  prose preservation are unchanged. New test failed first on the JWT tail
  assertion, then passed.
- `src/util/dotenv.zig` `valuePart`: a quoted value followed by a comment
  (`KEY="a # b" # note`) was cut at the '#' inside the quotes, mangling the
  value to `"a`. A value opening with a quote and closing later is now taken
  whole up to its closing quote before the comment cut runs. New test failed
  first (`expected a # b, found "a`), then passed.
- Verified: full `zig build test` 2654 pass / 6 skipped (2 new tests over the
  2652 baseline), `zig build tools` clean, `zig fmt --check` clean on touched
  files. One pre-existing bun failure remains, unrelated: `board-goals-cycle`
  resolves a vendor module through a sibling worktree path in bun's shared
  cache (`...-l1-lane-6/...` does not exist here); it fails identically with
  none of these files touched and is environmental, not a regression.

## 2026-12-12: review-prompt set fixes (prompts-as-instructions pass)

- `docs/prompts/living-docs-review.md`: was the only prompt with no
  `## Non-negotiable` section; added it (cite the disproving check, doc
  moves never code, never install). Its missing-path recipe re-reported
  the three `NNNN-slug` template paths every run (reproduced); recipe now
  carries the placeholder filter instruction.
- `docs/prompts/concurrency-review.md`: named all three lock helpers
  (`file_lock`, `cas_lock`, `run_lock`) with roles; `cas_lock` was missing.
- `docs/prompts/structure-review.md`: deleted-path example clarified as
  history, confirmed absent, not a finding.
- `docs/prompts/zig-0.16-changelog-review.md` and
  `docs/prompts/zig-idiomatic-review.md` (lockstep): both `std.posix`
  residual tables omitted live sites (verified with
  `rg 'std.posix.' src --type zig`): `logPanic` raw write, `ignoreSigpipe`
  sigaction, sqlite `system.chmod`, `mode_t` permission casts. Added to both.
- `docs/prompts/a11y-review.md`, `everything-is-a-plugin-review.md`:
  severity/`If available` placement moved to the majority convention.
- `docs/prompts/http-review.md` (new): HTTP wire contract had no owning
  review. Dispatch needs no registry edit: `gauntlet_logic.Discover`
  walks `docs/prompts/` for `*-review.md`; `BundledNames` is the runner's
  own mirror. Named in CHANGELOG Added.
- Verified: `zig build test -Dtest-filter=gauntlet` passes; scripted
  cross-checks over all 16 prompts.

## 2026-12-12: release 0.16.0 blockers (two red tests on main)

- Asked by the operator during the 0.16.0 release, after `zig build test`
  (Zig 0.16.0) failed two tests on `5e16a023`.
- `src/improve/history.zig` `loadTailEof`: 377abcdf replaced the whole-file
  read with `openFile` + `stat` + tail read. `openFile` succeeds on a
  directory, so a directory at `state/improvements.jsonl` read as an empty
  log and `checkReadable` passed. Now refuses a non-file `stat` kind with
  `error.IsDir`. Failing test was already present: "an unreadable log is an
  error from the fingerprint gates, not a clean answer" (`history.zig:1539`).
- `src/cli.zig` `version` help detail was 94 columns; wrapped. Caught by
  "built-in command help stays within 80 columns".
- Verified: both tests pass with `-Dtest-filter`; full gate run follows.
- `src/sandbox/host.zig` test "fsWriteIfImpl refuses when a parent component
  is a plain file": failed on CI `verify-macos` (run 48908533592) with
  `expected error.NotDir, found error.FileNotFound`. Zig 0.16's
  `posixStatFile` (`lib/std/Io/Threaded.zig`, non-Linux) maps `ENOTDIR` to
  `FileNotFound`; Linux statx keeps `NotDir`. The test now expects the
  per-OS error. Verified on Linux with `-Dtest-filter`; macOS via CI.

## 2026-12-12: pay down JS lint drift instead of raising the baseline

- Asked by the operator: CI `verify` failed `bun run lint` on every push since
  134a7d9b (183 file/rule pairs, 968 findings over `tools/oxlint/baseline.json`,
  from UI commits after the baseline commit 546c4697). The owner ruled out
  raising the baseline.
- Fixed in the code, one commit per file, behavior-preserving rewrites only:
  `//` blocks to `/* */`, template literals, `const`/`let`, arrow callbacks,
  `append`, braces and spacing, `void test(...)`, `u` regex flags, merged
  duplicate blocks into helpers, and JSDoc types that remove `any` reads.
  Source-pinned test regexes were kept (e.g. knowledge.js `toast("Sync failed: `
  stays concatenated); `arena.test.mjs` follows the `catch (error)` rename.
- `ui/app/lib/graph.js` `graphTotals`: `typeof ms !== "number"` became
  `!Number.isFinite(ms)`; `duration_ms` is a JSON integer from the host, so
  only `Infinity`, which it cannot hold, differs.
- `ui/plugins/arena3d/app.js`: four `oxlint-disable-next-line` comments, on
  the operator's instruction, each with its reason: the GPU-key `console.info`
  is the feature (pinned by `arena3d.test.mjs`), and three WebGL probe catches
  map a failed probe to "(unknown)"/null by design.
- `bun run lint:baseline` then recorded only falls: 124 counts down, 16
  entries at zero removed, none raised or added (checked by diffing the JSON).
- Verified: `bun run lint` passes, `bun test ui` 528 pass, `bun run typecheck`
  exits 0, every changed file parses with `bun build --no-bundle`.

## 2026-12-12: re-resolve threat model citations, regenerate tailwind.css

- Found by `scripts/verify.sh` during the 0.16.0 release; both CI steps sat
  behind the red lint step, so neither had run on main since 134a7d9b.
- `docs/THREAT_MODEL.md`: 140 of 584 references stale. ec7bf900 was the last
  commit where `scripts/check-threat-model.py` passed and the doc is unchanged
  since, so each stale line number was mapped through
  `git diff -U0 ec7bf900 HEAD -- <file>` (unchanged lines only; none of the
  cited lines had changed). Six still failed because the checker matches only
  symbols the cell names and new doc comments moved incidental neighbours out
  of its window; those cells now name the cited symbol (`handleMcpServers`,
  `isSecretDotenvName`, `api_key_env`), and the "hidden from the listing"
  citation now points at the listing skip (`src/cli.zig:15476`), not the
  path refusal. "Last reviewed" is unchanged: no content review was done.
- `ui/app/tailwind.css`: 4fb08622 deleted the unused `VIEW_CLASS` export, the
  only source of 58 view-shell utility rules, without rebuilding; regenerated
  with `bun run css:build`. A clean rebuild at 5a1b4919 (before the lint
  work) produced the identical file.
- Verified: checker reports 0 stale; `scripts/test_check_threat_model.py`
  passes; `ui/app/verify-css.sh` passes.

## 2026-12-12: Zig 0.17.1 migration

- Pinned the compiler in `build.zig.zon` and retained clanker's `0.16.0`
  release version. CI uses `-Doptimize=safe` and keeps both Linux musl and
  both macOS targets. Zig 0.17 defaults to macOS 15 as its minimum.
- Reviewed the [official release index](https://ziglang.org/download/index.json),
  [0.15-series notes](https://ziglang.org/download/0.15.1/release-notes.html),
  the [0.15.0 to 0.15.1](https://github.com/ziglang/zig/compare/0.15.0...0.15.1.patch)
  and [0.15.1 to 0.15.2](https://github.com/ziglang/zig/compare/0.15.1...0.15.2.patch)
  patch logs, the [0.16.0 notes](https://ziglang.org/download/0.16.0/release-notes.html),
  the [0.17.0 notes](https://ziglang.org/download/0.17.0/release-notes.html),
  and the [0.17.1 announcement](https://ziglang.org/news/0.17.1-released/) and
  [patch log](https://codeberg.org/ziglang/zig/compare/0.17.0...0.17.1.patch).
  Used the [0.17.1 language reference](https://ziglang.org/documentation/0.17.1/),
  [stdlib reference](https://ziglang.org/documentation/0.17.1/std/) and the
  [build guide](https://ziglang.org/learn/build-system/) with the installed
  0.17.1 `std.Build` source.
- Ported reflection, array repetition, enum backing integers, formatting,
  allocation, and sentinel-terminated paths. The ledger iteration test
  reproduces an out-of-range float conversion and checks the exact `u32`
  comparison that replaces it.
- Pinned translate-c for SQLite. Pinned Zig 0.17-compatible libvaxis and
  zwasm, rebased the local vaxis patches, and confirmed all six checksum
  guards are present in upstream zwasm. The build tracks patch markers and
  the discovered tool directories as configuration inputs.
- Before the migration, `zig build test -j3 --summary all` passed with
  2,665 tests and six skips on Zig 0.16.0. On Zig 0.17.1, the warmed build
  configuration rejected a removed patch marker and discovered an added
  tool after a directory change. Zig 0.17.0 was rejected by the exact pin.
- The 0.17.1 suite exposed zwasm's use of the main stack mapping on musl
  workers. The new patch uses pthread bounds on workers and preserves
  the main thread's grow-limit calculation. Existing sandbox worker tests
  pass and a separate musl probe checked both stack ranges.
- Zig's allocator detected a duplicate release in the DAP concurrency
  test. The session map now retains its own reference through removal, so
  the map and caller releases cannot both free the session.
- On Zig 0.17.1, `zig build test fmt -j2 --summary all` passed all 407
  steps. The main suite ran 2,026 tests with six skips, matching the main
  suite on Zig 0.16.0. The 59 helper test steps reused passing results.
  Patched libvaxis passed 249 tests with three skips, including its C API
  conformance checks. All 27 SBOM tests and the clanker release contract
  check passed.
- `zig build e2e -j2 --summary all` passed all 46 journeys on the patched
  dependencies. A separate E2E run used a custom `--prefix` and passed
  the release-contract journey. The E2E step now runs on each invocation
  because its subprocesses read installed artifacts outside the test argv.
- Refreshed the threat-model citations and their asserted-text keys after
  the source moves. All 584 references resolved. The 43 Python verification
  tests, six release checksum tests, and `ty` check for the citation
  checker passed.
- Release builds passed for `x86_64-linux-musl`, `aarch64-linux-musl`,
  `aarch64-macos`, and `x86_64-macos` with `zig build -Doptimize=safe
  -Dtarget=<target> --prefix <target-output> -j2 --summary all`. The local
  x86_64 musl binary passed `scripts/release-check.sh v0.16.0 <binary>`.
  Only Linux x86_64 executables were run on this host.
- The final `clanker gate` passed after its normal build cache cleanup.

## 2026-12-12: Prepare clanker v0.17.0

- The canonical repository is `maci0/clanker`. Its latest published release
  was `v0.16.0`, and the remote had no `v0.17` tag before preparation.
- Set the program and both package manifests to `0.17.0`. The dated
  changelog records the compiler and macOS minimum changes, with migration
  instructions. The release contract's manifest check passed for `v0.17.0`.
- Clean Linux CI exposed a redundant import move in the vaxis recovery
  patch. The sixel patch already installs the import in its final location.
  Dropped the redundant hunk and verified fresh application and idempotence.
- Linux E2E exposed zwasm's per-instance native stack limit when the Web UI
  shared a WASM guest across request workers. The regression test checks that
  a reused runtime passes immediately above the worker's limit and traps at
  the limit. The interpreter now caches its limit per thread.
- The macOS suite exposed two more bugs. Process spawning now uses `.inherit`
  for the current-directory sentinel and a real dir descriptor for sandbox
  roots. CLI help now gives the flag collector caller-owned storage.

## 2026-12-14: update uv and ruff pins

- Owner asked to update uv, ruff and ty everywhere. ruff.toml
  `required-version` moves from 0.16.4 to 0.17.7, and the CI Python lint job
  installs uv 0.13.15 (was 0.12.20) through `astral-sh/setup-uv` v10.4.2
  (was v10.4.0), pinned by commit 36300bab3f61b84e19f32b6bd26b7897f3c7e951.
  The repo pins no ty.
- `git ls-files -z '*.py' | xargs -0 ruff check` passed on ruff 0.17.7 with
  no source changes. `scripts/test_release_checksum.py` (6 tests, reads
  ci.yml) passed, and yamllint passed on ci.yml.

## 2026-12-24: update uv to 0.14.0

- Owner asked to move every repository that uses uv to the latest release. The
  CI Python lint job installs uv 0.14.0 (was 0.13.15) through
  `astral-sh/setup-uv` v10.4.2, which stays pinned by commit.
- Verified with the ci.yml Python checks that uv serves (ruff at the
  `ruff.toml` pin), `scripts/test_release_checksum.py`, and yamllint.

## 2026-12-24: Bun 1.5.0

- Owner asked for Bun 1.5 and its built-in tools in every JavaScript and
  TypeScript repository. `packageManager` in both manifests and `@types/bun`
  move from 1.4.2 to 1.5.0. `bun run typecheck` runs `bun check` and the
  `typescript` package is removed from the lockfile, the license table and the
  notices.
- oxlint stays: `bun lint` has no `jsdoc` rules, and it reports 51,652
  findings where the ratchet baseline holds 51,612.
- `scripts/verify.sh` passed shell, YAML, JavaScript, SBOM, backup, threat-model
  and Python checks and the Zig build. `zig build test` hit its 900 s limit on a
  loaded host, so the Zig suites are left to CI; no Zig source changed.

## 2026-12-30: build the macOS releases on Linux

- Owner asked to stop waiting for GitHub's macOS runners. In the v0.17.0 tag
  run (48942366050) the two macOS release jobs waited 8m18s and 14m29s for a
  runner. Runs 51413832181 and 52302759851 failed because no runner was
  assigned after 19 and 15 minutes.
- `release-build` runs on Linux for all four targets. `compile-macos` links the
  binary and every test binary for both macOS targets on each pull request.
  `verify-macos` runs on pushes to `main`, weekly and by hand, and no longer on
  pull requests or tags. `release-smoke-macos` starts both macOS binaries
  before `release-publish`.
- Sources that reach the binary are unchanged since v0.17.0, so the Linux
  builds were compared with the published binaries. Both have the same SHA-256
  on a Linux VM and in run 52775334750: arm64 `cbbc9312...`, x86_64
  `f570ecf9...`. Optimization mode, patches, load commands and the arm64
  signature are therefore the same.
- In run 52775334750 the macOS release jobs waited 55s and 65s and ran 4m54s
  and 5m38s, against 4m06s and 6m08s on macOS.
- codeberg.org refused dependency fetches on several VMs and CI jobs, once five
  times in a row. `scripts/fetch-deps.sh` retries, and the extracted trees are
  cached across jobs.
- Not verified: `release-smoke-macos` was still waiting for a runner after 87
  minutes, so neither the job nor the x86_64 binary under Rosetta has run.
  `release-publish` only runs on a tag and was not run.
- Update, 18:12 UTC: GitHub cancelled `release-smoke-macos` in run 52775334750
  after 2h40m and `verify-macos` after 2h35m, neither with a runner assigned.
  The binaries have still not been started on a Mac.
