# Scripts

## Quick start

After `state`, `.agents`, and `.local` point to sibling directories in one
external storage root, install the user-level backup timer:

```bash
./scripts/install-state-backup.sh
```

The timer is systemd's where a user manager exists; on a host without
`systemctl` but with `launchctl` (macOS) the installer writes
`~/Library/LaunchAgents/com.clanker.state-{backup,verify}.plist` from the
templates in `scripts/launchd/` and loads them — launchd has no
`EnvironmentFile=`, so the plists name `~/.config/clanker/backup.env` in
`CLANKER_BACKUP_ENV_FILE` and both scripts read its `KEY=value` lines
themselves. With neither, the script installs the `~/.local/bin` launchers
and the config file, says that nothing was scheduled, and exits 0; schedule
`clanker-state-backup` yourself (cron) there.

Run one backup immediately:

```bash
./scripts/backup-state.sh
```

## State backup

The repository holds only three symlinks. Their external targets hold the
runtime state, private agent instructions, and local machine data. The backup
script resolves those links from its own checkout, verifies that they share one
storage root, and writes snapshots under that root's `backups/` directory.

**Requirements.** `rsync` is required by `backup-state.sh` and
`verify-backup.sh`, and both refuse to start without it (macOS ships no rsync
by default; `brew install rsync`). `sqlite3` is optional: without it the run
skips the WAL checkpoint and the loadability check and says so, falling back to
a crash-consistent copy. Neither is a dependency of `clanker` itself.

Each snapshot is timestamped. `rsync --link-dest` hard-links unchanged files
to the preceding snapshot, so snapshots are incremental while each one remains
a complete directory tree. Transient `*.lock` files are excluded, and so is
`state/staging/`: those `imp-*` directories are the improve loop's checkout
copies with their build artifacts (`zig-out`, `zig-pkg`), regenerable on the
next run — they dominate snapshot size (gigabytes vs. tens of megabytes of
real store) and would dominate restore time, so they stay out the same way
`.clanker-worktrees/` is not covered by design.

**State databases.** Every SQLite database in the store is WAL-mode and stays
open for as long as a serve/repl runs, so a plain copy can catch a main db and
`-wal` sidecar that never existed together. That is one database per
conversation (`state/sessions/<id>.db`), one per replicated peer conversation
(`state/mesh/<owner>/sessions/<id>.db`, conversations this instance holds and
cannot re-sync from a live peer), and the derived cross-session search index
(`state/session_fts.db`). When the `sqlite3` CLI is available the script
checkpoints every one of them immediately before copying (committed turns move
into the main db file; no durability setting changes), then runs
`PRAGMA quick_check` against each staged database and refuses to promote a
snapshot whose copy does not load — `latest` keeps pointing at the last good
snapshot and the journal names the store at fault. The search index is the one
exception, and deliberately: it is derived from the session databases,
rebuilds as sessions are saved, and is read fail-open (a missing or corrupt
index costs a linear scan, `src/agent/session_fts.zig`), so it is reported as
a warning and the snapshot is kept — blocking every backup on a rebuildable
index would be an outage of the backup itself. Deleting `state/session_fts.db`
restores full search. Without `sqlite3` the run falls back to a
crash-consistent copy and says so. Text stores (`*.jsonl`) keep their known
torn-last-line tolerance either way.

`clanker-state-backup.timer` runs at `:00` and `:30`. Its persistent setting
runs one catch-up backup when the user systemd manager returns after downtime.
The installed launchers live at `~/.local/bin/clanker-state-backup` and
`~/.local/bin/clanker-state-verify`; they are local configuration and are not
committed. `clanker doctor` reads the same layout proactively: its `state
backups` section names a checkout-confined `state`, a backup root with no
snapshot, a newest snapshot over two hours old, and an unset off-site mirror,
so a missed schedule is not something only the journal knows.

Both services run with `UMask=0077` and `NoNewPrivileges=true`: a snapshot
carries `config.local.toml` and `.env`, so nothing a run creates is
group- or world-readable whatever umask the login shell had, and the tree that
runs rsync and sqlite3 over operator-edited paths cannot gain privilege. The
units are symlinks into this checkout, so an edit to one under version control
takes effect only after `systemctl --user daemon-reload`.

Snapshots older than `CLANKER_BACKUP_RETENTION_DAYS` (default 30) are pruned
on each successful backup; set it to `0` to keep every snapshot. The newest
`CLANKER_BACKUP_MIN_KEEP` snapshots (default 7) are kept however old they
are, so a mistyped retention window cannot collapse the restore window.
Staging
directories from runs that died mid-backup are always cleaned up, and a
snapshot whose entries did not materialize is refused rather than promoted.

`.agents` and `.local` are checkout-private and may be real directories inside
the checkout; when either is absent the backup skips it instead of aborting.

**Checkout data.** A `checkout-data/` entry carries the operator-created data
that lives in the checkout rather than in the storage root and is written at
runtime: `ui/plugins/`, `cli-plugins/`, `tui-plugins/`, `tools/manifests/`,
`presets/`, `commands/`, `chains/`, `workflows/`, `hooks/`, `hooks.json`,
`.cursor/workflows/`, `themes/`, `skills/`, `agency/`,
`vendor/python-wasi/` (the fetched WASI CPython, rebuildable only with
network), the gitignored `.claude/` and `.grok/` rule directories,
`docs/ROADMAP.md`, and
the record stores and runbooks (`docs/reports/`, `docs/rfcs/`, `docs/adrs/`,
`docs/prds/`, `docs/research/`, `docs/runbooks/`),
each at its checkout-relative path. Git only holds what a human committed, so
without this entry a lost checkout brings the store back and leaves every addon
and preset behind. `agency/` is the one entry git cannot hold at all: it is
gitignored as fetched data, so the whole persona corpus `agency_sync` mirrors
exists only on the disk it was fetched to. Restore it without `--delete` (a snapshot of tracked files is older
than the checkout by construction); see
[state-restore.md](../docs/runbooks/state-restore.md).

**Local configuration.** `config.local.toml`, `config.local.json`, `.env` and
every `profiles/<name>.local.toml` are the one piece of machine state that
lives in the checkout rather than in `state/`, and they are gitignored, so a
lost checkout or a lost volume takes them with it and nothing else has a copy.
The three files are copied verbatim into a `config/` entry and the profile
overlays into `config/profiles/` (a snapshot that has none of them carries no
`config/` directory), which the weekly drill restores and byte-compares like
any other entry. They carry API keys, so the backup root is created
`chmod 700` and each file keeps its own mode; a snapshot, and the off-site
mirror that copies one, is as sensitive as the keys it holds. `config.toml`
and the committed `profiles/<name>.toml` are deliberately absent: they are
committed, and git is their backup.

**Device-global operator rules.** `~/.agents/AGENTS.md` is the first
instruction layer of every system prompt
(`resolveGlobalInstructionsPath`, `src/agent/system_prompt.zig`) and is not
the checkout's `.agents`: that one is a per-project directory under the
storage root, this one is per-device and lives in `$HOME`, in no repository. A
run with no `$HOME/.agents` skips the entry; it never fails the backup. A
snapshot that holds it carries a `home-agents/` entry, which a restore puts
back at `$HOME/.agents`.

**Operator-built CLI plugins.** `clanker <command>` resolves a bare
single-word command that no built-in claims against two tiers (PRD 0012), and
Tier 2 is a `clanker-<name>` executable on `PATH` or under
`~/.clanker/plugins`, exec'd with inherited stdio and trusted like anything
else the operator put on their `PATH` (`src/cli/cli_plugins.zig` resolves the
directory; bare `clanker help` lists the source). Those binaries are in no
repository and are in neither `~/.agents` nor `~/.config/clanker`, so no other
entry carried them: a lost storage root restored the transcripts, the
credentials and the device rules and left every operator-installed Tier 2
command gone, so those commands silently stopped resolving to a Tier 1 entry
or to anything. A snapshot therefore carries a `home-plugins/` entry,
owner-only, which a restore puts back at `$HOME/.clanker/plugins` (the
checkout's `cli-plugins/` in `checkout-data/` is the Tier 1 manifest half of
the same surface). A host with no `~/.clanker/plugins` skips the entry rather
than carrying a hollow one.

**The backup's own configuration.** `~/.config/clanker/backup.env` is the
whole `EnvironmentFile=` both units read: the off-site mirror, the retention
window, the drill's staleness bound and the scratch override. The installer
writes it once and never rewrites it, so a re-install on a replacement machine
reproduces the commented template rather than the destination the operator
set. A snapshot therefore carries the whole of `~/.config/clanker/` as a
`home-config/clanker/` entry — that file, and the out-of-tree tools PRD 0022
puts under `plugins/` (`agent.tools_dir`), which are operator-built and in
no repository — owner-only like the file (it can name a hostname and a
username), and a host with no such directory skips the entry rather than
carrying a hollow one. Without the backup configuration a restored store
comes back with the second failure domain silently unset, which is the one
backup setting nothing reports as missing: it only becomes visible when the
volume dies, and the snapshot is on that volume. Restore puts it back at
`$HOME/.config/clanker/backup.env`, owner-only.

`state` must resolve into the shared storage root. A run whose resolved backup
root would land inside the checkout itself (state never pointed at an external
root) is refused: a snapshot next to the data it protects is on the same disk
and dies with it, so it would only fake a backup. Point the three links at
sibling directories under an external storage root first.

**Failure domain.** Snapshots live under the same storage root as `state`
(`<storage_root>/backups/`, a sibling of the store), so they share the
store's disk: this posture protects the store against checkout loss
(re-clone, `git clean`), accidental deletion, and logical corruption, but a
loss of the storage-root volume itself takes the snapshots with it. If that
volume dies, there is no recovery from these backups — that is the accepted
single-failure-domain trade-off. To buy a second domain, set `CLANKER_BACKUP_OFFSITE_DEST` to an rsync
destination outside the storage root (another disk, or another machine:
`user@host:/vol/clanker-backups`); every successful run mirrors the whole
backup root there, and a failed mirror fails the run loudly rather than
leaving a silently stale second copy. It has to be a file: a timer-run
service starts with systemd's own environment, so exporting the variable in a
shell never reached the timer, and the second failure domain would have
silently not existed.
The mirror never gets `--delete`: local
retention prunes do not propagate, so one deletion path cannot destroy both
copies (reclaim mirror space with a deliberate manual `rsync -a --delete`).

The scheduled runs read that variable, and every other backup knob
(`CLANKER_BACKUP_RETENTION_DAYS`, `CLANKER_BACKUP_MAX_AGE_SECONDS`,
`CLANKER_BACKUP_ROOT`, `CLANKER_VERIFY_SCRATCH_DIR`), from
`~/.config/clanker/backup.env`, which `scripts/install-state-backup.sh`
writes as a commented template on first run and never rewrites. It is a
systemd `EnvironmentFile`: `KEY=value`, one per line, no `export`. A shell
export is not enough and does not reach the timer, because a user service
inherits the user manager's environment, not the login shell's; `clanker
doctor` reads the same file, so a shell whose export disagrees with it is
reported rather than believed.

That path is fixed at `~/.config`, not `$XDG_CONFIG_HOME/clanker`, and
`XDG_CONFIG_HOME` cannot change it: both units name
`EnvironmentFile=-%h/.config/clanker/backup.env` literally, since a unit
expands no variable there, and `EnvironmentFile=-` tolerates a missing file.
An installer that wrote the template under a custom `XDG_CONFIG_HOME` left
every setting in it read by nothing, and the off-site mirror it named
configured a second failure domain that silently never existed; the installer
now names such a file and tells the operator to move its settings.

`backup.env` is the only file either unit reads (both name it in
`EnvironmentFile=-`). An earlier installer also wrote a sibling
`state-backup.env` and the docs pointed operators there, so a
`CLANKER_BACKUP_OFFSITE_DEST` set in it reached no timer and the second
failure domain did not exist while looking configured; the installer now
names the dead file and tells the operator to move its settings, and
`clanker doctor` reads `backup.env` only. A `state-backup.env` on an already
installed machine is left in place (it may hold the only copy of a
destination) and reported, never deleted.
`clanker doctor` reads a local mirror and reports how it compares with the
store's newest snapshot, so a destination that stopped being written shows up
without waiting for the next backup run to fail; a remote `user@host:/path`
destination has no local directory to read, so doctor says it is configured
rather than claiming it holds anything.

**Restore verification.** A backup that has never been restored is a
hypothesis. `scripts/verify-backup.sh` restores a snapshot's entries into a
scratch directory, compares them byte-for-byte against the snapshot, opens
every restored database with `PRAGMA quick_check` (the search index warned
about, never fatal, for the reason above), and prints the copy time. A
restore that copies faithfully but does not load is a failure, not a pass.
Both scripts are exercised by `scripts/test_backup_state.py` and
`scripts/test_verify_backup.py`, which CI runs: nothing else in the build
executes them, so a regression in either reaches a machine as the first sign
of an incident. The install wires the drill as
`clanker-state-verify.timer`, a weekly drill
(Saturdays 03:17, catch-up run after downtime) so restore verification does
not depend on anyone remembering; run it by hand before every incident-time
restore so RTO stops being an unknown:

```bash
./scripts/verify-backup.sh               # newest snapshot
./scripts/verify-backup.sh <snapshot>    # a specific one, before restoring it
```

The entry set is derived from the snapshot rather than restated in the drill:
it copies every top-level directory the snapshot holds and byte-compares each.
A literal list in the drill is a second copy of the backup's entry list, and
the two drift — an entry `backup-state.sh` starts writing is then copied by
nobody and compared by nobody, so a broken copy of it passes the weekly drill
green. `state/` is the only required entry; a snapshot without it is not a
clanker snapshot and the drill says so.

Verifying the newest snapshot also asserts it is fresh: a perfect restore of a
three-month-old snapshot still means the RPO is three months. The bound is
`CLANKER_BACKUP_MAX_AGE_SECONDS`, default 7200 (four missed 30-minute timer
intervals); a drill of a snapshot you chose on purpose skips the age check.
When `CLANKER_BACKUP_OFFSITE_DEST` names a directory on this host, the drill
also fails when that mirror holds no `latest`, so a second failure domain that
stopped following the local root is not read as a healthy copy. A remote
`user@host:/vol/...` destination has no local directory to read, so the drill
notes that mirror freshness is unchecked.

The drill stages its copy in `restore-verify/` beside the store (override with
`CLANKER_VERIFY_SCRATCH_DIR`), not in `$TMPDIR`: the copy is store-sized, and
`/tmp` is a tmpfs on a stock Linux box, so a restore written there is RAM and
takes the machine down before the drill can report. `CLANKER_BACKUP_ROOT`
points the drill at snapshots that are not under `<storage_root>/backups`.

That staged copy is removed when the drill ends, and when systemd ends it for
running past the unit's `TimeoutStartSec=2h` — the signal that timeout sends
is handled, because an `EXIT` trap alone does not fire for it and every drill
the timer cut off left a full second copy of the store on the volume. Copies
left by a `SIGKILL`, or by a drill from before that handler existed, are swept
by the next run once they are older than `CLANKER_VERIFY_SCRATCH_STALE_HOURS`
(default 48; a live drill's copy is younger than that and is never touched).
`0` keeps every leftover copy, as `CLANKER_BACKUP_RETENTION_DAYS=0` keeps
every snapshot, and a value that is not an hour count warns and falls back to
the default — the sweep is what bounds the volume, so a typo must not quietly
skip it. `backup-state.sh` does the same for its own staging directory, and
the reason is the same in both: one full copy of the store per abandoned run
is how the volume the backup lives on fills up while every individual backup
still passes.

**RPO / RTO.** RPO is bounded by the timer interval: at most 30 minutes of
writes are lost, and `Persistent=true` runs a catch-up snapshot after downtime.
Retention (default 30 days) also bounds how far back a point-in-time restore
can go — restore any snapshot up to the retention window, not just the latest.
RTO is the time to copy a chosen snapshot back; `scripts/verify-backup.sh`
measures it on every drill (weekly via `clanker-state-verify.timer`; check
its last run before trusting an old number). Restore is a copy-out, never an
edit of `backups/`: see
[docs/runbooks/state-restore.md](../docs/runbooks/state-restore.md).

## Software bill of materials

`scripts/sbom.py` emits a CycloneDX 1.5 inventory of everything clanker ships
or builds against, read only from in-tree manifests (no network, no installs):
`build.zig.zon` (zwasm, vaxis), `vendor/toml/` (zig-toml),
`tools/ts/bun.lock` (assemblyscript + transitive deps),
`ui/vendor/README.md` (vendored web UI), and
`scripts/setup-python-wasi.sh` (optional kernel interpreter). Every component
carries the pin that actually fixes it — the zig content hash, the bun.lock
registry digest, or the committed vendored file path.

```bash
./scripts/sbom.py -o sbom.cdx.json
```

Output is deterministic (sorted components, stable serial number, no
timestamp unless `SOURCE_DATE_EPOCH` is set, which CI does), so the same tag
always produces the same document. CI smoke-tests generation on every run and
attaches `sbom.cdx.json` to each GitHub Release.

## Release artifact checksums

`scripts/release-checksum.sh` writes and verifies a `.sha256` sidecar per
release binary:

```bash
./scripts/release-checksum.sh create dist/clanker-v0.5.0-x86_64-linux-musl
./scripts/release-checksum.sh verify dist
```

The release matrix (`release-build` in `.github/workflows/ci.yml`) runs
`create` per target; the sidecar rides out with the binary because the upload
path is the same `clanker-*` glob. `release-publish` runs `verify` on the
merged artifact directory before `gh release create`, and both the binaries
and the sidecars are attached to the Release, so a consumer can check the
download:

```bash
sha256sum --check --strict clanker-v0.5.0-x86_64-linux-musl.sha256
```

`verify` fails on a checksum mismatch, on a directory with no sidecar at all,
on a `clanker-*` binary that has no sidecar beside it, and on a directory
missing any target the matrix builds. macOS has no `sha256sum`, so the script
uses `shasum -a 256` there; both write the same sidecar format.

The first three checks are per-file, so each passes vacuously on a directory
holding fewer binaries than a release is made of: a dist with two of the four
shipped targets verified clean and published as a release missing an
architecture. `verify` therefore also requires one binary per target, reading
that list out of the `release-build` matrix rather than restating it — the
matrix is the one place that says what a release is made of, so a target added
there and not published is refused at the publish step instead of noticed by
whoever tries to install it. A matrix that cannot be read is a hard failure,
not an empty list:

```bash
./scripts/release-checksum.sh targets   # print what verify requires
```

`scripts/test_release_checksum.py` drives the shipped script over a complete
dist, one missing a target, one with an unpaired binary and one tampered; CI
runs it (`Check release checksum contract`) because `release-publish` is the
last thing standing between a broken release and a published one.

## Release contract

`scripts/release-check.sh` refuses a tag, a changelog, a manifest and an
executable that describe four different releases:

```bash
./scripts/release-check.sh v0.11.1 zig-out/bin/clanker
./scripts/release-check.sh manifests v0.11.1
```

The two-argument form runs everything, including `--version` on the binary. The
`manifests` form runs the half that needs no executable — tag shape,
`build.zig.zon`, the secondary `package.json` versions, and the dated
`CHANGELOG.md` section — and that is the form the tag's `release-publish` job
uses, because nothing in CI can run the `aarch64-linux-musl` binary to ask for
its `--version`. Running it in the
publish job puts the version check on the last step before a release is created,
which is the cheapest place to notice a mismatch; re-running that job after a
later failure uploads onto the existing release with the identical bytes
instead of refusing the tag outright.

## macOS binary inspection

The release matrix builds both macOS targets on Linux. `scripts/check-macho.py`
checks what can be read without running them: Mach-O type and architecture,
minimum macOS 15.0, no library besides libSystem, and on arm64 an ad-hoc
signature whose page hashes match the file:

```bash
./scripts/check-macho.py aarch64-macos out/aarch64-macos/bin/clanker
```

`release-smoke-macos` then starts both binaries on a Mac before
`release-publish` runs. `scripts/test_check_macho.py` covers the refusals.
