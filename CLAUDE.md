@AGENTS.md

# Use clanker's own tooling: mandatory

Use these verbs only within the current task's permissions. Tool preference
never authorizes network calls, credential linking, commits, or cleanup.

**If clanker implements a verb for the task, you must use that verb.** Ad-hoc
shell (`grep`, `find`, `rm`, hand-written markdown, a hand-rolled `git`
sequence) is the fallback for what clanker does not implement, never the
default. Reaching for shell when a verb exists is a defect, not a shortcut.

Before starting any task, ask: *does clanker already have a verb for this?*
The [command reference](docs/commands.md) lists common tasks. `clanker --help` and `clanker <verb> --help`
answer the rest. Search records with `clanker reports search` / `clanker rfc
search`, not `grep`; source search is `rg` (and `ast-grep` / `sg` for
structure), not a `grep -r` walk. Clean up with `clanker janitor`, not `rm` or
`find -delete`. Commit with `clanker commit`, verify with `clanker gate`.

The reason is the plugin boundary, not convenience. clanker is both the program
you are changing and the program you work with. Nearly every verb below is a
sandboxed WASM guest plus a manifest, and the CLI, the web UI, and the agent all
call that one implementation: `toolText` / `toolJson` in `cli.zig` are that
call. Reaching for `grep`, `find`, or hand-written markdown builds a second
implementation that drifts from the first, skips the descriptor's path and
command policy, and leaves no durable record. `clanker reports search` reads the
same store the agent reads; a `grep` over `docs/` does not.

**Check before you assert.** A verb's purpose is written down, and AGENTS.md
owns the record taxonomy and the search-before-deciding rule. `--help` is the
surface, not the design.

## Command reference

Use the [command reference](docs/commands.md) for records, scheduled runs,
the shared board, worktrees, commits, cleanup, serving and plugin tools.
Read the relevant section before changing shared state. Preserve user
work, respect the requested scope and confirm the plan before applying it.
For a hand-made worktree, run `clanker worktree prepare` before the first
model call and build guest tools locally with `zig build tools`.

## Finishing a change

A consumer-visible change is not done when the code passes. Land it in the
documents too, or the next reader learns the feature from source:

- `CHANGELOG.md`: every consumer-visible change, Keep a Changelog format,
  under `## [Unreleased]`. This is the one most often forgotten, and no gate
  will remind you: `release-contract` checks release-file structure only,
  never the diff, so a missing entry ships green (see
  docs/reports/investigations/2026-08-24-release-contract-never-reads-the-diff.md).
  Records-only and internal-docs-only changes are exempt: not consumer-visible,
  no entry.
- `RELEASES.md`: release and version policy. `build.zig.zon` is the single
  source of truth for the version; a release needs an immutable
  `vMAJOR.MINOR.PATCH` tag and a matching dated CHANGELOG section.
- `README.md` and `docs/README.md`: a new operator verb belongs in both, the
  second with its runnable commands and its store.
- `AGENTS.md` and this file: when the change alters how an agent should
  work, not merely what exists.

AGENTS.md is a living document, and its § Living document states the fold-it-
back rule. Verify with the gate rather than by eye:

```bash
clanker gate
```

The gate list and what each one pins are in AGENTS.md § Build & test.
`zig build e2e` is separate and is not part of it.

For a fresh checkout or worktree, follow the bootstrap in AGENTS.md:
`zig build --fetch=all`, then `scripts/apply-patches.sh`, then `zig build`.
Fetching extracts the dependencies without compiling; an ordinary build
refuses pristine upstream trees until the local patches are applied.

Every command takes `--help`; read it before guessing at flags.
