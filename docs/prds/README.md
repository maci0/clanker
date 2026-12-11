# PRDs

Product requirement docs for clanker. Schema and quality bar:
[`TEMPLATE.md`](TEMPLATE.md). Roadmap narrative and Done/Planned index:
[`../ROADMAP.md`](../ROADMAP.md). Architecture decisions that constrain
PRDs: [`../adrs/`](../adrs/).

## Quick start

See every PRD, with the unfinished work first:

```bash
clanker prd
```

Check what a Draft has to pin down before it counts as planned:

```bash
clanker prd checklist
```

Find out whether a feature is already specified, and what decision constrains
it:

```bash
clanker prd search "kanban board"
```

Open a numbered scaffold:

```bash
clanker prd create "Scheduled runs" "Nothing fires unless something outside clanker invokes it" "1. Fire due entries on a cron spec"
```

Read one in full:

```bash
clanker prd open docs/prds/0009-schedule.md
```

The same actions are the `prd` tool's, which is what the CLI calls.
Everything below is detail.

## How to read Status

| Status | Meaning |
|---|---|
| **Draft** | Not built; Design must settle blockers + Implementation phases |
| **In progress** | Partially built; Status names what is live vs open |
| **Partial** | Some surfaces shipped, the rest still open; Notes names them |
| **Shipped** | Code is the source of truth; PRD tracks behavior + known drift |

A Draft is not "planned properly" until: Dependencies are named, blocking
open questions are decided in Design (not parked under Open questions),
and Implementation lists checkable file-level phases.

## Inventory

| PRD | Title | Status | Notes |
|---|---|---|---|
<!-- inventory:prd:start -->
| [0001](0001-chatrooms.md) | Chatrooms & peer messaging | Shipped | Transport may become historical if 0011 ships |
| [0002](0002-kanban-board.md) | Shared kanban board | Shipped | |
| [0003](0003-run-todos.md) | Run todo checklists | Shipped | Private vs shared; room todos removed |
| [0004](0004-autoresearch.md) | Autoresearch | Shipped | |
| [0005](0005-repl-tui.md) | REPL / TUI | Shipped (gaps) | Multi-line (0040), `/attach` (0041), iteration-limit landing, and truecolor autodetection shipped; first-run hint and drag-drop/image paste open |
| [0006](0006-webui.md) | Web UI | Shipped | |
| [0007](0007-memory.md) | Memory layer | In progress | Builtin path shipped; pluggable embedder/vector keys deleted, not stranded; every-turn inject is 0048 |
| [0008](0008-arena.md) | Arena | In progress | Phase 3 (multi-instance) open |
| [0009](0009-schedule.md) | Scheduled runs | Shipped | (Fixed) sweep-exit Known issue; per-entry `goal` open |
| [0010](0010-plugin-manifest-sdk.md) | Plugin manifest SDK | Shipped | Out-of-tree list → 0022 |
| [0011](0011-clanker-mesh.md) | Clanker mesh | In progress | Serve listener + `clanker mesh` + HTTP join/leave/status/pending in; `ck_mesh` guests and Phase 3 share open |
| [0012](0012-surface-plugins.md) | Surface plugins | Shipped | Web UI, TUI slash-command scan and CLI two-tier all shipped (TUI/CLI 2026-08-20) |
| [0013](0013-ttsr.md) | TTSR | Shipped | Substring/`*` abort-and-retry; fire log and `ttsr_fires` counter open |
| [0014](0014-hashline.md) | Hashline edit format | Shipped | `hashes:true` + `op:hashline` |
| [0015](0015-advisor.md) | Advisor | Shipped | Off by default; fail-open |
| [0016](0016-eval-kernel.md) | Eval kernel | In progress | Persist/reset/SIGTERM shipped; JS, bridge, venv open |
| [0017](0017-dap.md) | DAP | In progress | Framing + debug tool + fake-adapter tests; live lldb optional |
| [0018](0018-snapcompact.md) | Snapcompact | Draft | Opt-in; default stays LLM compact |
| [0019](0019-github-fs.md) | GitHub filesystem | Shipped | `gh_read` + file cache; sqlite still open |
| [0020](0020-auto-thinking.md) | Auto thinking | Shipped | Opt-in classifier; selects a 0024 row |
| [0021](0021-smart-commit.md) | Smart commit | Shipped | `clanker commit` + guest grouping; `commit.model` open |
| [0022](0022-out-of-tree-tools.md) | Out-of-tree tools | Shipped | `tools_dir` is a list; last-listed wins |
| [0023](0023-webui-model-config.md) | Web UI model config | Shipped | Writes `config.local.toml` only; the running serve reloads into it (`ConfigWatch`) |
| [0024](0024-sampling-profiles.md) | Sampling profiles | Shipped | Use-case table fills empty knobs |
| [0025](0025-fallback-provider-chain.md) | Fallback provider chain | Shipped | Reactive list; vision path unchanged |
| [0026](0026-llm-proxy.md) | LLM compatibility proxy | In progress | Serve surface landed, off by default; e2e not wired |
| [0027](0027-write-goal.md) | write-goal drafting | Shipped | Draft-only; persistence and execution live in 0035 |
| [0028](0028-hooks-bridge.md) | Lifecycle hooks (Claude Code bridge) | Shipped | Five events, bounded policy runner, black-box fixture |
| [0029](0029-loop-hygiene-guard.md) | Loop-hygiene guard | Shipped | Consecutive canonical-call reminders; configurable thresholds/exclusions |
| [0030](0030-acp-server.md) | ACP server (`clanker acp`) | In progress | initialize/authenticate + session/new/prompt/cancel framing live; Agent binding, `session/update`, `session/request_permission` open |
| [0031](0031-tool-result-pruning.md) | Deterministic tool-result pruning | Shipped | Request-only head/tail pruning; saved transcripts stay exact |
| [0032](0032-mcp-client-bridge.md) | MCP client bridge | In progress | `[mcp_servers.*]` parsing + `modules.mcp_client` gate landed; transport/dispatch/reconnect/list open |
| [0033](0033-agent-presets.md) | Agent presets | Shipped | supersedes the Feynman "role prompt files" note |
| [0034](0034-session-subprocs.md) | Session subprocess inspector | Draft | Lists/kills 0016 registry rows from doctor + a guest |
| [0035](0035-goal-lifecycle.md) | Goal lifecycle capabilities | Shipped | Draft, persist, and execute are independent |
| [0036](0036-sixel-mascot-rendering.md) | SIXEL mascot rendering | Shipped | Kitty → SIXEL → Unicode cells implemented; manual terminal matrix open |
| [0037](0037-decision-and-spec-stores-on-the-cli.md) | Decision and spec stores on the CLI | Shipped |  |
| [0038](0038-http-endpoints-for-the-record-stores.md) | HTTP endpoints for the record stores | Shipped |  |
| [0039](0039-repl-block-level-markdown-tables-block-quotes-nested-lists.md) | REPL block-level markdown: tables, block quotes, nested lists | Shipped |  |
| [0040](0040-repl-multi-line-input-shift-enter-newline-enter-submits.md) | REPL multi-line input: Shift+Enter newline, Enter submits | Shipped |  |
| [0041](0041-repl-image-multimodal-input-attach-and-drag-drop-to-image-in.md) | REPL image/multimodal input: /attach and drag-drop to image_in | In progress | `/attach` + image_in plumbing shipped; drag-drop/image paste external follow-up |
| [0042](0042-config-profiles-profile-and-dump-config-file-overlay.md) | Config profiles: --profile and --dump-config (file overlay) | Shipped | `profiles/<name>.toml` overlay + merged dump |
| [0043](0043-external-coding-agent-driver-acp-client-headless-fallback.md) | External coding-agent driver (ACP client, headless fallback) | In progress | Goals 1–6 shipped (ACP image ContentBlocks over HTTP + TUI `/attach`); headless image argv open |
| [0044](0044-per-session-sqlite-store-with-an-append-only-event-stream.md) | Per-session SQLite store with an append-only event stream and mesh replication | Shipped |  |
| [0045](0045-provider-extra-body.md) | Provider extra_body | In progress | phase 1 shipped; env overlay + per-model extra_body open |
| [0046](0046-anthropic-cache-cold-warning.md) | Anthropic cache-cold warning | In progress | phases 1 and 3 shipped; turn_stats segment open |
| [0047](0047-structure-aware-grep-outline.md) | Structure-aware grep outline | In progress | rg/ast-grep/host-fallback outline shipped; seen-set truncation open |
| [0048](0048-passive-memory-inject-on-every-turn.md) | Passive memory inject on every turn | Draft |  |
| [0049](0049-file-touch-notify-for-live-sessions.md) | File-touch notify for live sessions | Draft |  |
| [0050](0050-foreign-session-import.md) | Foreign session import | Draft |  |
| [0051](0051-first-class-browser-catalog-tool.md) | First-class browser catalog tool | Draft |  |
| [0052](0052-composer-path-mention-expander.md) | Composer @path mention expander | In progress | REPL expansion shipped; web composer + @ picker open |
| [0053](0053-session-permission-modes-on-confirm-writes.md) | Session permission modes on confirm_writes | Draft |  |
| [0054](0054-operator-compact-with-optional-hint.md) | Operator /compact with optional hint | In progress | TUI /compact hint shipped; web UI hint field open |
| [0055](0055-markdown-session-export.md) | Markdown session export | In progress | format=md + CLI .md inference shipped; TUI /export-md open |
| [0056](0056-goal-queue-started-only-on-complete.md) | Goal queue started only on complete | Draft |  |
| [0057](0057-nested-explore-plan-coder-presets.md) | Nested explore/plan/coder presets | Draft |  |
| [0058](0058-repl-mid-stream-inject-via-steer.md) | REPL mid-stream inject via steer | Shipped | Composer-as-steer-box shipped differently than drafted; no `/steer` command, no Ctrl-S binding |
| [0059](0059-port-every-web-ui-view-onto-tailwind-4-and-a-shadcn-shaped.md) | Port every web UI view onto Tailwind 4 and a shadcn-shaped component kit | Shipped |  |
<!-- inventory:prd:end -->

## Recommended build order (Drafts and open in-progress work)

Packaging and reliability first, then agent-loop quality, then heavy
optional subsystems. Shipped PRDs (0021, 0033, …) are not listed.

1. **0016** supervisors / **0017** DAP — the remaining 0016 phases (JS kernel, venv bridge) and 0017's live-lldb follow-up
2. **0018** / **0011** — opt-in or larger surface work
3. **0030** — ACP server session methods (`session/update`, `session/request_permission`, and the Agent binding for `session/new` + `session/prompt`)
4. **0032** — MCP client bridge (largest: needs a new registry dispatch kind; soft-depends on 0016 for a long-lived subprocess handle)

## Editing rules (short)

1. Goals ↔ Acceptance must cover each other.
2. Never leave empty Known issues.
3. Bugs go in Known issues; unresolved product choices go in Open questions
   only when they do **not** block starting Implementation.
4. When code drifts, fix the PRD the same day (Status + Design + Acceptance).
