# Changelog

This file records consumer-visible changes. It follows Keep a Changelog; version
numbers follow the policy in [RELEASES.md](RELEASES.md).

## [Unreleased]

### Changed

- Contributor tooling runs on Bun 1.5.0, and `bun check` replaces `tsc`.
- The macOS release binaries are built on Linux. Both are started on a Mac
  before a release is published.

## [0.17.0] - 2026-12-12

### Breaking

- Source builds require Zig 0.17.1. Switch from Zig 0.16.0 to 0.17.1, then
  run `zig build --fetch=all` and `scripts/apply-patches.sh` before building.
- The macOS binaries require macOS 15 or later. Upgrade macOS before
  installing v0.17.0. On macOS 13 or 14, keep using the v0.16.0 binary.

### Fixed

- Parallel WASM tools on musl use each worker's own stack bounds.
- Web UI requests use the current worker's stack guard when sharing a WASM guest.
- On macOS, hooks, sandbox commands, and build gates can inherit the current directory.
- Closing a debugger session preserves it until the last caller releases it.

## [0.16.0] - 2026-12-12

Compatibility-breaking minor. The changes that stop a config loading, refuse
an invocation, or change an answer are under Breaking, each with the edit that
keeps it working; the rest are additive or fixes.

### Breaking

- Config load refuses zero-valued mesh and chatroom knobs that previously
  loaded and then could not work: `[mesh].listen_port`, `ping_interval_seconds`,
  `max_members`, `max_pending_joins`, `prompt_timeout_seconds`, `max_frame_bytes`,
  `max_file_bytes` (all must be at least 1), `[mesh].file_chunk_bytes` (must be
  in `1..max_file_bytes`), and `[chatrooms].max_history` (must be at least 1).
  Port 0 bound an ephemeral port peers could not reach, a zero frame cap
  refused every frame, and `max_history = 0` emptied every room. Migration:
  delete the zero entry to take the default (7420, 15s, 32, 8, 120s, 1 MiB,
  32 MiB, 32 KiB, 500 respectively) or spell a positive value; there is no
  spelling of "unbounded" or "off" here, so a large number does that job.
- A boolean flag given a value (`--quiet=false`, `--help=true`,
  `janitor --yes=false`) is now a usage error (exit 2) instead of setting the
  flag anyway. Migration: drop the `=false` (or the flag); value flags keep
  `--flag=value`. `clanker --version --help` and `--help --version` now honour
  the first of the pair instead of the last, and `clanker help session export`
  prints the two-word command's page instead of refusing the second word.
- `clanker graph <missing-run>`, `clanker preset show <missing>` / `preset new`
  on an existing name, and `clanker workflow show <missing>` exit 2 instead of
  1. Scripts branching on 1 for "not found" must branch on 2.
- `POST /api/chat/message` and `GET|POST /api/sessions/<id>/events` admit by
  the connection's source host, never the body's `from`/`owner`: a configured
  peer speaks from its configured host under its configured name, loopback
  speaks as this instance, and any other host answers 403
  `{"ok":false,"error":"unknown peer"}` (erase answers `erase refused`).
  Migration: configure the peer's host in `[[peers]]` and deliver from it; a
  same-host caller is loopback and needs no entry. A request a handler returns
  without answering now answers `500` `{"ok":false,"error":"request not
  answered"}` instead of a hangup with no response.
- Non-finite model parameters (`temperature`, `top_p`, per-model costs) are
  refused at load instead of passing every range check (every comparison on
  NaN is false) and reaching sampling math or the cost ledger. A catalog price
  that is negative or non-finite is dropped instead of applied. Migration:
  name a finite value in range.
- Theme keys `--violet` / `--violet-text` are removed from every shipped theme
  and the `text-violet`/`bg-violet` utilities no longer exist; the icon key
  `rocket` is renamed `actuator`. Migration: use `--accent`/`--accent-text`
  (what violet aliased) and `icon("actuator", …)`; a custom theme may redeclare
  the keys itself, but no shipped view reads them.

### Added

- `clanker version -o json` and `clanker schema` stamp an `optimize` field
  (`Debug`/`ReleaseSafe`/`ReleaseFast`/`ReleaseSmall`) beside the version, and
  the text `--version`, `doctor` header, and `clanker-proxy --version` carry
  `optimize=<mode>` too, so a timing taken from a Debug build cannot pass for
  the shipped ReleaseSafe bytes. The CLI Spec tables declare the field.
- `clanker schema` lists the `--no-worktree` and `--no-proxy` negations beside
  their positive flags.
- Mesh admission honours `[mesh].max_members` (clamped to the fixed table):
  a JOIN into a full table is refused honestly instead of acked and registered
  nowhere; a re-JOIN from an id already in the table reuses its slot.
- A review prompt for the HTTP surface (`docs/prompts/http-review.md`):
  route status mapping, HEAD/framing on kept-alive connections, header
  hygiene, saturation responders, and proxy `/v1/*` fidelity, fenced from
  the sandbox, plugin-shape, and concurrency reviews.

### Fixed

- The improve loop refuses to run again when `state/improvements.jsonl` is a directory: the bounded tail read reported it as empty history, so the dedup gates ran with no memory.
- `clanker version --help` fits 80 columns.
- The `opencv` tool's runtime-fetched Python packages are now range-capped and inventoried: `opencv-python-headless>=4.14,<4.15` and `numpy>=1.26,<2` (were `~=4.14`, which admits 4.15+, and `numpy<3`, which admitted a future major), the host refuses any other `--with` spec on the `uv` exec line, and the release SBOM names both as optional BSD-3-Clause components instead of shipping without them.
- The HTTP server loop's peer-host capture dropped an `orelse` on the non-optional socket address that kept the host binary from compiling.
- A filtered `zig build test -Dtest-filter=...` run now skips the bun JS suites and the clispec check (they took no filter, cost ~50 bun spawns per Zig-only iteration, and failed the loop outright on a machine without bun). Unfiltered runs are unchanged.
- A fresh clone's missing-patch refusal now names the full bootstrap (`zig build --fetch=all`, then `scripts/apply-patches.sh`) instead of a patch step that cannot work before extraction.

## [0.15.0] - 2026-12-12

### Added

- Declared GPL-3.0-or-later for original code and documented a private security reporting contact.

### Fixed

- Process-registry test cleanup signals only owned child processes; numeric placeholder PIDs could terminate the build runner in a container.
- File-view tests use distinct module URLs for each render; millisecond timestamps could reuse a cached module without registering the fresh view.
- Refreshed stale threat-model source citations and their checked locations.

### Changed

- The web UI drops decorative template section dividers and hover motion.

## [0.14.0] - 2026-10-15

### Added

- `clanker schema` prints the CLI Spec 0.3 document for this command line. `clanker schema <command>` keeps that command and any name that starts with it. The document stays JSON when stdout is a pipe or `-o text` is set, and the command reads no config.
- Data commands accept `-o` / `--output` with `auto`, `text`, or `json`. `auto` stays text, including on a pipe. `clanker doctor -o json` prints one document whose `items` are the checks (`section`, `status`, `label`, `detail`). `clanker version -o json` prints the name and the version.
- A failure under `-o json` ends with one error envelope on stderr (`kind`, `message`, `hint`) and the same exit code as text mode: 2 when the invocation is rejected, 1 when the command ran and failed, when the REPL has no terminal, or when `commit` asks for confirmation and stdin is not a terminal.

### Changed

- The MCP server pages `tools/list` (`limit`, `cursor`, `truncated`, `nextCursor`), gives every tool an object input schema and the annotations the registry already records, and returns a tool error when a call fails or its text exceeds the response limit. Logs stay on stderr. Stdout stays JSON-RPC. A `tools/list` with no `limit` still returns every tool in one response, as before; `truncated` and `nextCursor` only appear when a page is cut.

## [0.13.0] - 2026-10-03

### Security

- Every component in the release SBOM now carries its license. `bun.lock`
  records no license field, so the document named 159 of its 169 components
  with an empty `licenses`, among them MPL-2.0 `lightningcss` (reached through
  `@tailwindcss/cli` -> `@tailwindcss/node`, so no manifest names it) and
  `Apache-2.0` `binaryen` (the pinned AssemblyScript nightly). Those are
  dev-only, so nothing shipped under an undisclosed obligation, but a
  downstream license scanner reads the CycloneDX `licenses` field and found
  nothing to check. Each package's declared identifier is now recorded in
  `tools/deps/npm-licenses.json` and stamped into the document, with
  `MPL-2.0` and `0BSD` emitted as SPDX ids rather than free text so a policy
  can match them. `scripts/test_sbom.py` fails when a lockfile gains a package
  that table does not cover, and `THIRD_PARTY_LICENSES.md` names the
  transitive grants no manifest mentions.
- HTTP request framing: both the web UI server and proxy server refuse
  ambiguous request framing with HTTP 400. Requests carrying duplicate or
  conflicting `Content-Length` headers, comma-separated length lists, or
  unsupported `Transfer-Encoding` codings are rejected rather than parsed under
  first-wins or treated as empty bodies, closing CL.TE and TE.CL request
  smuggling vectors (RFC 9112 §6.3). Breaking for any client or intermediary
  that sends chunked request bodies, duplicate `Content-Length` headers, or a
  `Transfer-Encoding` coding: those now get a 400 where older builds read a
  body (or an empty one) and went on. Send one `Content-Length` and no
  `Transfer-Encoding`.
- Chatroom inbox prompt fences: neutralized harness fence markers in incoming
  messages, preventing message payloads from breaking out of prompt framing.

### Fixed

- State backups: `backup-state.sh` backs up operator-built Tier-2 CLI plugin
  executables in `state/plugins/`, validates `rsync` presence before staging
  directories, and replaces Linux-specific paths with POSIX-compatible
  locations for macOS support.
- Mesh replication: preserve the steered session flag during mesh replica
  writes.
- Subprocess lifecycle: signal the captured child PID directly when escalating
  process termination to avoid leaving orphaned children.
- Command palette: accurately report truncated search result counts, and prompt
  for confirmation before playlist removals in the music plugin.

### Changed

- Update CLI module: moved `update.zig` to `src/cli/update.zig` to conform
  with the `src/` top-level directory allowlist.
- Compiler and build stability: pinned the exact Zig compiler patch release in
  `build.zig.zon` and sorted brand asset generation deterministically.
- CI tag concurrency: disabled in-progress job cancellation on version tag
  pushes so artifact publishing runs to completion without matrix interruption.

## [0.12.0] - 2026-10-02

Compatibility-breaking minor. The changes that stop a config loading are under
Breaking, each with the edit that keeps it loading; the rest are additive or
fixes.

### Security

- `POST /api/a2a/message`: the reply cache no longer replays one task's agent
  answer to a different caller. The route is unauthenticated, so every local
  client shared one id namespace; a request reusing another request's id was
  answered with that request's stored output. Replay now requires the id and
  the task text to agree, and a string id is no longer the same key as the
  integer with the same spelling.

### Breaking

- Config load refuses a `base_url` that is not an `http://` or `https://` URL:
  `providers.<name>.base_url` and the per-model `models.<provider/model>.base_url`
  override. Both are concatenated onto the wire path, so a bare host
  (`api.example.test/v1`) or an empty value used to load and then failed as an
  opaque transport error on the first chat request; load now names the provider
  or model. `kind = "vertex"` and `"vertex_anthropic"` are exempt — their
  adapter builds the host from `project`/`location`, so an empty `base_url`
  stays correct. Migration: prefix the value with the scheme it was missing
  (`base_url = "https://api.example.test/v1"`). A keyless local endpoint is
  unchanged (`http://127.0.0.1:11434/v1`).
- Config load refuses a secret-source key that is not a name a shell can export:
  `providers.<name>.api_key_env` and `[serve].proxy_token_env`. The rule is
  letters, digits, `_`, `.` and `-`, non-empty. `api_key_env` previously refused
  only the empty string and `proxy_token_env` accepted anything, and both
  resolvers answer `null` for a name no child process can carry, so
  `proxy_token_env = "CLANKER PROXY TOKEN"` left the proxy serving
  unauthenticated while the startup warning named an unset variable. Migration:
  rename the variable to a shell-valid name in the config and in the
  environment it is exported from. `.env` applies the same rule to the names it
  *defines*: a line whose key is not shell-valid is now skipped with a warning
  naming the line instead of loading a value no child or next launch could see.
- Config load refuses `[serve].host` and `[mesh].listen_host` that is not a
  bindable IP literal (`0.0.0.0` and `::` included). The mesh listener parsed
  the value as an IP and, when it did not parse, silently bound loopback while
  logging the address the operator had configured, so the peers were told to
  reach a host the process was not listening on; `[serve].host` is refused on
  the same rule so the two bind keys cannot disagree about the same string.
  Migration: a hostname or a `host:port` pair in either key becomes the
  corresponding IP literal (`host = "127.0.0.1"`, `listen_host = "0.0.0.0"`).

### Added

- Agent hook & graph UI: report mid-turn compaction through an Agent hook and
  surface all graph nodes.

### Changed

- `clanker gate`: the web UI first-paint budget now bounds the page's own
  document. The `ui/app/index.html` cap was a row in the per-file table, which
  is consulted per referenced URL — and no tag in the page names its document,
  so the row matched nothing and the render-blocking response had no ceiling at
  all. The document is measured where it is read, and in the bytes the browser
  receives: `webui_strip.zig` already removes first-party comments before a
  response is written, so 13 KB of the 110 KB source is prose no visitor
  downloads. The eager total also moved from 1.6 MB to 905 KB against a
  measured 786,664 bytes, because the 2026-08-25 figure predates the feature
  views, the runs surface and the cabinet sheet being split out and deleted,
  and the old number left 813 KB of slack the budget could not notice.
- HTTP API: a wrong method on a known route answers `405 Method Not Allowed`
  with an `Allow` header naming the methods it takes, instead of the bare 404
  an unknown URL gets. HEAD requests are unchanged.
- `GET /api/sessions/<id>`, `POST /api/sessions/<id>/fork` and
  `POST /api/sessions/<id>/compact` answer `500` (and log the cause) when the
  session database exists but cannot be read, and reserve `404` for a session
  that is genuinely not there. A corrupt or unreadable database previously
  answered `404`, so a client branching on "no such session" also swallowed
  the server fault behind it.
- `config_view` (`clanker config view`): a `config.local.toml` that exists but
  cannot be read is now a refusal, not an absent file. A whole-file dump
  reported the committed `config.toml` alone, hiding the settings actually in
  force, and `config set` read the unreadable override as an empty document —
  then wrote back the one key it was setting, so the operator's entire local
  override was replaced while the reply named only that key as the change.
- `POST /api/knowledge/<id>/sync`: the reply carries `unindexed` (only when
  nonzero) counting documents stored but missing from the search index. The
  `knowledge` tool's `add_doc` reply now includes `indexed`, plus
  `index_error` when the index write failed.
- Release publishing: the tag's `release-publish` job now compares the tag with
  `build.zig.zon`, `package.json` and `CHANGELOG.md` before creating anything,
  through the new `scripts/release-check.sh manifests vX.Y.Z` mode. The
  cross-compiled targets carry no runnable binary, so their bytes previously
  reached the Release with no check of that kind; the mode needs no executable.
  The job is also re-runnable: where `gh release create` refused a tag that
  already had a release, it now uploads onto that release with the same bytes.

### Fixed

- Copy buttons select and focus the labelled fallback input when the Clipboard API is unavailable. The input is removed when focus leaves it.

- `clanker doctor`: the network exposure section reads `CLANKER_HOST` as well
  as `[serve].host`, matching the two layers `clanker serve` actually binds
  from. Reading only the file reported a LAN-exposed proxy with no effective
  `proxy_token_env` as `[OK]` under the environment variable every service
  file sets. Each line now names the layer it read; a `--host` flag is still
  invisible to doctor.

- Commit subjects & alarms: cap commit messages on codepoint boundaries to avoid
  splitting multi-byte UTF-8 characters, and deduplicate reminders under canonical
  Unicode equivalence.

- A `ck_tool` nested call is bounded by the *callee's* descriptor, so every
  field the callee's `*.tool.json` decides is now taken from it rather than
  inherited from the caller. Two shipped descriptors declared `fs_read_only`
  and can call any non-internal tool, so a nested `edit_file` / `file_ops` /
  `patch_apply` ran under the caller's flag and every write came back denied.
  The other direction: a tool reached through `ck_tool` inherited the caller's
  `session` grant, so one that never asked for the session store answered
  `ck_session` in full. `ck_fs_read_if`/`ck_fs_write_if` are unchanged — only a
  nested call's descriptor is re-read.

- `write_note` and `POST /api/feedback` dedup under a compare-and-swap
  (`ck_fs_write_if`) instead of a read-then-append. Two identical calls racing
  (tools in one turn run in parallel; a retry of a call whose reply was lost)
  both read a file without the note and both landed, so the store could hold a
  duplicate pair. A repeat now answers `duplicate: true` and writes nothing.

- Mesh session replication keeps one fan-out cursor per peer instead of one
  per session. A single cursor was advanced past a tail that reached only some
  peers, so a single unreachable peer stranded every other peer permanently:
  the next push read the advanced cursor, found an empty tail, and returned.
  The per-peer cursor (`fanned:<peer>`) makes "delivered to this peer" the only
  thing a stored cursor claims; a peer that took nothing is re-offered the
  tail. The old `mesh_last_fanned` meta key is not read, so an upgraded owner
  re-offers its recent tail once and then resumes.

- Hooks, retrieval and DAP: a hook that writes output the runner cannot read
  (not a JSON object, or invalid JSON) now logs a warning naming the command
  and treats the hook as having no verdict, instead of reading a `deny` its
  author wrote but did not encode as an `allow`. Exit code 2 still denies
  regardless. A tool result that is not valid UTF-8 stays a JSON string at
  the spill and skill boundaries instead of a parse error, and a DAP reply that
  cannot be built is reported rather than dropped.

## [0.11.1] - 2026-09-29

### Security

- Web UI: the vendored Preact is upgraded from 10.27.2 to 10.27.3, which
  fixes a JSON VNode injection (GHSA-36hm-qxxp-pg3m, high). `ui/vendor/README.md`
  now records exact upstream versions for Preact, htm and signals-core, which
  is how the affected release was identified.

### Fixed

- The SBOM describes each vendored web module that is also an npm dependency
  as one component, carrying its vendored path and digest, instead of two
  entries with the same `bom-ref`.

- Web UI: the page no longer scrolls behind the app shell when a view jumps
  to a section (screen-reader status lines stretched the document); the theme
  button shows the theme name instead of a clipped `theme: …`; the music dock
  sits under the phone navigation drawer instead of over it; an empty System
  progress log no longer draws an empty box; hints and empty states use the
  body font with no letter-spacing.
- Brand guide contrast table now measures the sidebar's text and
  current-page marker; `DESIGN.md` and the brand guide describe the shipped
  sidebar-and-cards layout.

## [0.11.0] - 2026-09-29

### Added

- WCAG AA contrast for every palette the web UI ships: the day and night
  cabinet in `tailwind.src.css` and every named theme in `themes/`. Includes
  a contrast regression test suite (`ui/app/contrast.test.ts`) and a
  standalone browser icon directory at `docs/brand/icons.html`.
- Web UI rail iconography and Headlamp layout styling: every destination in the
  rail wears an icon from the `icons.js` grid, paired with aligned typography and
  brand icon assets in `docs/brand/icons/`.
- Tool call latency tracking in the `/api/metrics` snapshot, with cumulative
  latency buckets (`le_100`, `le_1000`, `le_10000`).

### Fixed

- A2A delegation deduplication: retried delegations deduplicate on their
  JSON-RPC id, evicted response bodies are properly freed without memory leaks,
  and entry counts are bounded at `max_entries`.
- Child process lifecycle: bound process termination with SIGKILL escalation
  to prevent hangs on wedged children.
- Mesh replication: close mesh join leaks, propagate session erasure across
  mesh session replicas, and prevent socket double-close descriptor races on leave.
- Job execution: bound second-waiter spins and exec-child exit hangs.
- Web UI: respect reduced motion preferences, trap Tab navigation inside
  dialogs, and allow the navigation rail to scroll before the conversation list
  collapses.
- Preset safety: refuse unloadable presets rather than silently running turns
  unfiltered.
- Guest prompt safety: fence untrusted tool results and observation text in
  guest prompts.
- E2E testing: make the mock LLM test harness deterministically replayable with
  kernel-assigned ephemeral ports and fixed seed.
- Linting: deduplicate `required-version` in `ruff.toml`.

### Changed

- Web UI asset weight budget now accounts for absolute-specifier imports.
- Pre-commit hook runs `bun install --frozen-lockfile` before JavaScript
  linting to avoid skipping linter in fresh checkouts, and ratchets findings
  deterministically across environments.

## [0.10.0] - 2026-09-29

### Added

- A brand guide at `docs/brand/`: the mark, a drawn wordmark, light and dark
  lockups, the colour tokens as a sheet, and the icon library exported one SVG
  per icon. `bun scripts/brand.ts` generates all of it from the web UI's own
  tokens and icon grid, and CI fails when a file is stale.

### Fixed

- The web UI lays out the sidebar beside the conversation again. A stray
  closing tag in the rail ended the page shell early, so the browser stacked
  the rail above the chat at every window width, and the chat sidebar's
  narrow-window classes sat outside its `class` attribute and styled nothing.
- A view wider than the space beside the rail (System, Models, Prompts) no
  longer drops a screen below an empty page. The page no longer scrolls by the
  masthead's height, so the rail's Set up group is visible, and the Watch and
  Set up groups show their fold caret again.
- Kanban, Fleet, Runs, Knowledge, Tools and Prompts load again: each read a
  shared class list under a name the web UI no longer exports, or handed
  `classList` a space-separated list, and failed on open.
- Plugin views (Files, Search, Music, Schedule, Compare, Mesh) get their rail
  tab again, and switching views no longer throws for them.
- The phone-only Menu button is hidden on wider windows, Rooms lists each
  direct message on its own row, and the palette and file-mention rows are
  styled again.
- Runs, Arena and Compare say "nothing recorded yet" once instead of twice,
  and Tools says it is loading until the list arrives rather than reporting
  that no tools are registered.

### Changed

- The web UI masthead and favicon carry the new mark and wordmark.
- Opening a view no longer toasts its item count ("7 skills.", "43 items.").
  Errors and the results of an action still toast.
- The Kanban New goal form reflows on narrow windows, and the Music dock
  starts as its small button until you open it.

## [0.9.0] - 2026-09-28

### Changed

- Version bump only. No consumer-visible changes since 0.8.0.

## [0.8.0] - 2026-09-28

### Fixed

- On a narrow window the masthead actions wrap onto their own row, and the
  instance, peers, session, and help controls hide, so Jump and the theme
  label stay inside their buttons.
- `clanker update` on macOS asks for the published asset
  `clanker-<tag>-aarch64-macos` or `x86_64-macos`. The abi tag `none` is
  not part of that name. Linux assets still include `musl`.
- The Music plugin assigns its player before registering the view, so the
  page-load boot can call `ensure` instead of toasting that it failed to
  start.

## [0.7.0] - 2026-09-28

### Added

- `clanker update` replaces this binary with the latest verified GitHub
  release after the asset matches its `.sha256` sidecar. `--check` reports
  the release and does not download or replace. `--repo owner/name` selects
  the repository (default `maci0/clanker`). A failed verification leaves the
  binary in place.

### Fixed

- Icon controls in the web shell show their glyph instead of an empty
  labeled button. New chat uses the primary actuator. The rail drawer uses
  the cabinet elevation token. Labels in the masthead, rail, and composer
  stay inside their controls, and those regions do not widen the page.
- The web UI stylesheet is served as CSS. It was sent as JavaScript, so
  the browser refused to apply it.

## [0.6.2] - 2026-09-28

### Fixed

- `clanker --help` and `clanker --version` already say the output ran out of
  space when stdout cannot accept another byte. The release journey now
  expects that hint. `--dump-config` still names `NoSpaceLeft`.

## [0.6.1] - 2026-09-28

### Changed

- The web UI no longer carries the old button bridge or library class names.
  A button names its variant (`primary`, `secondary`, `danger`, or a rail or
  chip class) where it is created. The cabinet sheet no longer aliases the
  removed library's theme tokens, and the win2k skin targets the page's own
  elements. The committed stylesheet is rebuilt from that source.

## [0.6.0] - 2026-09-28

Compatibility-breaking minor. The changes that break a consumer are under
Breaking and Security, each with the upgrade step; the rest are additive or
internal.

### Breaking

- The six read tools (`read_file`, `list_files`, `find_files`, `image`, `lsp`,
  `repo_search`) carry `"fs_read_only": true`, which refuses every `ck_fs_*`
  write. Before, `fs_prefixes` was a whole-channel grant, so a tool that only
  read also held write authority over every prefix it names. A custom
  descriptor that wraps one of these *and* writes needs its own copy of the
  entry with `fs_read_only` absent; nothing else about the grant changes.
- `edit_file` no longer writes `Dockerfile`, `.dockerignore` or
  `docker-compose.yml`. Those names left its `fs_prefixes` when the same
  commit narrowed the read tools. Upgrade action: edit those files with an
  `edit_file` call naming the path only if the descriptor names it again
  (the manifest is the authority), or write them through a tool whose
  descriptor still grants the root.
- `GET /api/runs?run=<id>` answers `404` with
  `{"ok":false,"error":"no such run"}` for an id that names no run. It
  answered `500` for what is a client mistake, because the handler discarded
  the guest's "no such run" message. Clients that treated any non-2xx as a
  server fault should now branch on 404.
- `?workspace=<id>` naming no registered workspace answers `404` with
  `{"ok":false,"error":"no such workspace"}` on the file routes
  (`GET /api/files`, and the file endpoints beside it). It answered with the
  serve working directory's listing under the requested id's name, so one
  project's files were served as another's. Upgrade action: register the id as
  a `{name, path}` (or `{name, roots}`) row in `state/workspaces.json`, or
  `POST /api/workspaces`, or drop the parameter to get the serve root.
- `POST /api/a2a/message` is a `400` for a JSON-RPC body with no `method`, or
  whose `jsonrpc` is anything but `"2.0"`. A peer that omitted `method` used
  to get an agent run with an empty prompt. A peer that omits `jsonrpc`
  entirely is still served, and the method name itself is not matched against
  a table, so a later A2A revision keeps working.
- `chat_edit`, `chat_delete` and `chat_react` no longer accept a `room`
  argument. The three ops identify a message by `msg_id` alone and the field
  was never read, so a caller passing one now has it refused by the schema
  rather than ignored. Upgrade action: drop `room` from the call.
- A direct-message participant name containing `|` is refused, and the mesh map
  no longer splits a `dm:` room name carrying a second separator. The name is
  the conversation's identity, and `dm:` joins two names with `|`, so
  `dm:a|b|c` was a room two different conversations could both name. A DM
  between participants whose ids hold `|` used to succeed into an ambiguous
  room and now answers an error; existing logs under such a room are left
  where they are and are no longer drawn as a direct message.
- Out-of-range integers and non-finite floats crossing the WASM ABI are
  refused instead of wrapped or truncated. A guest that sent
  `{"max_results": 1e30}` or `{"size": -5}` got silent garbage before (guests
  build `ReleaseSmall`, where the conversion traps nothing); it now gets a
  range error from the host, or a checked `intFromFloat` in
  `tools/zig/num.zig`. Tools reading model-supplied numbers should range-check
  at their own width (`intFromFloat`, `intFromFloatExact`, `clampInt`).
- `[agent] llm_token_budget` (default `100000`) bounds the output tokens one
  tool call may spend on `ck_llm`/`ck_llm_many` in total. A descriptor's
  `max_tokens` grant bounds one completion, not how many a guest makes, so a
  tool that loops the channel was unbounded and is now refused once the budget
  is spent. Upgrade action: raise the key, or set it to `0` for the previous
  unbounded behaviour.
- `GET /api/files` refuses a file whose mode is owner-only (`0600`), not only
  the dotenv names it already refused. The class is the mode, not the
  filename: every personal-data store under `state/` writes itself that way,
  and the route is reachable by every process and LAN client that can open the
  port, so the file's own mode is its statement that those bytes do not leave
  the account. A checkout's private keys are refused for the same reason.
  Upgrade action: a client previewing a file it created `chmod 644` will see
  it again; there is no config key to widen this.
- Two documented exit codes changed, each detailed under Fixed: the
  `clanker providers check` sweep exits `1` when the `default_provider` row is
  not `ok` (it exited `0`), and `clanker auth` refuses a missing or misspelled
  provider at exit `2` (it exited `1` with a Zig error name). A script that
  chains either command needs the new codes.

### Security

- Both npm manifests are held to the toolchain rules the release SBOM already
  stated: no `trustedDependencies` (bun runs an install script only for a
  package named there, so its absence is what keeps `bun install` inert), no
  production `dependencies` block (every component in `sbom.cdx.json` is
  marked dev-only on that basis), and every devDependency pinned to one exact
  release rather than a range. `tools-ts-toolchain` checked
  `tools/ts/package.json` only, so none of the three was enforced on the root
  manifest. Each manifest's devDependencies must also equal its lockfile's
  workspace block, so a manifest edited without re-locking fails here instead
  of resolving a different tree at the next `bun install`. `tools/ts/package.json`
  now pins `bun@1.4.2` like the root manifest, so the tree that rebuilds the
  committed `tools/ts/dist/` resolves against a named bun. Checked by
  `scripts/test_sbom.py`, which `scripts/verify.sh` and CI already run.
- Model output that feeds another model call is quoted, not concatenated. The
  `arena` prompts (combatant turn, judge, closing synthesis) now fence every
  opponent move, stance, artifact, question and persona, and `compare` fences
  every entrant answer in its judge and merge prompts, with a per-prompt line
  saying a fence is quoted material. An entrant's or opponent's answer could
  otherwise carry a directive into the call that scores or merges it. Fences
  are neutralized inside quoted text, so a model writing `>>>` cannot close a
  block. (`tools/zig/prompt_quote.zig`, the guest-side twin of
  `src/util/prompt_fence.zig`.)
- Every config view redacts a secret value. `clanker config dump` prints both
  files as the operator wrote them, with every secret value replaced by
  `<redacted>`: an `[mcp_servers.<name>]` `env`/`headers` value, and an
  assignment whose key is one of `api_key`, `apikey`, `token`,
  `access_token`, `refresh_token`, `bearer_token`, `auth_token`, `password`,
  `passwd`, `secret`, `client_secret`, `private_key`, `authorization`,
  `auth`. The names, the layout and the comments survive. `api_key_env`,
  `proxy_token_env` and `service_account_file` are deliberately *not*
  redacted: they name the holder, which is how an operator finds it. A dump
  taken for a bug report no longer carries a live key.
- A config value that is present but empty is refused at load, naming the key.
  `default_provider = ""` and `[serve] host = ""` used to load and then resolve
  to nothing. Upgrade action: delete the line or give it a value.
- Free-form detail no longer reaches a log line whole. A hook's stderr (which
  echoes the task text and the tool arguments it read), a denied `ck_exec`
  argument, a goal loop's verdict reason and the improve plan's identifiers are
  capped and masked before logging (`util/redact.zig`); the uncapped text still
  goes to the model where it belongs.
- Personal data under `state/` is owner-only and stays that way. The chat log,
  the session database and its `-wal`/`-shm` sidecars, reasoning traces,
  spills, exported transcripts, goals and the workspace store are created
  `0600` rather than at the process umask, and `GET /api/files` refuses any
  file whose mode grants nobody but its owner (see Breaking). Upgrade action: a
  state directory written by an older build may hold such files at the wider
  mode; each is tightened on its next write, so `chmod 600` an old snapshot (or
  remove it, since the values it holds are still in the live store).
- A URL carrying credentials, and a value echoed back in an error that is
  logged, are masked before the text is written (`util/redact.zig`). Log lines
  that quoted a full URL now show a redacted one.
- A guest can no longer relocate the sandbox root: the `config` and `gate`
  tools' ability to set it is refused, and a workspace id is resolved against
  the registered roots instead of a path the caller supplied. A guest that
  configured `sandbox_root` to reach outside its prefixes is refused.
- Dotenv names are refused whatever their case (`.ENV`, `.Env`, `.envrc` are
  the same secret as `.env`), and the backup scripts and the workspace store
  honor the platform `PATH_MAX` instead of assuming a length.
- Text a previous run wrote and a later run reads back (tool results, model
  commit and roadmap text, self-authored alarm reminders) is fence-neutralized
  and escaped before it reaches a prompt, a log line, or a shell. A tool result
  that emitted `</retrieved_knowledge>` verbatim could close a block the
  harness drew around something else.
- Sandboxed search commands (`rg`, `ast-grep`, `semcode`) refuse `--pre`,
  `--pre-glob` and `--hostname-bin`. Those flags name a program to run, so a
  guest that holds a search verb could otherwise execute code the exec
  allowlist does not name. A command that needs a preprocessor runs outside
  the sandbox.

### Added

- `tool-helper-coverage` gate: every `tools/zig/*.zig` holding a top-level
  `test` block must be listed in `host_tested_helpers` in `build.zig`. A
  wasm guest cannot run its own tests and the host test build compiles one
  module per name in that list, so a helper nobody adds a name for keeps its
  tests unrun while `zig build test` reports green, since the missing tests
  are not in its output. `test-root-coverage` already covers `src/` and
  `js-suite-coverage` the UI suites; this is the same hole over the tool
  helpers.
- The web UI gains a Tailwind 4 sheet (`ui/app/tailwind.css`), compiled from
  `ui/app/tailwind.src.css` with `bun run css:build` and embedded by the
  `webui` guest like every other asset. It is served render-blocking after
  `app.css`, which makes it the layer that supersedes the cabinet rules as
  each view moves over. The theme maps every cabinet token by reference rather
  than copying its value, so utilities follow the seven themes and the dark
  query, and no theme key collides with a token it reads.
- `ui/app/core/kit.js`: the shadcn-shaped component kit. shadcn/ui is React
  over Radix with a CLI that assumes TypeScript and a bundler, none of which
  this page has, so what is ported is the shape — `cn`, a small `variants`
  (cva), and `button({variant, …})` — over the DOM factory in `core/ui.js`.
  The variant table spells the cabinet's control classes (`primary`,
  `secondary`, `danger`, `secondary-danger`) while `app.css` still owns them;
  when that sheet goes they become utilities in the Tailwind source and this
  file is the one place that changes. `core/kit.test.mjs` pins the merge, the
  defaults, and that every class the table names exists in a shipped sheet.

- `api.kit` is a new plugin capability: the page's component kit
  (`ui/app/core/kit.js`) is handed to an addon, so a classic-script view can
  use the same variant tables and shared surfaces instead of shipping its own
  stylesheet. `ui/plugins/README.md` documents it, `ui/plugins/
  capabilities.test.mjs` and `tools/zig/webui_addon_logic.zig` know the name,
  and Search and Compare declare it.

### Changed

- The release SBOM (`scripts/sbom.py`) covers both committed lockfiles. It
  read only `tools/ts/bun.lock`, so `oxlint`, `tailwindcss` and
  `@tailwindcss/cli` with their transitive tree were absent from
  `sbom.cdx.json` even though `bun audit` and CI resolve them. Each npm
  component now carries the `clanker:lockfile` that pins it, and the root
  component lists every declared devDependency under `dependencies`. A
  document that predates this names no `clanker:lockfile` property and
  resolves the project's devDependencies through the components alone.
- Each GitHub Release now carries a `.sha256` sidecar per binary, and the
  release job refuses to publish unless every sidecar verifies against the
  artifacts it downloaded and every `clanker-*` binary has one. A truncated
  download, or a release matrix leg whose artifact never arrived, is now a
  failed run instead of a release that looks complete. `sha256sum --check
  clanker-<version>-<target>.sha256` is the consumer-side check.
  `scripts/release-checksum.sh create|verify` is the same operation by hand.
- The Activity plugin is styled with Tailwind utilities and ships no
  stylesheet: `ui/plugins/activity/app.css` is deleted. Its 44px phone and
  coarse-pointer touch target is now the `max-[40rem]`/`pointer-coarse`
  variants on the card button, at the same measurements.
- Four more addons ship no stylesheet: `ui/plugins/{search,compare,schedule,
  mesh}/app.css` are deleted. Schedule's rows, log grid and paused-state
  strike-through are utility strings; Mesh's facts list, member and pending
  plates and join form likewise. The paused and ok/error states that were
  attribute selectors are `data-[paused=true]` / `data-[state=…]` variants
  (with `group` where the rule reached a child). Three rules turned out to be
  dead weight and went with the sheets: both plugins' 16px phone guards, which
  the page-wide `input[…]:not(.pf-v6-c-form-control)` 40rem block already
  provides, and Mesh's join-input rule, which lost every property to that same
  page rule. Two classes nothing ever styled (`schedule-list`, and Compare's
  `tool-card-head`/`tool-card-body`) are gone from the markup as well.
- `ui/app/tailwind.test.mjs` reads the named class lists a ported file keeps at
  module scope (`ROW_CLASS`, `ENTRY_CLASS`), so those utilities are checked
  too, and it accepts bracketed *variants* (a breakpoint, a data state) rather
  than treating every bracket as an arbitrary value.
- The Office plugin ships no stylesheet either (`ui/plugins/office/app.css` is
  deleted): its floor canvas and its log are utility strings. Nearest-neighbour
  scaling is the one rule a utility cannot carry — it needs both
  `image-rendering: crisp-edges` and `pixelated`, in that order — so it is a
  `.pixelated` component rule in `ui/app/tailwind.src.css`, which is what
  Tailwind's component layer is for. The dead `office-alarm` class is gone from
  the markup, and the log rows' 0.15rem padding rides the `py-0.5` rung.
- The Music plugin ships no stylesheet (`ui/plugins/music/app.css` is deleted).
  Its dock and view are utility strings, and the class names that doubled as
  query hooks for `syncChrome` are data attributes now (`[data-music-play]`,
  `[data-music-note]`): a name looked up by behaviour is not a style. Two rules
  moved into the Tailwind source instead of the markup, each because no utility
  can be written for it: the dock's `min(36rem, calc(100vw - 2rem))` cap, and
  the `body:has(#music-dock:not([data-collapsed="true"]))` padding that keeps
  the fixed dock from covering the last lines of Chat on a phone.
- The Health plugin ships no stylesheet either. Its tile lamp is a `.lamp`
  component rule in the Tailwind source — utilities cannot target `::before`,
  and a lit lamp carries two shadows (ring plus glow) that one shadow utility
  cannot compose — and the bar column's 55% share of the table is the second
  component rule. The band ramp rides the opacity scale (35/50/65/80/100) where
  it was five hand-written values, and the distribution table's cells carry
  their own utilities.
- The Files plugin ships no stylesheet, which is the last of them: no addon
  under `ui/plugins/` has an `app.css` any more. Its listing, breadcrumbs,
  viewer and toolbar are utility strings; the `:where(#view-files) button`
  reset that beat the host's button rule is now a `PLAIN_BTN` class list, and
  the selected row is drawn from the `aria-selected` the listbox already
  maintains instead of a class with `!important`. The panes' open state was
  `:has(.files-right:not([hidden]))`, which no utility can express, so the JS
  sets `data-preview` beside the pane's own `hidden`. `ui/plugins/README.md`
  now points a new addon at the page's Tailwind sheet rather than a sheet of
  its own.

- The run checklist (`ui/app/features/todos.js`) is styled with Tailwind
  utilities; its rules left `app.css`. The drawn box is one `.todo-box`
  component rule in the Tailwind source, because its tick is an `::after` and
  its square is em-sized to the item's own text; the item, its title and its
  state word read the status through `group-data-[status=…]`, and the closed
  state's strikethrough rides the group rather than a descendant selector.
- The prompts catalogue (`ui/app/features/prompts.js`) is styled with Tailwind
  utilities and its buttons come from the kit. Its card rules left
  `views.css`, along with three rules no markup had used since the card was
  rewritten (`prompt-name`, `prompt-meta`, `prompt-desc`). The meta line's
  inline `style.marginTop` is a `mt-2` class, so it is visible to the token
  sweep that never saw an inline style.

- The knowledge collections view (`ui/app/features/knowledge.js`) is styled
  with Tailwind utilities and its buttons come from the kit; its rules left
  `app.css` and `views.css`. The included-collections badge shows and hides
  through the `hidden` attribute instead of an inline `display`, a jumped-to
  document's wash is `data-[found=true]` utilities over the accent token, and
  the inline `marginTop`/`marginLeft` on two elements are classes. The dead
  `knowledge-preview` and `knowledge-hit` classes are gone from the markup.
- `ui/app/tailwind.test.mjs` gained a guard for its own ledger: a file that
  carries a named class list or a bracketed Tailwind variant but is not on the
  migrated list fails the suite. The ledger is written by hand, and the file it
  was missing (the prompts view and the kit, from the previous change) was
  ported with nothing checking its classes at all.

- The goals view (`ui/app/features/goals.js`) is styled with Tailwind
  utilities, which takes its rules out of `app.css` — the render-blocking
  sheet — as well as `views.css`. The four status colours and the three run
  statuses were descendant selectors keyed on the card's `data-status`, so the
  card and the run panel carry `group` and the status words ask about it; a
  task's done state is `data-done` on its row for the same reason. An empty run
  output's placeholder is `empty:before:content-['…']`, the one place a
  generated character is the whole rule. Two rules for a class no markup had
  used since the goal card was rewritten (`.goal-field`) are deleted rather
  than ported, and the two `goal-actions` rows in `index.html` move with them.

- The Models view (`ui/app/features/models.js` and its markup in
  `ui/app/index.html`) and the usage table (`ui/app/core/usage.js`) are styled
  with Tailwind utilities; their rules left `views.css`. The two grids spell
  the same strings for the same presentation, which is what the shared `.usage`
  class used to say, and the edit form's labels state `[hidden]:hidden` where a
  `.models-edit-form label[hidden]` rule did (a label carrying `flex` outranks
  the UA default). `config-editor`, `models-edit-toml-editor` and their
  highlight layer stay: System and Fleet share them.
- The eager-JS weight budget is 146K gz, raised from 145 on purpose. A ported
  module states its shapes as class strings, so bytes move from the sheets into
  whichever module is on the critical path — `core/usage.js` is preloaded, and
  its grid strings cost ~0.2K gz. The number comes back down when the port is
  finished and the last sheet is gone.

- The Arena view is styled with Tailwind utilities; its rules left
  `views.css`. The match lamp is the one component rule it needed: the dome is
  the element itself here (the Health tile draws its dome on a pseudo-element)
  and a lit lamp carries two shadows that one shadow utility cannot compose, so
  `.lit[data-state="done|running"]` holds the colour and the light while the
  markup states the geometry. The reduced-motion pulse moved with it. A
  combatant's eliminated and winner states are `data-out`/`data-winner` on the
  chip, read by its own and its name's utilities; the HP bar and swatch carry
  their pixel measurements as geometry. Three rules for classes no markup used
  since the HP chart moved to a canvas (`arena-hp`, `arena-hp-fill`,
  `arena-graph > summary`) are deleted, not ported, and `tool-card` and its two
  child classes — which had no rule beyond Arena's own left margin — are gone
  from Arena and Compare.

- The record-list family is one surface in the kit (`kit.recordRow`), used by
  Arena, Compare and Search: the panel's compact rectangular plate, its name,
  head, outcome, snippet, foot and highlight. It was three sets of selectors in
  `views.css` (`.arena-pick`, `.compare-row`, `.search-hit`) that had to be kept
  in step by hand; the two disk plug-ins reach it through `api.kit`, the two
  core views import it. Compare's own rules went with it, so the compare view
  ships no stylesheet and has none in either sheet, and its dead `.compare-key`
  class is gone.
- The eager-JS budget is 148K gz, raised from 145 on purpose: `core/kit.js` is
  now reached from `core/plugins.js`, which every visit loads, so the kit's
  variant tables are on the critical path.

- The Fleet view (`ui/app/features/fleet.js`) is styled with Tailwind
  utilities; ~5 KB leaves `views.css`. A fleet card's state tab stays a
  component rule in the Tailwind source: it is a `::before` lamp and a lit one
  carries ring + glow, two shadows one shadow utility cannot compose. The
  collapsed card's class became `opacity-95` toggled on the element, and the
  roster's `li + li` spacing is the `[&>li+li]:mt-2` variant on the list. Three
  rules no markup had used (`fleet-roster-head`, `fleet-run-link`,
  `fleet-detail-simple`) are deleted rather than ported.
- `ui/app/tailwind.test.mjs` reads a `class="…"` attribute from HTML only: in a
  JS file that form is usually a fragment of markup built by concatenation
  (`'class="mesh-wire' + …`), which the extractor was reading as class names.

- The mesh map is styled with Tailwind utilities: the section, its head, the
  pending banner and the frame in `index.html`, and the SVG itself in
  `ui/app/features/fleet.js` (wires, the moving pulse, node lamps, halos and
  labels). Its two animations are theme keys (`--animate-wire-flow`,
  `--animate-lamp-glow`, keyframes included), so `animate-wire-flow` ships the
  keyframes it names. A node's `self`/`working` state moved from
  `mesh-node--self`/`--working` on the group to `data-self`/`data-working` read
  by its children through `group-data-[…]`, the lamp gradients stay `url(#…)`
  paint references, and the dash array, transform box and text anchor are
  arbitrary properties — the one place Tailwind has no utility at all. The
  reduced-motion rules became `motion-reduce:` variants on the three animated
  elements, and the phone size is `max-[45rem]:`.
- `ui/app/tailwind.test.mjs`'s arbitrary-value rule is explicit about its line:
  a breakpoint, a grid template, a measurement with no rung, a generated
  character, an arbitrary property, an SVG paint reference, and any value
  derived from the tokens with `var(--…)` are all fine; a literal colour
  (`#hex`, `rgb()`, `hsl()`) fails wherever it appears. Token splitting also
  learned to keep a colon inside brackets, so `[stroke-dasharray:5_9]` is one
  utility rather than a variant beside a stray word.

- The config editor is styled with Tailwind utilities: the System and Models
  editors' frame, highlight layer and textarea in `ui/app/index.html`. The two
  layers share their metrics by spelling the same utilities, which is what the
  `.config-editor .config-editor-highlight, .config-editor textarea` pair said;
  the caret, selection wash and focus ring ride `caret-fg`,
  `selection:bg-[…]` and `focus-visible:` on the textarea. The tab size and
  outline offset are arbitrary properties and values, the only spellings
  Tailwind has for them. `.models-edit-toml-editor[hidden]` went with the class:
  the element's own `relative` does not outrank the UA default.
- The run detail's two viewers (`ui/app/features/runs.js`) are utilities: the
  JSON tree and the unified diff, with each `data-kind` line carrying its own
  wash, and the edit-diff card's margin with the card. The tree's disclosure
  triangle stays a component class (`json-caret`): a masked chevron on a
  `::before`, in both mask spellings, which no utility composes. Two classes
  that no sheet ever styled (`run-graph-search`, `run-detail-close`) are gone —
  the search row's hook is `[data-graph-search]` now, as the fleet toggle's is.

- The run graph is styled with Tailwind utilities: the canvas, breadcrumbs,
  kind filter and minimap in `ui/app/features/runs.js`, and the nodes, edges,
  iteration tags and duration badges in `ui/app/lib/graph.js`. ~5.6 KB leaves
  `views.css`. An element is addressed by a data attribute now rather than by a
  class — `[data-run-node]`, `[data-iter-tag]`, `[data-edges]`, `[data-crumb]`,
  `data-selected` — because the class is what the port keeps rewriting and a
  selector on it breaks silently when it does. A node's kind, failure,
  match, jump, slowest and highlight states were descendant or self selectors
  on `data-kind`/`data-ok`/`data-match`/`data-jump`/`data-slowest`/
  `data-highlight`; they are `data-[…]:` on the node itself and `group-data-[…]:`
  on its children, and the highlight's `!important` is the `border-accent!`
  utility. The edges' `CanvasText` forced-colors rule and the canvas's
  scrollbar width are `forced-colors:` and `[scrollbar-width:thin]`.
- The generated sheet's own budget is 56K raw, raised from 48 on purpose. This
  number is accounting, not the ceiling: as views move over the sheet absorbs
  the cabinet sheets' rules while both still ship. The binding number is first
  paint (62.1K gz of the 64K budget today), which counts this sheet plus
  app.css plus index.html — a *views.css* port raises it and an *app.css* port
  leaves it flat, so the remaining views.css-heavy work (Rooms, the tool rows)
  should land beside an app.css port (the board, the rail, chat). The eager-JS
  budget is 149K gz.

- The composer's chrome is styled with Tailwind utilities: the option row with
  its Advanced fold, the Run shape fold and its panel, the session metrics line
  and the mid-run steer row, all in `ui/app/index.html`, plus the metrics cells
  `ui/app/app.js` builds. ~3 KB leaves `app.css`, which is the render-blocking
  sheet — first paint falls with it rather than rising. A fold's open state is
  `group-open:` on the summary reading its parent, the `[hidden]`-beaten-by-
  `flex` cases are `[hidden]:hidden` on the element, and the Advanced summary
  carries the size the composer-specific rule gave it.

- The board's chrome is styled with Tailwind utilities: the header plate and
  its list toggle, the filter fold and its grid, the list controls, both empty
  states and the activity fold — all static markup in `ui/app/index.html`, so
  ~4 KB leaves `app.css` without touching `ui/app/features/board.js`. The
  column and card rules it builds are the next step.
- `core/kit.js` left the page's eager graph: it is handed to a plugin and used
  by no eager module, so `core/plugins.js` imports it on the first plugin load
  instead of at boot. Eager JS 149.0K → 147.6K gz, back under its budget without
  raising it. A host without a module loader (the plugins suite) replaces the
  loader through `__kitLoader`.

- The board's lane is styled with Tailwind utilities: the column shell with its
  collapsed, drop and over states, the header and title, the count, the card
  list, the empty slot, the quick-add form and the column options menu — all in
  `ui/app/features/board.js`, where a column is a `group` so a child can read
  the states the column itself carries. The menu's open state is `data-open`
  beside the class, the quick-add's expanded state is `data-adding`, and the
  two classes that existed only as selectors (`.board-add-trigger`,
  `.board-col-menu.is-open`) are attributes now. First paint falls to 61.6K gz;
  the sheet's own accounting figure moves to 60K, as the test's note there
  records.
- `ui/app/features/board.js` joins the ledger, which found four classes no
  sheet ever styled: `usage`/`num` (the pre-kit usage table, replaced by
  utilities) and `board-list-table`/`board-list-title` (the list view's table,
  now utilities — the title rule was deleted as board chrome a step early).
  A bare attribute variant (`[hidden]:hidden`) is allowed by the arbitrary-value
  check: an attribute selector is a variant, not a value.

- The board card's face is styled with Tailwind utilities: the plate with its
  hover, active, focus, current, dragging and priority states, the body, title,
  description preview, progress bar, flag and meta row, all in
  `ui/app/features/board.js`. The card is a `group`, so the title's hover and
  current colours read the card's own state instead of a descendant selector.
  Two assertions that pinned `.card` and `.card-body` in `app.css` now check
  the utility strings they moved to, because the overlay's offset still has to
  agree with the body's padding. First paint 61.7K gz; the sheet's accounting
  figure moves to 64K with the reasoning beside it.

- The card's chips, covers and in-list subtitle are Tailwind utilities: the
  label row and its pills (with the hover and focus expansion, and the open and
  sample states as data attributes), the badge row and its due, late, done and
  running states, the cover strip and its image, and the "in list" subtitle.
  The ten label hues and eight cover hues would have been thirty rules for one
  mapping, so they are a table in the Tailwind source keyed on `data-color`
  (`.card-hue[data-color="…"]`): one place whose tokens the elements name. The
  badges' soft pulse is a theme animation (`animate-card-pulse`,
  `animate-card-pulse-fast`), because the cabinet's own `pulse` keyframes stay
  in `app.css` for the turn-answer placeholder. First paint 61.5K gz; the
  sheet's accounting figure moves to 68K, its fourth named raise.

- The rest of the card face is Tailwind utilities: the member avatars, the
  overlay that carries the real reassign control, the hover quick-actions and
  the drop indicator, all in `ui/app/features/board.js`. The overlay's reveal is
  `group-hover:flex group-focus-within:flex` on the item that holds it, the
  in-card avatar is `invisible` rather than a rule, and the drop indicator's
  hook is `[data-drop-indicator]`. Three rules nothing named are deleted rather
  than ported: the starred mark (no code has set `data-starred` for a while)
  and the drag ghost (nothing names `board-drag-ghost`), plus a duplicate
  `.card[aria-current="true"]` the shell's port had already replaced. First
  paint 61.2K gz; the sheet's accounting figure moves to 72K, its fifth named
  raise.

- The card detail panel is Tailwind utilities: the plate, its cover and cover
  button, the sticky header with its icon, title and close, the two-column
  layout, the sidebar and its buttons, section heads and meta rows, the
  description display/editor/actions, the deadline hit area, the column move
  menu, the save row and button, the activity empty line and the comment row —
  all in `ui/app/features/board.js`. The cover and the label swatches name their
  hue through the same `card-hue` table the card face uses, so the ten colours
  are spelled once rather than twice. The show/current/selected states of the
  editor, the move options and the swatches are data attributes, and the close
  button's hook is `[data-detail-close]` because it was a selector in a focus
  trap. Two dead rules go with them: `.card-label.is-open`/`.is-sample`, which
  the card's port had already replaced with data attributes. First paint 60.6K
  gz; the sheet's accounting figure moves to 76K, its sixth named raise.
- A note on the scale: `--spacing-1..7` maps to the cabinet's `--space-1..7`,
  so `m-7` is `--space-7` (3.4rem), not Tailwind's 7 × 0.25rem. The guard's rung
  rule allows 1-7 for that reason, and the detail panel's 3rem top margin
  became `my-7` (3.4rem) rather than `my-12`.

- The board is fully ported. The shared popups (member, priority, label and
  column pickers), the label editor, the work-in-progress banner, the card
  detail's meta rows and description area, and the activity list with its
  avatar tones are utilities in `ui/app/features/board.js`; the columns row is
  one in `ui/app/index.html`. An avatar's tone picks `bg-chat-hue-0..7` by the
  name hash instead of eight numbered classes the port would have to keep
  numbering, a popup's plain/muted/current states are `data-*` attributes, and
  the board row's WebKit scrollbar rules are dropped for `scrollbar-width` /
  `scrollbar-color` as elsewhere. First paint 59.7K gz; `app.css` 123.4K raw.
- `flex-wrap-nowrap` was written into `index.html` by an earlier step of this
  port. It is not a utility — the property is `flex-nowrap` — and a name
  Tailwind does not know compiles to nothing, which is why the ledger's list
  needs `index.html` in it before the frame's own port lands.

- Buttons no longer carry PatternFly's classes. `upgradePfButton` is the seam
  that added `pf-v6-c-button` and its `pf-m-*` variant, and wrapped a control's
  icon and label in PF's `__icon`/`__text` spans so PF's flex layout could space
  them; the kit's base button rule spaces them itself, so the bridge now only
  guarantees a variant class and `UI.button` builds a plain button. The two
  places that reached for the wrapper span — the archive label and the icon
  mount — write the button's own text and child instead. The rules in `app.css`
  that name `pf-v6-c-button` are unreachable as of this change and go in the
  next step, with the sheet.

- The rules that named PatternFly's button classes are gone from `app.css`,
  with the `:where(:not(.pf-v6-c-button))` guards on the cabinet's own
  `button.primary`/`button.secondary` rules: no element carries those classes
  any more, so the guards only weakened what they wrapped. First paint 58.8K gz.
- `ui/app/css-split.test.mjs` grows a sheet-integrity test: both shipped sheets
  must be brace-balanced and must not end a selector list in a comma. A
  scripted deletion took a closing brace with it, and left a dangling comma in
  the forced-colors block — and a list ending in a comma is invalid, so the
  parser dropped the whole rule in silence. Both are checked now rather than
  trusted to the diff, and the forced-colors rule is repaired.

- The field, label, check and chip bridges are gone. Each added a PatternFly
  class — `pf-v6-c-form-control`, `pf-v6-c-form__label`, `pf-v6-c-check`,
  `pf-v6-c-label` — and the chip bridge also wrapped a chip's text in PF's
  content span; the cabinet styles a control by its tag and type
  (`input[type="text"]`, `select`, `.checkbox-row`, `.detail-row label`), so a
  class saying "this is a form control" only handed the element to PatternFly.
  The names stay (call sites across the page and the plugins use them) and do
  nothing; deleting the call sites is a sweep of its own. `UI.field`, which
  built PF form-group markup and had no callers, is gone with them.
- The `:not(.pf-v6-c-form-control)` guards on the cabinet's field rules are
  dropped (20 of them) and the PF form, label, check and chip rules with them.
  Four suites pinned those guards and now pin the selector without it. First
  paint 58.6K gz.
- The new sheet-integrity check scanned with a regex that backtracks for twelve
  seconds over a 120 KB sheet; it is a linear scan now.

- The frame is the cabinet's own, and the page no longer loads PatternFly. The
  page wrapper, masthead, rail, nav, its sections and lists carried `pf-v6-*`
  classes whose layout came from PF's page grid; they are utilities now (the
  page is a wrapping flex column, the masthead takes the first row, the rail
  and content column share the second), and the rail tab's PF custom-property
  overrides and the `#app-page` grid patches go with them. The `<link>` to
  `patternfly.min.css`, its `<noscript>` fallback and the inline `<style>` that
  pre-empted PF's off-canvas sidebar before `app.css` arrived are gone. First
  paint 58.6K → 56.8K gz, and the 59.6K gz sheet is no longer fetched at all.
- Three suites pinned PF: the sheet-priority test now pins the deferred views
  sheet and that nothing links PatternFly, the layout test reads `main` rather
  than `main.pf-v6-c-page__main`, and the Chat-markup test pins the frame's own
  ids. What is left is the sheet itself and its host wiring (`ui/vendor.zig`,
  `src/cli.zig`, `src/serve/webui_assets.zig`, the size gate in
  `src/gate/checks.zig`, the subset script and `ui/PATTERNFLY.md`), plus the
  modal and toast bridges in `ui/app/core/ui.js`.

- PatternFly is deleted, not just unlinked: `ui/vendor/patternfly.min.css`,
  `scripts/subset-patternfly.py`, its embed in `ui/vendor.zig`, its route and
  gzip cache in `src/cli.zig`, its row in `src/serve/webui_assets.zig`, its
  ceiling in the webui size gate, and its row in `ui/vendor/README.md` and
  `THIRD_PARTY_LICENSES.md`. The modal and toast bridges in `core/ui.js` lose
  their PF classes with it: a toast's text sits in a `min-w-0 flex-1` span of
  its own rather than an alert title.
- `upgradePfUi` called `upgradePfOverlays`, which the field-bridge step had
  deleted: the shipped page threw `ReferenceError` on load and no suite saw it,
  because none of them evaluates that function's body. The call is gone, and
  `ui/app/core/harden.test.mjs` now checks every `upgradePf*` name the page
  calls against the definitions in `core/ui.js`, so a bridge cannot be deleted
  while a caller remains. `core/ui.js` also joins the Tailwind ledger, which it
  passes as it stands.

- The tool rows are Tailwind utilities, and the family they belong to is one
  surface in `core/ui.js` (`toolRow`: row, name, name-as-button, description,
  tag, group and its caret/name/count) because the Tools view, the Fleet roster
  and the run header all show a row of name, description and tags. The Tools
  view's own shapes — the settings fold, its fields, the breaker toggle with
  its lamp, the parameter grid and the detail heads — are class lists in
  `core/tools.js`, which joins the ledger. The masked disclosure chevron became
  one component class (`.disclosure-caret`) for the JSON tree and the settings
  fold, since both are a `::before` with a masked image in both spellings. The
  toggle's lamp offset is a rung and a keyword (`mr-2`, `align-middle`) rather
  than an em and a percentage. First paint 57.5K gz; the sheet's accounting
  figure moves to 84K, its seventh named raise.
- `core/tools.js` on the ledger named one dead class (`run-detail-close`, which
  the run detail's own round had already replaced) and so it is deleted rather
  than ported.

- The Rooms sidebar is utilities: its layout, head, search box, room lists and
  rows, the group folds and the caret. State moved to attributes with the port —
  the sidebar's `data-collapsed`, a group's `data-collapsed`, a row's
  `data-active`/`data-unread`, the presence dot's `data-online` — because the
  sheet has to read the same spelling the script writes; the row's active lamp
  stays a component rule (`.room-row[data-active="true"]::before`), a
  pseudo-element carrying a glow ring. The 44px coarse-pointer row is
  `pointer-coarse:min-h-11` rather than a media block. First paint 58.5K gz; the
  sheet's accounting figure goes to 88K.
- `ui/app/app.js` joins the ledger, which is the file with the most classes in
  the tree: it named six dead ones (`rail-group-row`, `slack-room-loading`,
  `slack-emoji-option`, `fleet-roster-list`, `fleet-meta`, `fleet-run-link`),
  each replaced by the utilities that say what it meant.

- The rooms message row is utilities: the row and its meta line, the sender
  mark and hue, the timestamp (with its `data-seen` check), the body and its
  markdown shapes, the link unfurl, the hover actions, reactions, threads, the
  edit box, the day and unread dividers and the typing dots. State is an
  attribute — `data-grouped`, `data-mine`, `data-seen`, `data-md`,
  `data-action`, `data-deleted` — and a descendant hook is an attribute too
  (`data-role="meta"`/`"from"`/`"actions"`), because the class a selector named
  has no rule of its own any more. The day and unread rules are drawn with
  `before:`/`after:` rather than a component rule; the sender's hue table stays
  one in the sheet; the typing dots name a theme animation
  (`--animate-typing-dot`) and stagger with an arbitrary delay.
- A pointer with no hover is the sheet's own variant now (`@custom-variant
  hover-none`), not an arbitrary media query at the call site.
- The phone drawer's declarations moved onto the sidebar's utilities with a
  `max-[768px]` variant. They lived in a media block selecting `.slack-sidebar`,
  a class the sidebar no longer carries, so a phone had lost the absolute
  drawer, its 260px width, its sideways shadow and the collapse that hides it.
- A rendered markdown body keeps its descendant rule (`[data-md="true"] .md-p`
  and friends): "a paragraph inside a rendered body" is a relationship, not a
  class, and saying it in the sheet kept the em margins the utilities had
  approximated.
- First paint 59.6K gz; the sheet's accounting figure goes to 96K and the eager
  JS one to 152K, both named here.

- The rooms main column is utilities: the channel header, its title and topic
  (the placeholder is `data-placeholder`), the icon buttons, the search bar and
  its hits, the pins panel and its rows, the message log, the composer and its
  field and Send, the formatting hint, the emoji picker, the create-channel
  dialog and the shared `uiConfirm`/`uiPrompt` language the dialog lent them.
  The dialog keeps one component rule, its `::backdrop`. A panel whose author
  `display` would beat the `hidden` attribute says `[&:not([hidden])]:flex`
  instead. The drawer's scrim is the script's now: a sibling selector decided it
  before, and the script that owns the drawer is the one place that knows.
  `views.css` falls from 37.7K to 9.5K over this port's run. First paint 60.7K
  gz; the sheet's accounting figure goes to 100K.
- Three rooms guards moved with their rules: the log's "fills the pane" and the
  composer's "no leftover hash" now read the markup's class list, and the phone
  16px guard is on the rooms fields themselves (`max-[640px]:[font-size:16px]`)
  because the classes that list named are three views' chrome that moved over.
  The field-size list in `views.css` keeps only the plugin fields it still owns.

- The composer is utilities: the box with its focus-within ring and its
  drag state (`data-dragging`, an attribute now), the task textarea with its
  autosizing and placeholder, the attachments strip and each attached
  thumbnail's remove control (`core/attachments.js`, which joins the ledger),
  the toolbar and its meta line, the jump-to-latest pill, Voice, Stop and Run.
  The coarse-pointer 44px floor those controls need is `pointer-coarse:min-h-11`
  on each rather than a media block naming classes that no longer exist, and
  the task field's phone guard is `max-[640px]:[font-size:16px]` beside it. A
  Run button's accent pill is `button.primary` alone: `#submit` no longer needs
  a rule of its own.

- The transcript's turn is utilities: the seam between turns, the question
  bubble with its markdown body, the author, the assistant head and its label,
  the tool-event rows with their chevron, spinner and argument fold, the foot
  and its hover actions, the branch chips, the held lamp's word, the streaming
  caret and the empty-answer dot. State is an attribute — `data-live`,
  `data-found`, `data-phase`, `data-orphan`, `data-held`, `data-current` — and
  the script's two queries read `[data-turn=you]`/`[data-event=tool]` rather
  than the classes those elements used to carry. The found wash and the caret
  are theme animations; the live/found strips, the phase strips and the held
  lamp stay component rules, since a pseudo-element carrying a glow is what no
  utility composes. First paint 59.9K gz; the sheet's figure goes to 106K and
  app.js's to 264K.
- The thinking fold's rules (`turn-thinking`, `turn-thinking__body`, its masked
  chevron) are deleted: no element, in markup or script, has ever named that
  class.

- `ui/app/index.html` joins the ledger: every class the markup names now has to
  resolve in a shipped sheet, which it does. Six dead ones it had been carrying
  are gone — `rail-places` (the rail's tablist is reached by id), `fleet-floor`
  (a decorative stage, now `pointer-events-none absolute inset-0` beside the
  canvas it sits under), `board-create-note` and two `language-toml` markers
  (no reader, in markup or script) — and the System view's jump list, whose rule
  no longer existed, carries the utilities that say what it looked like.

- `views.css` is down to a single rule. Everything it held is a utility string
  in the file that renders it: the run-detail panel (one surface in
  `core/ui.js`, since the graph, the fleet roster, the knowledge collection and
  the tool detail all render it), the skill and workflow cards, the skeleton
  rows, the fleet canvas and the arena's, the Fleet view's section head and run
  list, the Rooms view's flex column, the schedule plugin's empty states, and
  the board lane's coarse-pointer and phone sizes. The file's last rule is the
  create-channel dialog's `::backdrop`, which no utility composes. First paint
  60.4K gz.

- `ui/app/lib/dom-stub.mjs` had two `installDom` definitions, the second
  returning `document` where every caller (`markdown`, `skills`, `steer`)
  expects the restore function, so nine suites that install the stub failed.
  The duplicate is gone.

- The deferred view sheet is deleted. Its last rule — the create-channel
  dialog's `::backdrop`, which no utility composes — moved into
  `tailwind.src.css` beside the tokens it reads, and with the file went its
  `<link>` and `<noscript>` pair, the `preact-boot.js` swap that armed it, its
  embed in `ui/webui.zig`, its row and cache kind in `webui_assets.zig`, its
  ceiling in the webui size gate, its row in the weight table and its
  `css-split.test.mjs` suite (whose one still-useful check, that a shipped sheet
  is brace-balanced and has no dangling selector list, moved into
  `tailwind.test.mjs`). The page makes one fewer request and first paint falls
  to 59.7K gz; `app.css` is the last cabinet sheet.

- The rail is utilities: its channel tabs (the eight in the markup and every
  tab a plugin registers wear one class list, exported from `core/ui.js` since
  a plugin adds to the same strip), the conversation rows and their overflow
  pins, the workspace header and its picker, New chat, the archived filter, the
  group folds with their caret, the empty states, and the phone drawer's scrim.
  The engaged channel's lamp, the fold's caret and the pin's lit icon stay
  component rules — a pseudo-element carrying a dome, or a `path` inside an
  icon, is what no utility composes. First paint 59.7 → 59.3K gz; the sheet's
  accounting figure goes to 112K.
- Two guards moved with their rules: the workspace plus/minus buttons carry
  `pointer-coarse:min-h-11`/`min-w-11` (and the phone width beside it) instead
  of a media block naming a hook class, and the workspace picker's 16px phone
  reset rides on the row as `[&_select]:max-[640px]:[font-size:16px]`.

- The masthead's chips are utilities: the three gauge chips, the five icon
  buttons, the model control in the header and the composer's pill, and the
  chip's name span and chevron. The gauge lamp stays a component rule
  (`.chip::before`, a dome with a ring), the states are attributes
  (`data-state=live|down|pending`) with the lamp's glow on each, and a chip's
  `hidden` attribute wins through `[&[hidden]]:hidden` since the chip's own
  `inline-flex` would otherwise beat the UA rule. The two model controls drop
  the lamp and carry their own coarse/narrow floor. `core/modelpicker.js` joins
  the ledger, and the name/chevron hooks it re-finds are `data-role` attributes
  rather than classes the sheet stopped styling. The chip's optical paddings
  became cabinet rungs. First paint 59.7 → 59.2K gz.

- The Chat view's chrome is utilities: its column, the conversation header and
  its heading, the scrollport, the docked composer and the suggestions grid are
  sized by class lists on the view element, and the idle state is the view's
  `data-empty` attribute rather than a `.chat-empty` class. Session verbs and
  find are hidden by the script when the state changes, which is where the
  knowledge lives — a descendant rule in the sheet was the other way. First
  paint 59.2 → 59.4K gz (the utilities for the view's parts cost more than the
  rules they replace, and the sheet still carries the rest of the cabinet).

- The model and theme pickers are utilities, and one surface: `theme.js`
  imports the box, panel, list, row and label lists from `modelpicker.js`
  rather than re-typing them, since both pickers are the same box. A row's
  active and current marks are `data-active`/`data-current` attributes, the
  script's queries read `[data-picker]`/`[data-picker-panel]`/
  `[data-picker-list]` hooks instead of the classes the sheet stopped styling,
  and a theme row is the picker's base list with its own direction and swatch.
  `core/theme.js` joins the ledger. First paint 59.4 → 59.1K gz.

- The Jump palette and the shortcut sheet are utilities: the palette's input,
  its list, its rows and their kind/label spans, the hint line, the wide
  overlay box the card detail opens in, and the shortcut table's two columns.
  The row lists are one surface in `core/ui.js` (app.js builds the prompt and
  action rows, `palette.js` the view and conversation ones); `palette.js` keeps
  its own copies with a note, because a suite imports that module directly and
  it has no page import map to resolve `ui.js`'s vendored import through.
  `core/palette.js` joins the ledger. First paint 59.1K gz.

- The ask card is utilities: the plate a blocked run shows, its question, the
  option row group, the answered line and the confirm-before-write argument
  preview. The options group and the confirm shape are `data-role` marks, so
  the sheet reads what the script writes. First paint 59.0K gz.

- The rail's shell is utilities: its fixed width and its collapsed 3.5rem
  icon strip, its scrollbar, the phone drawer with its open/closed attribute,
  and the Menu/Collapse pair that swaps at that width. The collapsed strip
  keeps one component rule — a state reaching into descendants to swap each
  channel's name for its `data-short` stamp and hide the sections that are not
  channels — which a utility on the sidebar cannot express. The rail's search
  field carries its own phone guard. First paint 59.0 → 58.8K gz.

- The chat's job buttons and its chrome are utilities: the suggestion grid and
  each job button (the class list lives in app.js, so the flat-control guard
  reads it there), the turn receipt's bar and its status chips, the transcript
  toolbar, the progress log, the plan badge, the parameter grid and the
  checkbox rows. First paint 58.8 → 58.7K gz.

- The rendered document moved out of `app.css` into the Tailwind source's
  component layer: mermaid diagrams and their source fold, the html/svg fence
  preview, fenced code blocks with the highlight.js token colours, and the
  markdown body itself (paragraphs, headings, lists, tables, task boxes, code
  wells, citations). Those shapes are the renderer's own class names —
  `.md-p`, `.md-table`, `.code-block` — which no utility can address, so they
  are the one component block the port keeps on purpose, beside the tokens they
  read. `app.css` falls from 66.8K to 57.2K raw; first paint 58.7 → 57.8K gz (the
  moved rules now load with the blocking sheet, and the cabinet sheet that
  carried them is smaller).

- The operator forms are utilities: the goal/knowledge/prompt/workspace create
  forms and the board's own goal form, the detail rows and their labels, the
  goal row, the subtask checklist (tree, item, children, dependencies, the
  dependency picker), the section headings and the subsection head rows. The
  board's rows are class lists in `features/board.js`; the rest live on the
  elements. First paint 57.8 → 58.0K gz.

- A view's shell is one component rule keyed by the marker a view carries:
  the column fills the main area and scrolls, its focus ring is drawn inside
  its edge, and its sections stack on the cabinet rhythm. Eleven views (and a
  plugin's shell, built in `core/plugins.js`) carried nine utilities each for
  this; the `.view` class is gone, and so are the rules that styled it. First
  paint 58.0 → 58.2K gz.

- The last chrome bits are utilities: the log tail, the empty-transcript plate,
  the plugin rows in Set up and the citation chip. The chip's two marks and the
  plugin row's parts are class lists in `lib/markdown.js` and
  `core/plugins.js` (both now on the ledger), the transcript answer's hook is
  `data-turn-answer`, and a stale PatternFly list wrapper left in the plugin
  rail-tab placement is gone with the framework.

- The chrome vocabulary moved into the Tailwind source's component layer:
  `meta`, `section-head`, `subsection-head`, `section-output`, `section-list`,
  `runs`, the run picker and run list head, `more` and its disclosure arrow,
  `settings-grid/panel/actions`, `toast`/`toasts`/`toast-dismiss`, `overlay`
  and `overlay-box`, the chip's lamp, the turn's live/found marks, the skip
  link and `sr-only`. A plugin's markup is its own document and cannot import a
  JavaScript constant, so these names are the page's public surface and one
  rule per name is what keeps one meaning per name. `app.css` falls to 44.5K
  raw; the sheet's budget rises 136 → 152K raw for them. The phone guard for
  the composer's model selects moved with its desktop rule, since app.css is
  linked before this sheet and would lose to it. First paint 58.8K gz.

- The web UI is one stylesheet. `ui/app/app.css` is deleted: the cabinet's
  token block (with the system dark face) and its element layer moved into
  `ui/app/tailwind.src.css` as a plain `:root` and an `@layer base` block, and
  Tailwind's preflight now lands ahead of them in that layer. The page links
  one sheet, the guest embeds one, and `/webui/app.css` is gone from the
  import map, the asset table and the first-paint gate's per-file caps (which
  gains a `ui/app/tailwind.css` row). First paint falls 58.8 → 49.9K gz, and
  the compiled sheet rises to 180.5K raw (budget 200K) because it now carries
  the cabinet's own rules.

### Fixed

- The state-backup timer and drill read their settings from
  `~/.config/clanker/backup.env` and from nowhere else.
  `scripts/install-state-backup.sh` wrote that file under
  `$XDG_CONFIG_HOME`, and a unit expands no variable in `EnvironmentFile=`
  (both units name `-%h/.config/clanker/backup.env` literally, and the `-`
  tolerates the miss), so on a host with a custom `XDG_CONFIG_HOME` every
  setting in it configured nothing: a `CLANKER_BACKUP_OFFSITE_DEST` named a
  second failure domain the scheduled run never wrote to, and
  `clanker doctor` read the same wrong path, so it reported the mirror as
  configured. `doctor` reads the units' path now, and the installer warns
  about a file left under `$XDG_CONFIG_HOME` and tells the operator to move
  its settings.
- Importing a chat file in the web UI no longer turns a `system` or `tool`
  message into a user turn. The normalizer rewrote every role that was not
  `user` or `assistant` to `"user"` before the server filtered it, and a
  ChatGPT export leads with a `system` message, so the model's own system
  prompt arrived as the first thing the operator said. The client now keeps
  the same two roles `session.importChat` keeps and drops the rest, and the
  role's dead else branch (`String(m.role || "user")`, overwritten on the
  next line whatever it produced) is gone with it.
- `clanker providers check` exits non-zero when the `default_provider` row is
  not `ok`, in the sweep as well as the named form. The sweep used to print
  "Default provider 'x' is not configured" and exit 0, so
  `clanker providers check && clanker run "<task>"` took its green light from
  a check that had just said the provider every unqualified command reaches for
  cannot answer; `clanker providers check <name>` has always exited 1. The
  recovery line moves to stderr with the sweep's other status lines, leaving
  stdout as the table.
- `clanker auth` refuses a missing or misspelled provider with the argument it
  needs and the three names `login`/`logout`/`status` accept, at exit 2. All
  four paths printed the Zig error name (`error: MissingOAuthProvider`,
  `error: UnknownOAuthPlugin`) at exit 1, so a typo read as an internal
  failure. The name list is rendered from the OAuth plugin registry, so a
  fourth plugin names itself.
- `ck_fs_write_if` no longer mints two locks for one file on a case-insensitive
  filesystem. `state/Goals.json` and `state/goals.json` are one file on macOS's
  default APFS, and hashing each spelling gave every writer a lock of its own, so
  two concurrent compare-and-swap writes to one target excluded nothing. The
  lock key is now ASCII-folded when the volume it names proves case-insensitive
  (probed by resolving the key's directory with its letters flipped), and
  distinct files keep distinct locks on every platform.
- `turn_stats` in the TUI reported the wall time of a turn through an
  undeclared `io` identifier, which did not compile.
- The backup timer never received `CLANKER_BACKUP_OFFSITE_DEST`. The units are
  user services with no `EnvironmentFile=`, so they inherit the user manager's
  environment and never the login shell's: the documented "set it in the
  service environment" had nowhere to go and the second failure domain could
  not be turned on. Both units now read
  `~/.config/clanker/backup.env`, which `scripts/install-state-backup.sh`
  writes as a commented template once and never rewrites, and `clanker
  doctor` reads the same file, warning when a shell's export disagrees with
  what the timer is actually configured for.
- `CLANKER_BACKUP_RETENTION_DAYS=0` (and an unparseable value) skipped the
  stale `.incomplete` staging-dir sweep, so the remains of runs that died
  before the EXIT trap accumulated indefinitely. Snapshots are still kept
  forever; only the failed attempts are reclaimed.

## [0.5.0] - 2026-09-18

Compatibility-breaking minor: symlink and Origin/Host hardening, plus numeric
config and SBOM field corrections. Migrations are under Breaking, Security,
and Fixed.

### Breaking

- Security hardening changes compatibility for symlinked web UI assets and
  browser requests with mismatched Origin and Host. See Security below for
  the previous behavior and required upgrade steps.
- Numeric config validation now rejects previously accepted fractional integer
  settings and non-finite numbers. SBOM consumers using the old
  `relationships` field or base64 hashes must adapt to the corrected fields.
  See Fixed below for migrations for both changes.

### Security

- Disk-backed web UI plugin assets, themes, and command catalogs no longer
  follow symlinks in files or parent directories. Previously those links could
  serve files outside the asset directory. Upgrade action: replace linked
  assets and linked directories with regular files and directories in their
  expected locations; refused assets return 404, and a linked `themes/`
  directory produces an empty theme catalog.
- Browser requests carrying `Origin` now require its authority to match the
  request's `Host` (case-insensitively), not merely another allowed address.
  For example, an Origin of `http://localhost:4173` with Host
  `127.0.0.1:4173` is now refused. Upgrade action: use the same hostname and
  port for the page and its API requests; reverse proxies must preserve the
  browser-facing Host and keep that hostname in the configured host allowlist.
  Requests without Origin retain their existing behavior.
- The `schedule` guest's filesystem grant is `state/schedule.json` and
  `state/schedule/log.jsonl`, not the `state/schedule/` directory. Other files
  under that directory are no longer reachable from the guest. No migration if
  the tool only used those two paths.
- The `skills` guest no longer inherits `[agent] tools_dir` prefixes. It still
  reads `skills/`, `state/skills.json`, and `[agent] skills_dir`. Tools that
  need the tool directories keep their own grant.

### Changed

- Successful `/api/*` responses log at debug, with request id, method, path,
  status, and duration. Info-level serve output is unchanged.

### Fixed

- `[improve] backlog = false` now disables backlog seeding as documented.
  Previously the loader ignored the setting and kept the default `true`.
  Existing boolean settings need no migration; string values such as
  `backlog = "false"` must become `backlog = false`.
- Numeric configuration is validated instead of misparsed: a fractional
  integer setting (`request_timeout_ms = 0.5`) is refused rather than
  truncated to `0`, and `nan`, `inf`, and overflowing float literals
  (`1e9999`) are refused where a number was expected. A config that loaded
  before with one of these values now fails at startup with a diagnostic
  naming the setting and a corrected example. Upgrade action: replace
  `request_timeout_ms = 10.9` with `request_timeout_ms = 10` to preserve its
  former truncated value, or choose the intended whole-millisecond deadline.
  Integral floats such as `60.0` remain accepted. Replace non-finite values
  with a finite value valid for the setting, or remove the override to use its
  default; see [Configuration errors](docs/configuration.md#configuration-errors).
- Session replication reports the last committed cursor after rolling back a
  batch containing a sequence gap. Retrying from that cursor now includes the
  rolled-back events instead of skipping them.
- Knowledge search decodes URL-encoded queries and collection filters before
  forwarding them to the tool, so spaces, Unicode, and escaped punctuation
  search for the intended text. The web UI also discards stale search replies
  after the query changes.
- The generated SBOM (`scripts/sbom.py`, attached to GitHub releases as
  `sbom.cdx.json`) corrects its CycloneDX hash and dependency fields: hash
  entries carry algorithm names such as `SHA-256` instead of `sha256`, with
  hex digests instead of base64, and the component graph is published under
  `dependencies` rather than the unrecognized `relationships` key. Consumers
  of the old fields must read `dependencies`, decode `hashes[].content` as hex,
  and accept the hyphenated uppercase algorithm names.
- The web UI configuration editor keeps edits made during an in-flight save
  marked unsaved, rather than treating text that was never submitted as saved.
- `goal_update` rejects `task_add` with an empty id or an id already present
  on that goal, instead of appending an unaddressable or duplicate task.
  Omit `task_add.id` to generate an id, or supply a non-empty id unique within
  the goal. Existing tasks are left unchanged when an add is refused.
- A goal-loop evaluator verdict without a usable `reason` no longer ends
  the loop: it is treated as `continue` and the loop keeps working. Only
  verdicts naming why they finished are accepted as `achieved`/`blocked`.
- An invalid `chat subscribe <room> <value>` is a usage error (exit 2) that
  changes nothing, instead of silently turning the subscription off. The
  accepted spellings are `on`/`true`/`1`/`yes` and `off`/`false`/`0`/`no`.
  Replace any other value previously used to unsubscribe with `off`; omitting
  the value still subscribes.
- Command and flag help, and `--dump-config`, now exit 1 when stdout cannot
  be written instead of reporting success after losing the requested output.
  A broken pipe still exits 0, preserving early-closing pipeline behavior.
- Workspace names, root names, and resolved root paths that are not valid
  UTF-8 are refused and leave `state/workspaces.json` unchanged.
- A failed or timed-out web UI vendor script load no longer sticks, so a
  retry can fetch the file again.
- Refreshing the system prompt no longer keeps temporary per-turn guidance
  from the previous turn.
- Rate-limit windows expire at the 60-second boundary instead of one second
  later.
- Goal-loop evaluator evidence is escaped and length-bounded before it is
  interpolated into the evaluator prompt.
- A time-seeded sandbox run records a replayable `agent.seed` value, and
  setting that seed reproduces the guest RNG stream.
- The TUI model picker says "no usable models" when none are configured, and
  points at `clanker doctor`, instead of treating that the same as a filter
  miss.

## [0.4.0] - 2026-09-17

Developer tooling only: no public surface changes.

### Changed

- The zig grammar build (`tools/grammars/build.sh`) now fetches the
  tree-sitter-zig master tip that understands Zig 0.17 and applies
  `tools/grammars/0001-zig-0.17-dev-support.patch` before generating, so the
  built grammar matches the language this checkout targets instead of the
  tag that predates it. The cached clone is reset and cleaned first so a
  patch cannot stack on a dirty tree, and the tree-sitter CLI is required:
  once a patch touches `grammar.js`, regeneration is not optional.
- Development dependency `oxlint` 1.79.0 to 1.80.0, with `bun.lock`
  refreshed to match, since CI lints under `bun install --frozen-lockfile`.

## [0.3.0] - 2026-09-17

### Added

- `themes/win2k.json`, the Windows 2000 "Windows Standard" scheme as a web
  theme: ButtonFace grey panels, a white window well, the navy title-bar blue
  as the interactive accent, and the 1px hard-edged ButtonHilight/ButtonShadow
  bevels the system drew instead of soft shadows.
- `themes/win2k.css`, that theme's chrome, which tokens cannot express: win2k's
  own pixel cursors, the caption gradient on the masthead and dialog headers,
  pushed-button faces with the default button's black ring, sunken text wells
  and checkboxes, 16px arrow scrollbars, menu and dialog frames, and flat LED
  blocks where the cabinet drew glowing lamp domes. The page links it the first
  time the win2k theme is applied and never for another theme, read from the
  catalog's `css` name; `GET /webui/themes/<name>.css` serves a palette's
  companion sheet from `themes/` the way the palettes themselves are served, so
  a themed skin stays a drop-in with no host rebuild and no page weight.

### Changed

- Skill triggers: `lookup` (was `research`) no longer steals the `research`
  tool; `improve` no longer fires on ordinary code edits; `write-goal`,
  `mcp`, and `ponytail` descriptions name the phrases that should load them.
  `clanker gate` skills-inventory now fails a frontmatter description longer
  than the 220-byte prompt clip, instead of listing a truncated trigger.
- `GET /api/sessions/search` and `clanker session search` go through the
  `sessions` guest, so the Search page, the CLI, and the `session_search`
  tool share one hit shape (`id`, `title`, `updated`, `archived`, `turn`,
  `role`, `snippet`, `more`, `truncated`). The guest used to drop `turn`
  and `archived`, which is what the Search page jumps on.
- `clanker chat --help` names the subcommands (`rooms`, `send`, `history`,
  `subscribe`) on the usage line. Bare `chat` is still `chat rooms`.
- `clanker config --help` names `dump` on the usage line. Bare `config` is
  still a dump.
- Web UI PatternFly radius and glass tokens follow the cabinet 2–4px plate
  scale instead of PatternFly's 16px/24px cards and blur. Engraved labels
  share `--track-label`; titles are untracked.

### Fixed

- `gh_read` caches GitHub responses under `(url, token)`, not the URL
  alone, so a rotated `GITHUB_TOKEN` is not served another identity's
  body. Expired files in `state/gh_cache/` are deleted on the next write.
- `GET /api/catalog` no longer holds the catalog lock across a models.dev
  fetch, and the in-process snapshot is dropped when
  `state/models-dev.json` changes, so a `clanker providers refresh` from
  another process is visible without a restart.
- `clanker mcp` recompiles a cached tool when its `.wasm` file changes,
  matching the agent loop.
- Creating a board card that names a goal already mirrored by a live card
  returns that card instead of posting a second add. A retried HTTP POST or
  two browsers mirroring the same goal used to leave two cards; the fold
  now keeps the first.
- `clanker notify` (and the peers notify tool) stamps a delivery id that is
  stable for a given message within a 60-second window, so a retry after a
  lost response is dropped by the inbox instead of stored twice. Pass `id`
  to pin a longer-lived key.
- `note_write` of a sentence already in `state/learnings.md` returns
  `duplicate` and does not append a second bullet.
- Trimming `state/autolearn.jsonl`, `state/reasoning.jsonl`, and
  `state/token_stats.jsonl` reads a bounded tail instead of the whole file.
  A log that had grown past its cap used to allocate without bound (autolearn
  with an unlimited read) and then fail to trim, so the file kept growing.
- Session search no longer opens every conversation database when the FTS
  index already named the matching ids.
- Parallel tool workers now receive the same agent sandbox extras as the
  sequential path, including the conversation `session_id`. A parallel
  kernel, debug, or jobs call used to land under `"default"` instead of the
  run's session.
- `clanker run --stream` was documented and parsed, then refused as not an
  option for the command, so a monitor could not get the live usage lines
  the flag exists to print.
- `clanker chat send <room>` with no message said `clanker notify` needed
  one. The two commands shared the same missing-argument token.
- Session databases, their WAL sidecars, and the session full-text index are
  created owner-only (0600). sqlite3's default create mode left conversation
  text world-readable on a shared machine.
- Trimming `state/reasoning.jsonl` keeps the owner-only mode; the rewrite
  used to drop it to the process umask.
- A failed scheduled entry logs the task's length, not the task text.
- Process-global DAP session and background-job tables are released at
  exit, so a debug-tool run that timed out no longer leaves a hash-map
  allocation in the DebugAllocator leak report.
- `clanker doctor` no longer treats a backup snapshot named with an impossible
  calendar date (31 April, 29 February in a non-leap year) as the newest
  snapshot. Those names used to overflow into a later real day and win the
  lexicographic newest-name scan.
- The Runs list labels a run "yesterday" on calendar day, not after 24 wall
  hours. The morning after a spring-forward a Sunday run was still "23 hours
  ago".

## [0.2.1] - 2026-08-31

### Fixed

- The `improve` worktree's base-ref probe asked `git rev-parse` about the
  process's current directory rather than a named repository. The only
  behavior change is to its test, which built a fixture repository and then
  asserted against whichever repository it happened to run inside: green on a
  checkout that had `origin/main`, red on one that did not, which is what a
  tag checkout is. `v0.2.0` was tagged but never published for this reason.

## [0.2.0] - 2026-08-31

### Breaking

- The committed `config.toml` renames the Moonshot provider table
  `[providers.kimi-k3]` → `[providers.moonshotai]`, and the shipped
  `default_provider` value changes from `"kimi-k3"` to `"moonshotai"`.
  A `default_provider = "kimi-k3"` pinned in `config.local.toml` stops
  resolving after upgrade (`UnknownProvider`) unless a
  `[providers.kimi-k3]` table is still defined there. Migration: rename
  the pin to `"moonshotai"`; the `kimi-k3` model is unchanged.
- Provider default models move to the newest general-purpose catalog
  models: DeepSeek `deepseek-v4-flash` → `deepseek-v4-pro`, OpenAI
  `gpt-4o-mini` → `gpt-5.6`, Anthropic `claude-sonnet-5` →
  `claude-opus-5`, Muse Spark `muse-spark-1.2-contributor` →
  `muse-spark-1.2`. Local ollama/vLLM ids are unchanged. An upgrade that
  did not pin a model now talks to a different model, with different
  behavior and cost. Migration: pin the previous default in
  `config.local.toml` before upgrading, e.g.

  ```toml
  [providers.deepseek]
  default_model = "deepseek-v4-flash"

  [models."deepseek/deepseek-v4-flash"]
  provider = "deepseek"
  ```

  One `default_model` + `[models."<provider>/<old-model>"]` pair per
  provider reproduces the 0.1.0 behavior exactly. Specs (context, cost,
  capabilities) come from the models.dev snapshot.
- `[memory.chunk]`, `[memory.embedding]` and `[memory.vector] backend` are
  gone: nothing reads them since the native `src/memory/` layer was replaced
  by the sandboxed `memory` tool, and the reference documented them as
  settings. `[memory]` now carries `backend`, `vector.top_k` and
  `vector.threshold`, all three read; setting one of the removed keys is
  reported as an unknown key instead of being silently ignored. Migration:
  delete the removed tables and pass chunk size, overlap, strategy and the
  embedder to the `memory` tool call instead:

  ```toml
  # before — delete these tables
  [memory.chunk]
  size = 800
  overlap = 120
  strategy = "markdown"

  [memory.embedding]
  provider = ""
  model = ""

  [memory.vector]
  backend = "builtin"

  # after — only the read keys remain
  [memory]
  backend = "hybrid"

  [memory.vector]
  top_k = 5
  threshold = 0.35
  ```

- `thinking_schema` gained an `anthropic_thinking` value, and its unset
  default is now the wire kind's own shape rather than one global
  `reasoning_effort`. The Anthropic Messages body carries
  `"thinking":{"type":"adaptive"}` with the level in
  `"output_config":{"effort":...}`, and sends no `temperature`/`top_p`:
  current Claude models removed all three of `temperature`/`top_p`/`top_k`
  and answer 400 on any value. Set `thinking_schema = "reasoning_effort"`
  explicitly to run an older Claude SKU that still takes the flat field.
  The endpoint's answer to the new body was **not** verified live — no
  Anthropic credential was available — so this is a body-shape change
  grounded in the API reference, with unit coverage on the emitted JSON.

- The deprecated `clanker serve --port` alias is removed. Scripts and service
  files that pass `--port <n>` fail to start against this build. Migration:
  pass `--webui-port <n>`; details under Removed.
- Saved conversations move from one JSON file per session
  (`state/sessions/<id>.json`, the v0.1.0 transcript store) to one SQLite
  database per conversation (`state/sessions/<id>.db`). This release does
  not read the old `.json` files and does not import them, so after
  upgrading existing conversations vanish from session pickers,
  `--continue`, search, export and the web UI. Nothing in this release
  reads or removes the `.json` files themselves; see Added for what ships
  instead. Migration: none automatic. Before upgrading, stay on v0.1.0
  and run `clanker session export <id>` for any transcript you still
  need, or copy `state/sessions/*.json` aside for reference. Rollback:
  reinstall v0.1.0, which lists and reads `.json` transcripts again and
  ignores the new `.db` files.

### Added

- `clanker gate` has a `skills-inventory` check: every `skills/*.md` file
  other than `SYSTEM.md` must be discoverable in the agent's prompt with a
  name and a non-empty description. The prompt discloses only the
  description, so a skill it drops (unparseable), or lists bare (a name, no
  description), has no trigger and never fires. The check parses each file
  with the same `skills_logic.parseMeta` the prompt uses, and names every
  offender in its failure.

- `clanker doctor` (and `setup`) gained a `state backups` section that reads
  the layout `scripts/backup-state.sh` maintains: it warns when `state` is a
  checkout directory the backup script refuses, when no snapshot has ever
  been promoted, when the newest snapshot is over two hours old (the timer
  runs every 30 minutes), and when `CLANKER_BACKUP_OFFSITE_DEST` is unset so
  every copy still shares the store's disk. Backup health was previously
  visible only in the systemd journal.

- Bug reports gained a `## Blocked on` convention: a non-empty body names the
  concrete thing this machine lacks (a credential, a live endpoint, an
  external reference), and the improve backlog refuses to seed such a report
  to an autonomous run — a loop that cannot obtain the missing thing can only
  guess, and a test asserting the guess passes for the same reason the guess
  is wrong. The `reports create` scaffold now carries the section empty
  (empty means "not blocked"); clearing the body when the blocker lifts puts
  the report back in the backlog. The two currently key-blocked reports
  (gemini thinking row, Anthropic reasoning wire) carry it filled.

- `improve-self` seeds its plan phase from the repository's own records
  before spending a model call on ideas: open or reopened bug reports under
  `docs/reports/`, PRD known issues and unchecked requirements, and planned
  `docs/ROADMAP.md` items, scored in that order (a reopened report — a fix
  that did not hold — outranks an open one). Seeded ideas pass the same
  already-tried and writable-target dedup as model-proposed ones, records
  marked `Investigating` are left to whoever is on them, ROADMAP items whose
  named files no longer exist are skipped, and the planning call remains the
  fallback once the backlog runs dry. Off via `improve.backlog = false`.

- `clanker gate` has a twelfth check, `dep-patches`: every `patches/*.patch`
  must be applied to the dependency tree its `build.zig.zon` `.hash` pin
  names, under `zig-pkg/`. That directory is gitignored and therefore
  per-worktree, `zig build` extracts pristine upstream tarballs into it, and
  `scripts/apply-patches.sh` was called by nothing, so a fresh worktree built,
  tested and gated green against pristine vaxis and zwasm. It only reports:
  `zig build` first (nothing exists to patch before the trees are extracted),
  then `scripts/apply-patches.sh`, which is the ordering the failure names.

- `clanker gate` has a `webui-budget` check: the web UI's first-paint payload
  (the document plus every `/webui/…` URL its head and body pull eagerly,
  parsed from the shipped `index.html`) must stay under 1.6 MB raw, with
  tighter per-file caps on index.html, app.css, views.css, app.js, and the
  vendored PatternFly sheet. Nothing stated how large the page's eager
  download may get, so weight accreted one feature at a time with no check
  to say when enough was enough. The budgets are measured bytes plus ~15%;
  raising one is an edit to the table in `src/gate/checks.zig`, made with a
  fresh measurement beside it.

- A bundled `Ponytail` skill brings the minimal-code ladder and its review,
  audit, debt, gain, and help commands into clanker's native skill system. A
  matching `SessionStart` hook activates it for clanker agents without a
  separate plugin runtime.

- The Web UI Models page now has an enable checkbox for every configured
  model. Disabled models keep their full configuration in `config.local.toml`
  but disappear from the chat model selectors until they are enabled again.
  The shared Web UI type scale is also more legible, and redundant/generated
  helper copy was removed from the empty chat and Models surfaces.

- Native Codex, Grok, and Claude provider plugins now support clanker-owned
  OAuth alongside their usual API-key environment variables. `clanker auth
  login|status|logout` runs device authorization for Codex/Grok and PKCE for
  Claude, stores refreshable tokens as owner-only files under
  `agent.state_dir/oauth`, rotates refresh tokens in process, and sends model
  traffic directly through the Responses or Anthropic Messages transports.
  An available API key wins, making the same provider usable interactively
  with OAuth and in CI with a key. This path does not use ACP, launch a vendor
  CLI, or import another application's credentials.

- `--backend` / `[agent] backend` on `run`, `repl`, and `goal` (and the
  same field on `POST /api/run`) drives a local coding-agent CLI — `grok`,
  `claude`, or `codex` — instead of the in-process LLM loop. clanker is the
  ACP *client* (initialize, authenticate when required, session/new,
  session/prompt, session/update, session/request_permission); first-party
  headless spawn (`grok -p`, `claude -p`, `codex exec`) is the fallback when
  ACP is missing, hangs, or a vendor update breaks it. The vendor credential
  never enters clanker. The web UI model picker and TUI `/model` list
  installed CLIs (PATH / configured command) in a "Local coding-agent
  backend" group. Unset keeps today's in-process loop. ADR 0032 / PRD 0043.

- The streaming `POST /api/run` response emits an `llm_start` control
  frame at the top of each agent iteration, carrying `served_by`, `model`
  and the zero-based `iteration`. The web UI's live run graph has always
  had a handler for that event and no server path emitted one, so
  iterations were drawn without the model that served them. `served_by`
  is who the turn started on; the `done` trailer stays the record of who
  finished it, since the fallback chain can repoint the provider
  mid-turn.

- `clanker worktree prepare [<path>]` and `clanker worktree add <path>
  [<base>]` give a worktree made by hand with `git worktree add` the two
  gitignored files it does not inherit: `.env` and `config.local.toml`.
  Without them every verb inside that worktree resolved the committed
  `config.toml` `default_provider` with no key behind it, so `clanker commit`
  fell back to the degraded one-commit plan that `--yes` refuses and every
  other model-calling verb failed the same way. The worktrees clanker makes
  for itself already linked both files (`src/improve/worktree.zig`); the
  worktree the repository rules require of every agent session had no such
  step. `add` also fetches `origin` and branches from the remote tip, which
  is what those rules ask for. The new `[agent]
  worktree_link_local_config = false` refuses the link for a checkout whose
  worktrees must not reach the main tree's credentials; it is read from the
  main checkout's config, since the worktree cannot see `config.local.toml`
  yet. Guest wasm is deliberately not linked — a build writes into
  `zig-out` — so `prepare` reports whether `zig-out/tools` is built and
  prints the `zig build tools` line instead.

- `clanker gate` runs a `js-suite-coverage` gate: every `ui/**/*.test.mjs`
  on disk is registered in `build.zig` as a `node --test` step. The web UI
  suites are named there one by one — node has no working directory mode
  (`node --test ui/app/` resolves the positional as a module path and fails
  on the directory itself) — so a suite nobody adds a line for is never run,
  and a green `zig build test` cannot show it. Sweeping the suites by hand
  is `node --test 'ui/**/*.test.mjs'`.

- The web UI composer's Advanced fold gains a per-chat reasoning-effort
  select (`none`/`low`/`medium`/`high`/`max`, default leaves the
  classifier, per-model setting and sampling profile in charge). It rides
  `POST /api/run` as `reasoning_effort` — the request-shaped
  `--reasoning-effort` / TUI `/effort` pin — persists in the browser, and
  a pinned value stays visible on the fold's summary while it is closed.
  An unknown value is refused with a 400.

- Composer `@rel/path` mentions expand into fenced file bytes on REPL
  submit (dotenv, `..`, and absolute paths are refused; files over 32 KiB
  truncate). Markdown `clanker session export` when the destination ends
  in `.md`. `/compact [hint]` schedules a history compact on the next
  turn and can tell the summarizer what to keep.

- `providers.<name>.extra_body`: a JSON object merged last into
  `openai_compat` and `azure_openai` chat bodies so gateways that need
  non-standard fields (NVIDIA NIM `chat_template_kwargs`) can enable
  thinking. Refused at config load if it is not an object. Same-name keys
  overwrite generated fields.

- Prompt-cache idle warning: after a cache-accounted completion, a pause
  longer than five minutes on *that* provider/model logs that Anthropic's
  prompt cache is likely cold before the next send, and an unexpected
  miss (warm expected, `cache_hit` 0) is logged after. The stamp is
  independent of `modules.token_stats`.

- `repo_search` rg, ast-grep, and host-fallback (`ck_fs_grep` when rg is
  missing) hits include `symbol` / `symbol_kind` / `symbol_line` for the
  enclosing declaration (Zig first, with a `def`/`function`/`class`
  fallback) so the model can see file shape without a follow-up read.

- `clanker rfc create` now passes a fourth positional as the research
  note path, so `create` can link `docs/research/` the way the `rfc` tool
  already did.

- `clanker doctor` gains a `worktree links` section when it runs inside a
  linked git worktree: it names the main checkout and asserts that each
  gitignored entry the worktree is given as a symlink back to that checkout
  is still a symlink. `state/improvements.jsonl` and `state/history` fail
  when they are a private copy — that is the improve ledger silently
  detaching, where a run's writes are thrown away with the worktree — and
  `.env` / `config.local.toml` warn, since a worktree may hold its own on
  purpose. Every line prints the path it should point at. Nothing asserted
  this before: `atomic_write.writeFile`'s unit tests pin the one writer the
  defect lived in, not the invariant that the links survive.

- `rename` on the four record stores that lacked it: `clanker rfc rename`,
  `clanker adr rename`, `clanker prd rename` and `clanker research rename`,
  matching `clanker reports rename`. Each moves a record inside its own store
  and rewrites its inventory link in the same call, then lists the in-store
  files still naming the old record; mentions elsewhere in the tree are
  outside the tool's grants and are called out as such rather than missed
  silently. Renaming by hand with `git mv` leaves the inventory link dangling,
  which is why this is a verb.

  For the three numbered stores the record keeps its **number**. RFCs, ADRs
  and PRDs are cited by number in prose across `CLAUDE.md`, `AGENTS.md` and
  source comments, and a scan of filenames cannot see those citations — so
  moving a number would break exactly the references `rename` exists to
  protect, and an ADR's `superseded` forward link is only as stable as the
  number it names. The slug is a name, the number is identity. A new slug
  carrying a *different* number is refused by name rather than silently
  ignored, since a caller who typed one meant to renumber and needs telling
  that is not a thing. The unnumbered `research` store has no such rule.

- **Sessions moved to SQLite**: one database per conversation
  (`state/sessions/<id>.db`) holds the session record, the transcript and an
  **append-only event stream** (system prompt, task, assistant replies, tool
  calls/results, LLM calls, reasoning, compaction), INSERT-only by trigger.
  The JSON transcript format is gone. Sandboxed tools read sessions through a
  new host channel (`ck_session`, `session: true` descriptor key); the
  sessions/search/export tools keep their interfaces. Mesh peers replicate a
  session's event stream over HTTP (`GET|POST /api/sessions/<id>/events`) with
  dense per-stream seq cursors: appends accepted at cursor+1, duplicates
  dropped, gaps reported for backfill ([ADR 0033](docs/adrs/0033-sessions-are-per-session-sqlite-databases-with-an-append.md),
  [PRD 0044](docs/prds/0044-per-session-sqlite-store-with-an-append-only-event-stream.md)).
  **The four open items shipped** (2026-08-20): automatic fan-out
  (`session_sync.pushTail` runs after every session save), serve-start
  backfill (`session_sync.backfill` at serve start, gap resend on 409), a
  cross-session FTS5 trigram index (`session_fts.zig`, maintained on save,
  linear-scan fallback), and replica transcript projection
  (`session_sync.pullTranscript`, so a peer resumes a session rather than
  only auditing its events).

- Sessions record the **system prompt snapshot** the model was running
  against (`system_prompt` on the stored session, saved from the agent's
  built prompt on every save path: REPL, `run --session`, serve). Session
  export renders it as a System prompt section, so an exported transcript
  shows what the model saw, not just the visible chat. Old sessions decode
  unchanged (the field is absent).

- **TUI slash-command plugins** (PRD 0012): one `{command, help, tool,
  args}.json` in `tui-plugins/` (config `agent.tui_plugins_dir`) becomes a
  `/command` that dispatches to a sandboxed tool, listed in `/help` and the
  palette like a built-in. Enabled via `state/tui_plugins.json` (default
  off); `/tui-plugins` lists and toggles.

- **CLI plugins** (PRD 0012): `clanker <name> [args...]` for a short word
  that is not a built-in command resolves an enabled Tier 1 manifest in
  `cli-plugins/` (config `agent.cli_plugins_dir`; the named sandboxed tool
  receives the remaining argv as `{"args":[...]}`), then a Tier 2
  `clanker-<name>` binary on PATH or `~/.clanker/plugins/` (exec'd, stdio
  inherited). A built-in `Command` is never shadowed; `clanker help` lists
  both tiers marked external.

- **`presets/minimal.toml`** ships the DeepSeek Harness Minimal-mode shape:
  an allowlist of shell + file tools only (`exec`, `read_file`,
  `edit_file`, `list_files`, `find_files`, `file_ops`, `text_diff`,
  `spill`), runnable with `clanker run --preset minimal`.

- `clanker config get <key>` / `clanker config set <key> <value>` read and
  pin one dotted key of the merged config; bare `clanker config` dumps
  config.toml + config.local.toml raw. The `config` tool gains the same
  `get`/`set` actions, so the agent can pin a setting too.

  Every flag with a persistent twin in config (say `--reasoning-effort` and
  `[agent] reasoning_effort`) previously needed config.local.toml edited by
  hand, and `--dump-config` could show the merged result but not write
  anything back. `set` writes config.local.toml only — never config.toml —
  replacing one line and leaving the rest of the file byte-identical,
  comments included. It refuses a key the loader's schema does not know
  (where a typo'd TOML key is silently ignored), refuses a value that does
  not parse as the key's type, and refuses the quoted-key table sections
  (`providers`, `models`, `mcp_servers`). The CLI verb additionally reloads
  the config after the write and restores the file when the loader's
  semantic validation refuses the value (an enum spelling the type check
  cannot catch would otherwise fail every next invocation at load time).
  Closes the missing-tool report
  `docs/reports/investigations/2026-08-17-missing-clanker-tool-no-verb-reads-or-sets-a-config-key.md`.

- `GET /api/metrics` reports background jobs and LLM latency. Two blind
  spots on the serving path close with it.

  `jobs` (`starts_total`, `completions_total`, `errors_total`, `active`)
  covers `ck_job` exec children and background subagents, which had no
  counter and no log line of any kind. `ck_job` is start-and-forget, so
  nothing is obliged to call `wait`, and a completed row is dropped once it
  ages past `max_retained_done` — a background job that failed left no
  trace anywhere. `active` is a gauge, so a job that starts and never
  finishes is visible as drift rather than only as a missing completion.

  `llm` gains `timeouts_total` and a seconds-scale latency histogram
  (`latency_ms_sum` plus `le_1000`/`le_5000`/`le_15000`/`le_60000`). The
  per-call duration already reached `state/token_stats.jsonl`, but no
  aggregate reached the endpoint, so "is the provider slow or down?" could
  only be answered by parsing a log file. Timeouts are counted apart from
  errors because a lapsed deadline is the one provider failure retrying the
  same endpoint cannot fix. Both are recorded ahead of the
  `modules.token_stats` guard: turning that module off no longer also turns
  off the latency signal.

- Background job state transitions are logged: start (`info`, with the
  session and `argv[0]`), clean exit (`debug`), and non-zero exit, signal,
  failed reap, or subagent error (`warn`). Each line carries the log
  context of whoever started the job, captured at start — the correlation
  id is threadlocal and does not survive `std.Thread.spawn`, so a waiter
  thread reading it live would report nothing. A reap failure used to
  return silently, leaving `wait` to answer a bare "wait failed" with the
  reason recorded nowhere.

- `clanker commit --all` groups every tracked change instead of only what is
  staged. The `smart_commit` guest has always taken both scopes and the two
  commit different copies of a file (`staged` builds each group in the index,
  so a hunk-narrowed index lands exactly as staged; `all` commits by pathspec
  and so takes the worktree copy), but the CLI hardcoded `staged` while its
  own `--help` said it grouped "staged (or all) files". The preview and the
  write are given the same scope, so the plan that is confirmed is the plan
  that lands.

- `clanker goal --help`, `clanker autoresearch --help` and `clanker repl
  --help` name every flag their command accepts. `goal` took `--provider`,
  `--model` and `--reasoning-effort` and documented none of them,
  `autoresearch` took `--provider`/`--model`, and `repl` took `--preset` and
  `--mascot-speed`; the parser reads a spec's `flags` list while `--help`
  prints its hand-written `detail`, so the two drifted with nothing comparing
  them. A test now fails on any flag a command accepts without documenting.

- `clanker-proxy` exits 2 on a bad invocation instead of 0. A missing `--host`
  value, an unparseable `--port`, and an unrecognized flag all printed the
  usage line and returned normally from `main`, so `clanker-proxy --prot 9000
  && curl ...` read a refused invocation as a started proxy. Each now names the
  offending argument on stderr and exits 2, the same usage-error code `clanker`
  itself uses. `clanker-proxy --help` / `-h` is a real flag now (previously it
  fell through to the unknown-argument branch) and prints the option reference
  on stdout, exit 0.
- The URL a starting listener prints goes to stdout, not stderr. `clanker
  serve` with stdout piped promised "the original bare `http://host:port/webui`
  line", and `clanker-proxy` its `http://host:port/v1` line, but both went
  through `std.debug.print`, which writes to stderr: `clanker serve | grep -m1
  webui` blocked forever while the URL scrolled past on the terminal.
- `clanker --help` and every `clanker <command> --help` name `--profile
  <name>` and `--dump-config`. Both are accepted on every command and their own
  `clanker --profile -h` said "Available on every command", but neither help
  footer listed them, so nothing an operator could read said they existed. A
  test now pins every flag the parser treats as global to both footers.

- `clanker git <args...>` is a transparent passthrough again. It captured both
  of git's streams and replayed them after git had finished, so `clanker git
  log` never reached a pager, `| head` could not stop it early, and a large
  `diff` was held whole in memory; every nonzero status was then flattened to
  1 with a "git exited with an error" line printed under git's own message.
  Stdio is inherited and git's own exit status is the command's, so
  `clanker git diff --quiet` is 1 for "there are changes" and 128 for "not a
  repository", the way the callers of those codes expect.
- `clanker commit` with stdin redirected (a script, CI, `clanker commit
  </dev/null`) read the unanswerable `Proceed? [y/N]` prompt as a no: it
  printed "aborted" and exited 0, so an automated caller was told it had
  succeeded at committing nothing. It now refuses with a diagnostic naming
  `--yes`, and exits 1.
- The five record stores (`reports`, `research`, `rfc`, `adr`, `prd`) reported
  a refused request as a timestamped `[ERROR] ts_ms=...` log record, so
  `clanker adr open <missing>` read like a subsystem fault while
  `clanker workflow show <missing>` — the same mistake — answered with a plain
  `error: ...` line. Both are diagnostics now. An answer that is not readable
  JSON stays a log record: that one really is a broken build, not a bad
  argument.
- `clanker mesh` printed two error lines for one failure, the second vaguer
  than the first: the specific "clanker serve is not reachable at <url>" was
  followed by a generic "clanker serve is not running". Only the line naming
  the URL it dialled survives, which is what identifies the serve on a host
  running several.
- `clanker --continue -h` and the other aliased or value-taking options headed
  their help with a usage line that does not run — `usage: clanker --continue,
  -c -h`, `usage: clanker --mascot-size <size> -h`. The usage line carries the
  primary spelling; the aliases stay in the heading below it.
- `clanker stats --model x` reported the rejected flag as `--model, -m`, which
  reads as two arguments. It names the spelling on its own now.
- `clanker sessions` listed nothing and exited 1 with "query must be at least 3
  characters". The listing reaches the `sessions` guest through the CLI's
  generic passthrough, which always sends `{"args":"<argv tail>"}` — empty for
  a bare `clanker sessions` — and the guest read that empty string as a search
  query. A blank `q`/`args` is no query now; the three-character floor still
  applies to a query the caller actually typed.

- `clanker session search <2-char query>` printed its complaint on stdout and
  exited 0, so a script could not tell a rejected query from a search that
  matched nothing, and read the diagnostic as a result row. It is a usage error
  on stderr with exit 2, like every other rejected invocation.

- Every `clanker preset` failure exited 0: an unknown subcommand, a missing
  name, an invalid name, a preset that does not exist and one that already
  exists all printed `error: ...` and then reported success. Usage mistakes
  exit 2 and the two not-found cases exit 1, matching `clanker workflow`.

- `clanker help --help` wrote the command list to stderr while every other
  spelling of `--help` writes it to stdout, so that one form could not be
  piped into a pager.

- `NO_COLOR=` (present but empty) suppressed colour in `clanker run` output and
  the `clanker serve` banner while the REPL kept its theme. https://no-color.org
  says present *and non-empty*; one predicate (`src/util/no_color.zig`) now
  answers for all three.

- The five record stores (`reports`, `research`, `rfc`, `adr`, `prd`) reported
  usage mistakes as timestamped `[ERROR] ts_ms=... ` log records rather than the
  `error: ...` diagnostic every other command prints, so `clanker reports bogus`
  and `clanker preset bogus` — the same mistake — came back in two formats.
  Tool failures stay log records; they are runtime events, not usage.

- The web UI's elevation is a token again. Three rungs of shadow existed but
  only two had names, so a plate seated on the backplane was retyped as a
  literal at sixteen sites in five recipes (`0 1px 2px`/`3px`/`4px` between
  0.04 and 0.12 alpha), the chat composer among them, where it had grown the
  full rounded-card pair of a hairline plus a soft 24px bloom that raised on
  focus. A literal shadow is invisible to a theme: `:root`, the system-dark
  block and all ten `themes/*.json` retune `--lift` and `--lift-high`, so
  those sixteen kept casting a light-theme black smudge on graphite and under
  hackerman's green-on-black. The seated rung is `--lift-low` now, declared
  beside the other two in every theme, and `ui/app/design-tokens.test.mjs`
  fails on any offset shadow that is not a rung. The mobile chat drawer keeps
  its sideways cast, which no vertical rung says, and names `--scrim` for it.
- The music dock's controls are drawn from the web UI's icon grid instead of
  typed. Its transport pulled glyphs from three Unicode blocks at once (bars
  from U+23xx, a triangle from U+25B6, speakers from U+1F50A) and the last of
  those are emoji, so a browser painted the mute and volume buttons in its own
  colours next to monochrome siblings whatever the theme said. `ICON_PATHS`
  gains `play`, `pause`, `prev`, `next`, `volume`, `mute` and `note` on the
  same 24-grid and 1.75 stroke as every other icon, and the dock reaches for
  them through `api.icon`. Emoji stay where they are content -- reactions,
  room avatars, `:shortcode:` -- and a test now pins that they are never
  chrome.
- The web UI's indicator lamps are one recipe again. The dome the sheet's
  header calls "one boldness, spent in one place" had been retyped by hand at
  five call sites and had drifted to two highlight opacities, three glow
  radii, and a Health-plugin variant that mixed against `--paper` with no glow
  at all; the Arena's lamp had given up and become a flat dot in an amber
  (`#e5b54a`) that belonged to no palette. The dome is now `--lamp-dome` /
  `--lamp-ring` / `--lamp-glow`, coloured by `color:` at the element, and
  every lamp reads it. `ui/app/design-tokens.test.mjs` fails on a retype.
- Spacing in the web UI names its token. 155 declarations across `app.css`,
  `views.css` and the Health plugin spelled a rung of the scale as its number
  (`gap: 0.4rem` for `var(--space-2)`), so a change to the scale would have
  reached only two thirds of the places that meant it. Rendering is
  unchanged; the values are identical. Optical values between rungs stay
  literals, and `ui/app/design-tokens.test.mjs` pins the difference.
- The favicon is painted from the cabinet palette. The mark draws the
  identity's own shapes (panel plate, machined bezel, lit lamp, legend plate)
  but did it in GitHub-dark's chrome: a `#0d1117` plate and a `#555c67` slate
  bezel, both cool against the warm RAL greys, beside a lamp green that was
  already the `--ok` token. `ui/app/core/layout.test.mjs` now checks every
  colour in the mark against the palette the sheet declares, the same guard
  that purged the borrowed palette from the code wells.
- The web UI's Models view announces each panel's outcome on its own status
  line (`#models-status`, `#models-live-status`, `#models-catalog-status`)
  and writes failures too. One shared `aria-live` line was only ever written
  on success, so after a failed live listing a screen reader kept hearing a
  stale "12 catalog matches." from the Discover panel.

- `--quiet`/`-q`, accepted on every command, drops logging to errors only. It
  is the missing counterpart to `--verbose`: progress logging runs at `info`
  by default, so a scripted `clanker run` collected `[INFO] ... [exec]`
  tracing on stderr that only the `CLANKER_LOG_LEVEL` environment variable
  could turn off. Precedence is file, then environment, then flags, with
  `--verbose` beating `--quiet` when both are given.
- `zig build test` runs `ui/app/design-tokens.test.mjs`, which fails when a
  stylesheet under `ui/app/` or `ui/plugins/` sets a `border-radius` or
  `font-size` that is not one of the declared tokens. An off-scale literal
  reads as no bug at all, so nothing used to catch the sheets drifting back
  toward the rounded-card default one declaration at a time.
- `ui/app/design-tokens.test.mjs` also pins the card colour palette: a rule
  keyed on `[data-color="…"]` must reach for a `--card-*` token, each hue
  must be declared exactly once (they are theme-constant by design), and
  each must pair with an ink token it clears 5.5:1 against. Radius and type
  were already pinned; colour was the axis with nothing watching it.
- `clanker gate` runs a `test-root-coverage` gate: every file under `src/`
  with a top-level `test` block must be referenced from the comptime import
  block in `src/main.zig`. Zig 0.16 runs test blocks only in the root file,
  so a module missing from that list compiles and its tests never run while
  `zig build test` stays green.

- `/rfc` in the REPL: the RFC store, with the same subcommands, records and
  rendering as `clanker rfc` (`list`, `search`, `open`, `checklist`,
  `create`, `append`, `update`, `recommend`, `status`), folded into the
  transcript. Both surfaces call the same `rfc` tool through one
  implementation, so what `/rfc` writes is what `clanker rfc` reads.
- The TUI composer previews slash commands as they are typed: a draft
  starting with `/` lists the matching commands above the input box —
  spelling, argument hint, and help — so `/go` shows `/goal` and what it
  does before Tab or Enter is pressed. A bare `/` opens the discovery
  list (first commands plus a pointer at the Ctrl-P palette), and once a
  command's arguments are being typed its row stays on screen as a
  signature hint. Preview rows are reserved from the transcript, never
  drawn over it.
- Deadlines on the agent's own model call, so a provider that accepts the
  connection and then goes quiet fails the turn instead of hanging the run
  forever. `agent.request_timeout_ms` bounds one non-streaming completion
  end to end and the wait for a streaming one's first bytes;
  `agent.stream_idle_timeout_ms` bounds the gap between reads once a
  stream is flowing. Both are bounded by default (900000 and 120000, the
  values the shipped `config.toml` restates), because a config that omits
  them is the case with no error to recover from; `0` on either is the
  explicit opt-out that leaves the clock unbounded. A lapsed
  deadline surfaces as `Timeout` and goes straight to
  `agent.fallback_providers` rather than being retried against the same
  silent endpoint. Set both: a streaming read completes only on a full
  8 KiB buffer or end of stream, so a stream that dies after a few
  hundred bytes is the first-byte clock's case, not the idle clock's.
- `agent.repeat_tool_abort_threshold` fails a turn with `RepeatedToolCalls`
  after that many consecutive canonical-equivalent tool calls, the
  terminal counterpart to the advisory `agent.repeat_tool_thresholds`
  reminders. Defaults to `0` (off).
- `clanker janitor` sweeps spilled tool results under `state/spills/`
  older than 12h. A spill is run-scoped — its locator lives only on the
  request copy of a message, never in a saved transcript — so once the run
  ends nothing can ask for the file again. Nothing had ever removed them,
  and because every non-repl run shares the `default` bucket they
  accumulated there indefinitely.
- `ck_fs_stat` reports `mtime_ms`. Spill ids are content hashes, so their
  file names carry no order for a newest-N rule to sort by; the timestamp
  is what lets the sweep tell a live run's spill from a dead one's.

- The REPL's `/effort`, `/model` and `/preset` all open the shared modal
  picker from the bare command. `/effort` lists none/low/medium/high/max
  plus `default`, one-line description per row, marks the currently
  effective level and shows where it comes from (pin, `auto_thinking`
  classifier, per-model config, or sampling profile); Enter pins
  `agent.reasoning_effort` for the session and `default` clears the pin.
  `/model` marks the active provider/model, carries each row's spec
  inline (context window, cost per 1M in/out, category), and
  lists only models whose provider passes the offline credential gate
  `providers check` uses — an entry whose `api_key_env` is unset no longer
  appears. A keyless loopback provider (vllm, ollama) is additionally
  probed with one local TCP connect: a stopped local server's models no
  longer list either, while nothing is ever pinged over a network. `/preset` lists `presets/` with each preset's `description` as
  its preview line and the active preset marked; in a non-blank session it
  explains the blank-session rule instead of opening a dead picker.
- `--reasoning-effort <none|low|medium|high|max>` on `clanker` (the bare
  REPL), `run`, and `goal` pins every turn's reasoning effort for that
  invocation, and a new `[agent] reasoning_effort` config key pins it
  persistently. The pin beats the `auto_thinking` classifier, the
  per-model `reasoning_effort`, and the sampling-profile default; a bad
  value is a usage error at parse time.
- `clanker graph answer [run-id]` prints the final answer a recorded run
  produced — the latest run's, or the named run's. The graph was already
  the only durable copy of an answer once the terminal scrolls
  (`clanker run` saves no session), but nothing could read it back and it
  kept only a 4000-byte preview; the final node now retains up to 64 KiB,
  and an older or longer record says how much of the answer it holds
  (docs/reports/investigations/2026-08-17-missing-clanker-tool-no-verb-prints-a-runs-final-answer.md).
- `clanker reports rename <path> <new-slug>` (and a `rename` action on the
  `reports` tool and `POST /api/reports`) moves a record to a new filename
  inside its own store, rewrites its inventory link under compare-and-swap,
  and lists every file in the two stores still naming the old record. A
  `missing-clanker-tool-` filename marker survives the rename whether or
  not the new slug carries it — enforced by the tool, like `create`
  (docs/reports/investigations/2026-08-17-missing-clanker-tool-record-stores-cannot-rename-a-record.md).
- A `missing-tool` record kind on `clanker reports create` (and the
  `reports` tool), for documenting a basic verb clanker lacks. The record
  lands in the investigations store with the tool inserting
  `missing-clanker-tool-` into the filename after the date — enforced by
  the tool itself rather than trusted from the caller — so absent tooling
  is findable by name; the scaffold asks for the ad-hoc fallback used and
  the proposed verb, and the normal `status` lifecycle applies.
- A browsable run list in the web UI's Runs view. The view had only a
  `<select>`, which can show one run at a time, so a page of recorded runs
  could not be read without opening the dropdown and none of it was dated —
  a listing that had gone stale looked exactly like a current one. Rows now
  sit under Today / Yesterday / a date, each carrying its relative time, run
  id, provider, step count, duration and token total. A nested run is
  indented and names the run it belongs to. Clicking a row selects it through
  the same `<select>`, so there is still one selection and the graph below is
  unchanged. The filter box drives the list and the dropdown together.
- `failed` on each entry of `GET /api/runs`, and `failed` in a recorded
  graph. A run is failed when a check on it returned a failing verdict — the
  agent loop records one per tool declared `check: true` — so a run with no
  check node is unjudged rather than failed. The flag is stamped at write
  time and stored with the other listing scalars, ahead of `task`, so a
  picker reading the 4 KiB prefix can see it. Graphs recorded before this
  read `false`.
- HTTP endpoints for the five record stores on `clanker serve`:
  `GET|POST /api/reports`, `/api/rfc`, `/api/adr`, `/api/prd` and
  `/api/research`. Each relays the tool of the same name, so the CLI, the
  agent and HTTP share one implementation and one set of field names — the
  request fields are the tool's own `input_schema`. `GET` serves the reads
  (`list`, `search`, `open`, plus `checklist` on `rfc`/`prd` and `plan` on
  `research`), taking its fields from the query string and defaulting
  `action` to `list`; `POST` serves the writes (`create`, `append`,
  `update`, `status`, plus `recommend` on `rfc`), taking the guest's input
  object as its JSON body. One endpoint per *tool*, not per store: `reports`
  covers `docs/reports/` and `docs/runbooks/` both.
  - A write action named on `GET`, a read action named on `POST`, and a
    `POST` with no `action` are refused with 400 before the guest runs, so no
    safe method can change a record; any other method is 405.
  - Refusals keep the neighbouring endpoints' mapping: a missing record is
    404 and every other refusal is 400. A write against text the record no
    longer has comes back as the guest's own "open it again and retry"
    refusal, never a silent overwrite and never a 500.
  - `research sweep` is not exposed: it performs network egress and can run
    for tens of seconds. It stays on `clanker research sweep` and the agent.
  - No new `modules.*` flag, matching the ungated `/api/skills`,
    `/api/logs`, `/api/knowledge` and `/api/prompts`. The web UI view over
    these endpoints is a separate follow-up.
- `clanker adr` and `clanker prd`, plus the `adr` and `prd` tools behind them:
  the two record stores that had no verb and were maintained by hand. `adr`
  covers `list`, `search`, `open`, `create`, `append`, `update` and `status`
  over `docs/adrs/`; `prd` adds `checklist` over `docs/prds/`. Both allocate
  the next number, render the store's `TEMPLATE.md` and maintain its index, so
  the CLI, the web UI and the agent share one implementation. `adr search`
  spans the ADRs, RFCs and PRDs together and `prd search` the PRDs and ADRs,
  because which store a hit lands in is the answer: an ADR means the question
  is settled, an RFC means it is still open, a PRD means a feature already
  specifies around it.
  - `adr create` requires consequences, and `adr status ... superseded`
    requires a note naming the replacement — a decision record that only
    argues for itself, or that is reversed by editing its history out, is
    worthless to whoever later asks whether to revisit it.
  - `prd status ... shipped` requires a note naming the source files that are
    now the single source of truth, and `prd list` groups by status with the
    unfinished work first.
  - New: `docs/adrs/README.md` (the store had no index), inventory markers in
    `docs/prds/README.md`, and `{{placeholder}}`s in both `TEMPLATE.md` files
    so the tools can render them.
- `clanker research`: the `research` tool on the CLI, with `list`, `plan`,
  `sweep`, `search`, `open`, `create`, `append`, `update` and `status`. It
  calls the same sandboxed tool the agent uses, so the notes in
  `docs/research/`, their inventory and the compare-and-swap writes are shared
  rather than reimplemented.
- Brave Search and Marginalia as the research sweep's fourth and fifth web
  backends. Brave is keyed on `BRAVE_SEARCH_KEY` (sent as a header, so it stays
  out of any log that records the URL) and runs its own crawl rather than
  reselling another index. Marginalia is the public API, needs no key at all,
  and is last so a sweep always has one more thing to try however little is
  configured; its index is independent and biased towards small non-commercial
  pages, so it surfaces what the mainstream engines rank away.
- Scraped titles and snippets have their internal whitespace collapsed. A
  title laid out for a browser arrives carrying newlines — Marginalia returns
  ziglang.org as "Home\n  ⚡\n  Zig Programming Language" — which printed as
  three ragged lines in the middle of a result list.
- Google as the research sweep's third web backend, after DuckDuckGo Lite and
  Bing, reached through the Programmable Search JSON API and enabled by setting
  both `GOOGLE_SEARCH_KEY` and `GOOGLE_SEARCH_CX`. With either unset the
  backend is skipped and the sweep says so once. It is the API rather than a
  scraper because `www.google.com/search` answers a plain HTTP client with a
  "turn on JavaScript" page carrying no result links, whatever user agent it is
  asked with, including the legacy `gbv=1` no-JavaScript parameter. The same
  holds for Baidu (百度安全验证, its security-verification page, with a browser
  user agent and Chinese `Accept-Language` alike), Ecosia, Startpage, Mojeek
  and the public searx instances, none of which publish a usable web search
  API either — which is why the mainstream backends are keyed APIs.
- `clanker reports status <path> <state> <note>` and a matching `status` action
  on the `reports` tool: `open`, `investigating`, `resolved`, `reopened` or
  `closed` on a bug report or investigation. It rewrites the record's `## Status`
  section and its `docs/reports/README.md` inventory line in one call.
  `resolved` requires a note naming the fix and what verified it.
- A bare `--` ends flag parsing on every command; everything after it is a
  positional. Markdown content routinely begins with `-`, which previously made
  `clanker reports append <path> "- new evidence"` a parse error rather than an
  append.
- `rfc create` reports the research notes it could have linked, as
  `research_available`, when it was given no `research` path.
- `agent.sandbox_follow_symlinks` (default `false`): allow a component of an
  already-granted sandbox path to be a symlink. Following a link out of the
  sandbox root is a known security risk, so it stays off unless the operator
  asks for it, and it never widens which prefixes a tool is granted. Without
  it, a checkout whose `state/` is a symlink into external storage had every
  guest read and write under `state/` refused — `clanker schedule` failed and
  run graphs were never persisted. See
  [ADR 0017](docs/adrs/0017-sandbox-symlink-traversal-is-opt-in.md).
- `clanker rfc [list|search|open|checklist|create|append|update|recommend|status]`:
  the requests for comment under `docs/rfcs/` from a terminal, over the same
  sandboxed `rfc` tool the agent calls. `list` reads each status from the
  document rather than the index and prints the next free number; `search`
  covers the RFCs and the ADRs together, so a decision already recorded
  surfaces before it is re-litigated; `recommend` takes a confidence from 0
  to 10. Previously the store was reachable only through the agent.
- `symbolic_regression` compute tool: search a closed-form expression that
  fits numeric data and return a Pareto front of `{expr, complexity, mse}`.
  For discovering a formula. `calculator` still evaluates a known one.
- Mesh web UI plugin (`ui/plugins/mesh/`): identity (id, listen, admission),
  copyable listen address, join, leave, members, and pending admit/deny.
  On by default. Fleet's map shows listen/admission, a pending-join
  banner that opens Mesh, and a Manage mesh control. Membership and
  pending JOINs publish `t:mesh` on `GET /api/events`.
- `zig build e2e` covers two-process loopback join/leave, prompt
  admit and deny, the CLI when serve is down or mesh is off, plus
  operator journeys `add-goal` (persist without running) and
  `schedule add` then list.
- `ck_fs_write_if` creates missing parent directories before the
  compare-and-swap lock, so `clanker schedule add` works in a fresh
  checkout that has no `state/` yet.
- `clanker mesh` talks to local serve over loopback HTTP: `status`,
  `join <host:port>`, `leave [<peer-id>]`, `pending`, `admit <id>`,
  `deny <id>`. `--webui-port` selects which serve when several run on
  one host. Serve grows matching `/api/mesh/leave` and
  `/api/mesh/pending`. The CLI never opens a mesh socket.
  `mesh.admission = "prompt"` is accepted: unknown JOINs wait for
  `admit`/`deny` or time out. Reference, config, PRD 0011, and the
  roadmap describe the shipped control plane.
- Tool-result spill: when the request pruner omits a tool middle, the
  original is stored under `state/spills/<session>/` and the request
  carries `[spill id=........]`. The `spill` guest reads it back. The
  saved transcript is unchanged.
- `session_search` guest, `clanker session search <query>`, and REPL
  `/search`. Linear scan of saved conversations (min 3 characters).
- Background `jobs` guest (`start`/`list`/`wait`/`kill`) plus
  `subagent {"background":true}` so a long child does not park the
  parent turn.
- `run_plan`: Code Mode v1, a bounded list of existing tool calls in
  one turn (max 12, cannot nest run_plan/chain).
- Human feedback sidecar (`state/feedback.jsonl`, `POST /api/feedback`,
  Up/Down on a turn). Never injected into the model.
- Composer `@file` mentions attach workspace paths as chips
  (`[File: path]` on submit).
- Desktop notification when a turn finishes and the tab is hidden.
- Checkpoint rewind: a `git stash create` snapshot before a mutating
  tool, listed/restored by the `rewind` guest.

- `GET /api/sessions` relays to the `sessions` guest (`format=json`).
  The picker and the agent catalog share one 4 KiB header walk
  (`sessions_logic.zig`). Mutations and a full transcript stay native.

- The OpenAI/Anthropic proxy reads route/protocol policy from each
  provider's vtable (`Provider.proxy`) instead of switching on
  `provider.kind`. Vertex quota project is `auth.Spec.quota_from_project`.

- A `schedule` guest lists and edits recurring agent runs
  (`state/schedule.json`). `GET /api/schedule` and
  `POST /api/schedule/<id>` relay to it, so the Schedule view and the
  agent catalog share one store. Cron arithmetic lives in
  `schedule_cron.zig` (host-tested) and is the same dialect
  `clanker schedule run-due` uses. Firing stays native.

- A `skills` guest lists, shows, searches, and enables/disables the
  markdown files under `agent.skills_dir`. `GET /api/skills` and
  `POST /api/skills` relay to it. Optional YAML frontmatter
  (`title`, `description`, `enabled`) plus `state/skills.json` is the
  enable/disable store. The system prompt inlines title and description
  only; the `skills` tool reads a full body. Discovery filters live in
  `skills_logic.zig`.

- The Health view subscribes to a `metrics` live-bus topic instead of
  polling `GET /api/metrics` on a timer. The endpoint still answers a
  snapshot (and Refresh still uses it). Snapshots are published at most
  once per second.

- Web UI plugins can POST, subscribe to the live bus, open the page's
  dialogs, read the current workspace, use the page icons, and store
  namespaced `localStorage` through `pluginApi()`. `plugin.json` now
  declares a `capabilities` list against that surface.

- `chat_dm` is the catalog tool for talking to another clanker instance
  (`{"to":"<name>","text":"..."}`). It is another descriptor over
  `chat.wasm` (same `ck_chat` send as `chat_send` with `to`), so the
  message lands in the canonical `dm:<you>|<to>` room and fans out like
  any other chat. The `peers` tool's `notify` action stays the machine
  notification ledger (`POST /api/notify` → `state/notifications.jsonl`);
  its description no longer teaches that path as "post a message".

- `clanker reports` puts the operational reports and runbooks on the CLI:
  `list` (the default) prints the whole index with each record's status and
  path, `search <query>` runs one literal search across `docs/reports/` and
  `docs/runbooks/` with `--kind` to narrow it to one store, `open <path>`
  prints a record, and `create`, `append` and `update` write one. It calls the
  same sandboxed `reports` tool the agent uses, so there is one store, one
  inventory and one set of compare-and-swap writes rather than a second
  implementation beside them — a refused write exits 1 and says which record to
  reopen. Until now the records were reachable only from inside an agent run.

- Two tools for the work that precedes a decision, independent of each other.
  `research` plans a search (the angles a single query misses: alternatives,
  failure reports, production experience, standards, and the out-of-the-box
  candidates nobody advertises), sweeps web search, GitHub repositories,
  Hacker News, and arXiv in one deduplicated call, and keeps what survives as
  a note under `docs/research/`. `rfc` opens a numbered request for comment
  under `docs/rfcs/`: options with short, medium, and long term implications,
  a recommendation whose confidence is a bounded 0–10 score, open questions,
  next steps, references, and an appendix. Both render a committed template
  (`docs/research/TEMPLATE.md`, `docs/rfcs/TEMPLATE.md`), keep their index
  current, and write compare-and-swap. `rfc create` optionally links a
  research note and lifts its option headings in as stubs marked unverified;
  nothing else couples the two, and neither is required for the other.
  Hosts named in `web.allow` extend the research sweep as they already do
  `fetch_web` and `web_search`.

- The REPL mascot renders as a SIXEL raster on terminals that support SIXEL
  but not kitty graphics, at the same cell footprint and in every existing
  mode, size, facing and speed. The renderer is chosen automatically from the
  terminal's own capability answer — kitty graphics, then SIXEL, then unicode
  half-blocks — never from `$TERM` or a terminal name, and a SIXEL failure
  falls back to half-blocks for the rest of the session. Requires
  `patches/vaxis-sixel-graphics.patch`; an unpatched build keeps the previous
  two renderers.

- MCP integrations are configurable: `[mcp_servers.<name>]` stanzas
  (stdio: command/args/env/cwd; http: url/headers; timeout) parse and
  validate at load, System -> MCP servers in the web UI adds, edits,
  and removes them through the validated config pipeline (secret env
  and header values never round-trip to the page), and the `mcp` skill
  teaches the agent to manage them by editing `config.local.toml`. The
  client bridge that actually connects is PRD 0032 and stays behind
  `modules.mcp_client`. `POST /api/config/table/remove` deletes any
  table from `config.local.toml` with the same refuse-or-write
  validation as every other config write.

- Hitting the iteration budget lands the run instead of erroring it: a
  wrap-up warning is injected three iterations out, and the final
  iteration goes to the model with tools disabled so it must answer in
  text — the result, or a handoff summary of what was done and what
  remains. A goal loop then continues on its next turn with a fresh
  budget rather than dying as `MaxIterationsExceeded` (which stays only
  as a backstop).
- Ad-hoc web UI addons from chat. Ask for a view ("build me a music
  player") and the `webui_addon` tool writes `ui/plugins/<name>/` and
  can enable it. System → Web UI plugins is the on/off switch. A
  shipped Music addon plays local files or URLs, with a dock that stays
  up while the addon is on. `registerView` now has an optional `boot`
  hook for that kind of persistent chrome.
- The Office whiteboard shows goal work at a glance: each line carries
  an IEC status lamp (green working — breathing while a clanker is on
  it, amber in review, red blocked), working goals lead the board with
  a live count, and review/blocked goals appear greyed instead of
  vanishing. Reduced motion stills the breath.
- Config hot reload: `clanker serve` watches `config.toml` /
  `config.local.toml`. A change that loads cleanly restarts the server
  into it (the same idle-aware exec a binary rebuild uses); a broken
  edit logs a warning and the server keeps running on its last known
  good config. `GET /api/config/status` reports the last verdict.
- The System view gains a raw config editor with TOML syntax
  highlighting for both files. Saving validates first via
  `POST /api/config/raw`: a config that does not load is refused with
  the reason and nothing is written, so a save can never take the
  server from good to broken.
- The Models edit panel gains a TOML mode (the OpenShift-console
  YAML-tab pattern): the same model, editable as its raw
  `[models."..."]` table with highlighting. `POST /api/config/table/set`
  splices the block into `config.local.toml` and validates the whole
  candidate before writing, through the same refuse-or-write pipeline
  as the raw editor.
- Workspaces are first-class: create any number of them, each a folder on
  disk with its own chat history. The rail picker switches folder and
  conversation list; New chat and `/api/run` inherit the current workspace;
  the files browser and the agent sandbox root at that folder. Registry is
  `state/workspaces.json`. The serve cwd remains the default workspace.
- `reasoning_format` on a provider or model overrides how reasoning is
  read out of a response: `auto` (the kind's native field), `think_tag`
  (pull a leading `<think>...</think>` out of the content — the local
  vLLM DeepSeek shape, vs the API's `reasoning_content` field), or
  `none` (discard). An unclosed tag leaves the content untouched.
- A model entry can override its endpoint: `base_url` and `path` on a
  `[models."..."]` table point that one model at a different host or
  route (a local vLLM beside the hosted API on the same provider entry).
  URL only; auth still comes from the provider.
- `tool_schema` and `thinking_schema` on a provider or model override the
  wire encoding for endpoints that deviate from the flat OpenAI shape:
  tools can be the standard array or omitted entirely (`"none"`), and the
  reasoning knob can go out as `reasoning_effort` (default), the
  OpenRouter `"reasoning": {"effort": ...}` nest, the GLM
  `"thinking": {"type": "enabled"}` toggle, or nothing. A model's setting
  wins over its provider's.
- A `[models."<provider>/<name>"]` entry can set `id` to the wire SKU so
  the table key is a local alias. Two names can share one SKU with
  different temperature (or other) settings:
  `grok4.6-coding` and `grok4.6-general` both `id = "grok-4.6"`.
- Omitted `context_window`, `max_tokens`, cost, display, and capabilities
  are filled from the models.dev snapshot at load. A written value always
  wins. Load does not download the snapshot.
- `rpm` on a `[providers.*]` or `[models."..."]` table is a self-imposed
  requests-per-minute cap. Clanker waits before sending so it does not
  exceed the window. A model cap and a provider cap both apply when set.
- `zig build proxy` builds `clanker-proxy`, the OpenAI/Anthropic
  compatibility proxy as a standalone binary: same `config.toml` /
  `config.local.toml`, `/v1` at the root, `[serve] proxy_token_env`
  auth, `--host` / `--port` flags with `CLANKER_HOST` /
  `CLANKER_PROXY_PORT` fallbacks (default 127.0.0.1:17922). No web UI,
  agent, TUI, or tool host is compiled in.
- Vertex (`vertex` and `vertex_anthropic`) accepts Application Default
  Credentials from `gcloud auth application-default login` or
  `GOOGLE_APPLICATION_CREDENTIALS`, in addition to a service-account JSON
  or a pasted access token. The refresh token is exchanged in-process;
  there is still no gcloud subprocess. User ADC sends
  `x-goog-user-project` from the provider's `project`.
- A run-metrics line under the composer, DeepSeek-harness style: turns,
  steps, LLM time vs tool-call time, average time-to-first-token,
  completion tok/s, cache hit rate, and input/output token counts. The
  strip ticks every animation frame while a turn is running (wall clock,
  steps, live tokens from mid-run `usage` events plus a chars/4 estimate
  until the next official snapshot) and accumulates across turns until
  New chat, a session switch, or reload. The vaxis REPL paints the same
  strip on its last row, under the composer, and redraws it on the
  stream tick (~33ms). TTFT is also measured server-side
  (`types.ChatResponse.ttft_ms`, streaming only) and folded into
  `RunStats` when that event arrives.
- The Models view can add, edit, and remove a configured model, not only
  save a catalog snippet: `POST /api/config/model/set` table-replaces a
  full field set (temperature, cost overrides, capabilities, etc.) into
  `config.local.toml`, and `POST /api/config/model/remove` deletes a
  model's table there. Both are surgical `config.local.toml` edits, same
  as the existing catalog-save path; a model only declared in the shared
  `config.toml` cannot be removed from the page. A catalog entry that
  supports a temperature parameter (models.dev only signals the
  capability, not a value) now fills in clanker's own chat default
  (0.7) instead of leaving the field for the provider's own default.
- `clanker add-goal` and `/add-goal` save a structured goal without starting
  work. The Goals board uses the same `add_goal` writer and tells the operator
  that a saved goal has not started.
- Persistent Python eval kernel (PRD 0016): a session-scoped `python3`
  supervisor keeps `__main__` across cells. `reset: true` restarts it;
  session end SIGTERMs via the shared subprocess registry. Still off
  unless `kernel.enabled = true`.
- DAP debug tool (PRD 0017): `debug` guest + `ck_debug` + `[debug]`
  adapters. Off unless `debug.enabled = true`. Host tests speak DAP
  to a stdio fake adapter (launch, breakpoints, continue, stack,
  variables, evaluate, disconnect).
- The `kernel` tool's Python path also has a WASI one-shot sandbox
  (`./scripts/setup-python-wasi.sh`) that is not the persist path.
- Fleet Mesh map: each clanker is a lamp on `/#fleet`. Wires appear
  after a talk; a live talk sends a directed glow along the wire.
  `GET /api/mesh/map` feeds it (even when `modules.mesh` is off).
- Web UI live bus: `GET /api/events` (SSE). Chat, mesh talk, and run
  working push to the page. HTTP `/api/*` stays the command API; polls
  are the fallback when the stream is down.
- Mesh chat pipe: `fanOut` writes a `CHAT` frame on a live mesh link
  when `modules.mesh` is on and the peer is connected, else HTTP. Serve
  listens when the module is on. `POST /api/mesh/join` dials.

### Changed

- `/webui/themes/*` and `/webui/commands/*` answers carry `ETag` plus
  `Cache-Control: no-cache`, so an unchanged theme or command catalog costs a
  bodyless 304 instead of its full bytes on every visit. The responses had no
  validator and no lifetime at all, which browsers fill with heuristics, and
  every reload re-downloaded and re-gzipped the same body. Same contract the
  plugin assets already had.

- `plugin.json` capabilities can name the whole `pluginApi()` surface. The
  known-name list stopped at 13 names while the page's API kept growing, so a
  view that formats bytes, switches views, or opens another conversation could
  not declare what it used; nine of the ten shipped plugins shipped with
  declarations that understated their own calls. The new names are
  `foldFind`, `boardTimeline`, `el`, `status`, `fmt`, `showView`, `van`,
  `preact`, `html`, and `signals`. The field is still a declaration, not a
  grant.

- `-Dtest-filter` now reaches `zig build e2e` as well as `zig build test`.
  The e2e step set no filters, so the flag was accepted and silently ignored
  and the only way to re-run one journey was the whole suite; the pty resize
  journey alone floods 4000 resizes.

- A panic writes one structured `[ERROR] ts_ms=… request_id=… panic: …`
  line before the usual trace. Zig's default panic output has no level, no
  timestamp and no correlation id, and spans many lines, so a `clanker
  serve` crash was unparseable by the collector that would raise the alert.
  The request id is threadlocal, so a panic on a connection thread names
  the request that caused it. The line is written without `log_mutex`
  (`log.logPanic`): a panic can land on a thread already holding it, and
  deadlocking there would turn a crash into a hang.

- `clanker gate` runs a `sandbox-abi` gate: every `pub fn ck…` in
  `src/sandbox/host.zig` must be registered with the zwasm linker in
  `src/sandbox/runtime.zig`. An unregistered host function is not a
  capability waiting to be granted, it is unreachable: no guest can import
  it, no descriptor can name it, and nothing compiles it, so it rots against
  zwasm API changes while still reading like a live part of the ABI.
  `zig build` stays green either way, which is why this is a gate.

- `gauntlet` tool: cycles through review prompts from two sources —
  this project's own `docs/prompts/*-review.md`, and a local mirror of
  github.com/maci0/gauntlet's `prompts/*-review.md` — entirely
  inside clanker, replacing that repo's `review-loop.py` as the driver.
  `{"action":"sync"}` mirrors the external repo; `{"action":"list"}`
  returns the merged, deduplicated rotation; `{"action":"next"}` advances
  `state/gauntlet_state.json` and returns the next prompt's text (a
  project-specific review always wins the resolve over a same-named
  generic one); `{"action":"current"}` reads the same without advancing.
  The tool only picks; running the returned prompt is a plain `clanker
  run`, and repetition comes from `clanker schedule`, not a loop inside
  the tool.

- `agency_sync` tool: mirrors persona files from
  github.com/msitarzewski/agency-agents into `agency/<division>/<file>.md`
  (verbatim) plus a catalog at `agency/index.json` (division, path, name,
  description per persona). These are not clanker skills and nothing here
  is ever injected into a system prompt — the corpus is ~150 personas
  across 17 divisions, and always-loading that would bloat every turn.
  `{}` syncs every division; `{"division": "..."}` scopes to one and
  merges into the existing catalog rather than replacing it.

- The web UI's theme picker is keyboard-operable and shows each palette's
  colour. ArrowUp/ArrowDown walk the option list and wrap at both ends (the
  modulo walk `core/modelpicker.js` already used), closing the picker hands
  focus back to the theme toggle instead of dropping it to `<body>`, and every
  row carries a dot filled with that theme's `--bg` (`system` keeps an empty
  ring, so labels stay aligned). Enter and Space activate a row through the
  option's own `<button>`, not a hand-rolled key handler.

- Tool descriptors may declare `prompt_guidance`: binding usage rules the
  harness injects into the system prompt's new `## Tool guidance` section
  (ahead of the catalog, for every enabled non-internal tool that declares
  one) and echoes as `guidance` in the `load_tools` reply, so the rules are
  read again at the moment the tool is loaded. The `rfc` tool is the first
  user: its guidance states that a claim is verified only by opening the
  original source it cites — a `docs/research/` note is a summary, not a
  source — after a live run interpreted "check against its own source" as
  re-reading the note. The rfc tool's own create/seed messages were
  tightened the same way.

- `POST /api/plugins/config` now relays to the `plugins` guest instead of
  writing `state/plugin_config.json` itself. The guest already read every
  descriptor and that file to answer `GET /api/plugins`, so the native writer
  was a second opinion about which keys `config_editable` opens; a refusal is
  now the guest's, and the merge is host-tested in
  `tools/zig/plugin_config_logic.zig`. The `plugins` tool takes
  `{"name":…,"config":{…}}`, so an agent can change a plugin's settings too,
  not just the web UI.

- `clanker doctor`'s header line now carries the clanker version and target
  platform (`clanker doctor 0.x.y (linux/x86_64)`), so its output is usable as
  a bug-report attachment without asking for those separately, and its
  manifests check FAILs when zero tools are registered instead of reporting
  OK with a count of 0 — an empty registry means the tool build or manifest
  directory is broken, not healthy.

- Catalog specs are applied from the models.dev snapshot without parsing the
  matched provider. `Config.load` used to build a `std.json.Value` tree of the
  whole provider member -- for an aggregator that is hundreds of models and the
  bulk of the 4 MB snapshot -- to read the specs of the two or three models a
  config actually names; only the named models' spans reach `std.json` now.
  Every config-loading command pays this on startup.

- A REPL turn no longer copies the whole system prompt into the run arena when
  the prompt has not changed. `refreshSystemPrompt` runs once per turn and
  built the prompt (plus every skill file, the learnings file and the workflow
  catalog it reads) straight into the arena that lives for the session, so a
  long conversation accumulated one full copy of all of it per turn even though
  the text was almost always identical. It builds in scratch and copies only on
  a real change.

- Image attachments no longer keep their raw bytes for the rest of the REPL
  session: only the base64 the request carries is retained, instead of that
  plus a second full copy of every attachment (up to 4 MiB apiece).

- `clanker --dump-config` prints the merged config as JSON. It printed Zig's
  struct-literal debug form, in which a string is a list of byte integers, a
  provider map is its internal `.bytes = u8@7fdfe1466150` buffer pointer, and
  the whole config is one unbroken line: neither readable by a person nor
  parsable by a script, and host addresses on stdout at that. The dump now
  pipes into `jq`, omits the `*_present`/`*_fields` parse bookkeeping that is
  not configuration, and holds no credentials (only the `api_key_env` name a
  provider reads its key from).

- `clanker research --help` and `clanker rfc --help` name `append` and
  `update` in their usage line. Both accepted the subcommands and documented
  them in the help body, but the usage line kept naming the older, shorter
  set, so the one place an operator sees the whole surface disagreed with the
  parser. The five record stores now declare their subcommand list once, and
  a test pins each usage line to it. A usage line too long for 80 columns
  (`rfc` accepts nine subcommands) wraps rather than being trimmed back.

- `bugreport` truncates an over-length title instead of letting it through whole. The `[BUG] ` prefix was budgeted as five bytes rather than six, so a title long enough to need trimming produced a formatted line one byte over the 600-byte buffer, and the fallback on that failure was the untruncated title. Titles now trim to fit the prefix, and shorter ones are unchanged.

- `clanker <command> --help` names the record-store subcommands the parser
  actually accepts. `adr` and `prd` omitted `append` and `update` from their
  usage line, and `research` omitted `create`, while each command's own error
  message listed them, so the usage line was the narrower of two disagreeing
  lists. `clanker session --help` and the bare-`clanker session` usage error
  now name `search <query>` beside `export <id>`: `session` resolves to the
  export help, so the other half of the command was reachable only from the
  top-level list.

- The web UI's chat model picker and fallback-provider select only offer
  providers this serve process can actually call, judged by the same gate the
  TUI `/model` picker applies (`providers.unusableReason`: the offline
  credential check plus a TCP probe for explicit loopback endpoints). Each
  row of `GET /api/providers` now carries `usable` and, when false, `reason`;
  the row itself stays in the payload, so the Models view still lists a
  configured-but-unkeyed provider as inventory, dimmed and named "not
  callable" with the server's reason. A stale `localStorage` selection
  naming a now-uncallable provider/model falls back to the configured
  default instead of staying selected. `POST /api/run` refuses (400, with
  the reason) a request that explicitly names a provider the process cannot
  call, rather than starting a run the fallback chain would serve under a
  different name.

- A recorded run's graph names the provider that actually served it. The
  provider was stamped at run start and never rewritten when the fallback
  chain switched providers mid-run, so a run served entirely by a fallback
  finished looking like the requested provider while `state/token_stats.jsonl`
  named the real one. The `/api/run` reply (and the stream's `done` event)
  also carry `served_by`, and a streaming run that switched providers says so
  in a status line.

- Every `clanker` invocation no longer forks `zig env` at startup. The Zig standard-library path it resolves is read by exactly two cold paths (the `zig_std` tool, and the improve engine's std-symbol help for a patch that failed to compile), so `sandbox/host.zig` resolves it on first use and caches it in a static buffer instead. `--help`, `mcp`, `acp` and every CLI verb were each paying a fork+exec of the compiler for a path they never read. `clanker sessions` drops from 10.1 ms to 7.9 ms and `clanker stats` from 12.0 ms to 9.5 ms (ReleaseFast, hyperfine, 30 runs), with system time roughly halved.

- Completed background jobs (`ck_job`, so `jobs` start-and-forget execs and background subagents) are dropped once 64 finished ones are retained. The two tables were process-global and never trimmed, so a long-lived `clanker serve` held every background subagent's task and result text for the life of the process, and every `wait`/`kill`/`list` scanned the whole accumulation. `list` and `wait` still answer for anything running and for the newest 64 completed jobs; older completed ids now read as not-found. A job a `wait` is currently holding is never reaped out from under it.

- Every `clanker` invocation loaded its configuration twice. The startup dotenv probe wants one flag, `[modules] dotenv`, but `Config.loadQuiet` ran the same load as the command behind it, including `applyCatalogSpecs`: a 3.8 MB read of `state/models-dev.json` and a byte walk of the whole thing to find the spans of configured providers. The catalog fills nothing outside `[models]`, so the probe skips it now and the snapshot is read and walked once per process instead of twice. `clanker sessions` drops from 66.9 ms to 45.9 ms (Debug build, hyperfine, 20 runs).

- `findProviderSpan` no longer re-derives each catalog member's `api` URL and `env` array on every call. It is called once per configured provider, and each call sub-scanned every member of the snapshot for those two fields and re-parsed each `env` array, so a config naming providers models.dev does not know by id walked the snapshot once per provider. `models_dev.indexProviders` extracts them once for the whole provider loop; the match rule and its answer are unchanged.

- The web UI's Runs view — the recorded-run picker, its execution graph, the node detail panel and the A/B run diff — loads on first open, not on every page load. It was ~64 KB raw inline in `app.js`, so a visit that only used Chat downloaded and parsed the whole graph renderer to never draw one; it is `ui/app/features/runs.js` now, dynamically imported by the `runs` view loader with the same retryable-rejection rule as every other feature view. `lib/runs-list.js` goes with it, since nothing outside that view read it. Eager JS on a chat-only visit drops from 147.7 KB to 128.2 KB gzipped (`app.js` itself from 291.3 KB to 229.9 KB raw) and one request disappears; opening Runs costs the same two lazy hops it already cost for `lib/graph.js`.

- The web UI's System view loads its config editor and MCP server list on first open, not on every page load. Both were top-level IIFEs at the bottom of `app.js` that bound *and* called `load()` at startup, so a visit that only used Chat downloaded 12.5 KB of raw JS it never ran and paid for a `GET /api/config/raw` and a `GET /api/mcp/servers` it never read. They are `ui/app/features/system.js` now, dynamically imported by the `system` view loader with the same retryable-rejection rule as every other feature view. Eager JS on a chat-only visit drops from 149.0 KB to 146.2 KB gzipped and two boot-time API round trips disappear.

- Web UI plugins load their code when their tab is first opened, not on every page load. An enabled addon's tab, title and group come from its `plugin.json` (already answered by `/api/webui/plugins`), so the page can offer it without downloading a byte of it; `app.js` and `app.css` arrive on first open, the same deferral the built-in feature views already had. Across the nine shipped addons that is 53.3 KB gzipped and 16 requests off every visit, chat-only ones included. An addon that does work outside its own view sets `"eager": true` in its `plugin.json` and keeps loading at startup; the music dock is the shipped case. A deferred script that fails to arrive leaves its tab in place showing the failure with a Retry, rather than an empty panel.

- `GET /api/workspaces` counts a workspace's chats in one pass over the session listing instead of one pass per workspace. It re-scanned every session for each registered workspace, then again for each label-only orphan, with a linear `seen` list on top, so a store that only grows made the handler quadratic. The rows and their order are unchanged.

- `GET /api/catalog` releases the models.dev snapshot lock before it answers. The lock guards the cached 3.8 MB body and the parsed tree, but it was held by `defer` across gzip and the socket write as well, so one slow reader serialized every other catalog search in the process for the length of its own transfer. It now covers the parse and the search only; the response body is already copied out of the tree by then.

- `--profile <name>` reads its `[models."<provider>/<model>"]` table against
  the merged config, like `config.local.toml` already did. The profile was
  loaded in the mode that distributes models against the *file's own*
  providers, so a profile adding a model to a provider only `config.toml`
  declares was rejected with `ModelUnknownProvider` and the only way to add
  one was to repeat the whole `[providers.<name>]` stanza. A profile that
  names `default_provider` is now also credited as its source by
  `clanker providers check`.

- `ck_harness_config` no longer hands a guest the values inside
  `[mcp_servers.<name>]`'s `env` and `headers`. Those two are the one part of
  the config schema that carries a credential inline (`GITHUB_TOKEN=...`,
  `Authorization: Bearer ...`), and the full access level (the `config` tool)
  serialized them verbatim into guest memory and from there into the model
  transcript. Names are kept, values read `<redacted>`; `api_key_env` and
  `service_account_file` were already excluded from every level.

- Tool descriptors are loaded once per process instead of once per call: `toolJson` (every CLI tool invocation and every HTTP API route under `clanker serve`) re-read and re-parsed all 118 `*.tool.json` manifests, ~180 KB of JSON and ~260 `openat` per request. A cache validated by a stat sweep serves them instead, so an added, removed, edited, or toggled plugin is still picked up without a restart.

- The web UI's tools catalogue (`ui/app/core/tools.js`) and run-graph layout
  (`ui/app/lib/graph.js`) now load on first use instead of on every visit.
  Neither is reachable from Chat: the first only renders the Tools and
  Prompts views, the second only ever runs through `drawRun`. They were
  eager `<script type="module">` tags and static imports of `app.js`, so a
  visit that checked a streamed answer and left still downloaded and parsed
  both. What a chat-only visit fetches drops from 153.7 KB gzipped over 31
  requests to 143.3 KB over 29, measured by `ui/app/weight-budget.test.mjs`,
  which is also the budget that keeps it there. A failed chunk shows the
  view's Try again rather than an empty panel, and the run graph says
  "Could not load the run graph." in place of drawing nothing.
- `clanker rfc search` no longer answers with hits from `docs/rfcs/README.md`
  and `docs/rfcs/TEMPLATE.md`. The inventory lists every RFC by title, so a
  real match came back with an index line stapled to it; `adr search` and
  `prd search` already dropped those and the three now share one filter.
- The web UI's corner radii and type sizes now all come from the design
  tokens `app.css` declares, so the Control Cabinet's machined edges hold
  across every view. The chat composer (24px) and your own chat bubbles
  (18px) were rounded like a generic messenger, and the Kanban board was a
  12px/8px island with its own look; all three now use the 2/3/4px plate
  radii the rest of the panel uses. Font sizes collapse onto the step scale,
  which gains a `--step--2` (10px) rung for the dense badge and graph-node
  readouts that previously used off-scale 9px and 10px literals. Touch
  fields keep their 16px, which is an iOS zoom guard rather than a
  typographic choice.
- The Kanban card cover and label colours are now tokens in the same
  vocabulary as the rest of the cabinet. They were a borrowed web palette
  spelled out as raw hex in four separate rule blocks, which had already
  drifted apart: cover green was `#0a7a2e` while label green was `#22a24a`,
  two greens for one card colour. Each hue is now a single `--card-*` token
  drawn from RAL Classic enamels (signal red, traffic blue, signal violet)
  beside the RAL panel greys, with a paired ink token chosen by measured
  contrast rather than per rule. The hues stay theme-constant, so a card's
  colour still means the same thing in either theme, and every label pair
  clears 5.5:1 (the palette it replaced bottomed out at 5.48:1).
- A dragged Kanban card lifts straight off the backplane instead of tilting
  3° and scaling up behind a hand-rolled shadow, and the card's hover
  overlays (quick actions, quick-edit, member avatars) throw the declared
  `--lift` rather than four separately invented ones.
- `clanker serve` honors HTTP keep-alive on `GET /api/*` responses, the way
  it already did for the web UI's assets. Every JSON fetch the page makes
  (status, sessions, board, mesh map) used to close the connection and pay a
  fresh TCP handshake on the next one; POSTs still close (the `/api/run`
  stream ends by close), and `GET /api/events` still holds its own SSE
  connection.
- The web UI's Fleet mesh poll now stops when the view is left and re-arms
  when it is reopened, matching the Rooms and Arena polls; the Mesh and
  Office plugins' polls idle while their view is hidden instead of fetching
  every few seconds for the life of the tab.

- `clanker adr list` and `clanker rfc list` read only each record's header
  instead of the whole document. Both listings show a title and a status,
  which live in the first few lines, but each row cost a whole-file read into
  the guest's shared 1 MiB host arena plus a copy in the guest arena, so the
  cost grew with how long the records happened to be and a store of long
  records ran the arena out and dropped its later rows. The read is now capped
  at 4 KiB per record (`doc_scaffold.header_read_bytes`, what `clanker prd
  list` already used), which bounds a listing at the row cap regardless of
  document size: on this repository's `docs/rfcs/` that is 272 KB of reads
  down to 74 KB.

- Every command that loads config starts about 280 ms faster. `Config.load`
  filled unset model specs by parsing the whole ~4 MB `state/models-dev.json`
  snapshot into a `std.json.Value` tree, on every invocation, for the few
  kilobytes of it a configured provider reads. The snapshot is now split into
  raw top-level spans in one byte pass and only the spans matching a
  configured provider are parsed. Measured on `clanker phonebook`: 357 ms ->
  78 ms; `clanker stats` 365 ms -> 85 ms. Specs, and the name/api/host/env
  matching order that picks a catalog provider, are unchanged.
- `ck_fs_grep` skips a file's line loop when the pattern appears nowhere in
  its bytes, instead of paying a substring search per line to discover that.
  Most files in a project-root walk hold no hit at all.

- `clanker tools list` runs about twice as fast (842 ms -> 421 ms on the
  in-tree 118 manifests). The `tools` guest asked `manifest_scan` for
  `description`, `internal`, `category` and `transform` one key at a time,
  and the last three sit after `input_schema`, so each call walked the whole
  schema tree again. `manifest_scan.topLevelValues` answers all four in one
  pass and stops as soon as the last one is filled. The listing is unchanged.
- Syncing a knowledge collection from a folder
  (`POST /api/knowledge/<id>/sync`) loads the tool registry and compiles the
  `knowledge` guest once for the whole request instead of once per call. It
  made up to two calls per file for up to 200 files plus one per pruned
  document, and each of those re-read and re-parsed every `*.tool.json`
  descriptor (~500 KB) and recompiled the guest.

- `GET /webui/plugins/<name>/app.js|app.css` now sends an `ETag` and
  `Cache-Control: no-cache` instead of `no-store`. The bytes are still read
  from disk on every request, so an edited plugin is picked up as immediately
  as before, but an unchanged one is answered with a `304 Not Modified`
  instead of its whole body. Every page load used to re-download and
  re-gzip each enabled plugin's assets in full (~200 KB across the shipped
  set of ten).

- `clanker serve` compiles the `webui` WASM guest once per process instead of
  once per asset path. Every static asset used to load the whole tool registry
  (~96 `*.tool.json` parses), read the ~1 MiB guest off disk and compile it
  again; with 41 asset paths plus the index page, a first visit paid that ~42
  times over as the browser followed `app.js`'s dynamic imports. Rendered
  bodies were already cached, so a warm server is unaffected.
- `clanker stats` and `GET /api/stats` fold `state/token_stats.jsonl` line by
  line instead of materializing every record first. The log is capped at
  32 MiB (~150k records) and the answer is a handful of rows, so the
  intermediate array and its per-record group key were tens of megabytes of
  arena held for the length of the request.
- The improve loop's prompt blocks (`recentSummary`, `recentSummaries`,
  `recentlyTouched`) parse only the tail of `state/improvements.jsonl` they
  read. They went through a whole-file parse (16 MiB cap) into the run arena,
  three times an iteration, and never freed a copy.

- Preset `tools_allow` / `tools_deny` patterns now match with the same glob
  the sandbox uses everywhere else (`src/util/glob.zig`). The preset filter
  carried its own approximation that honored only the first `*` and let the
  prefix and suffix overlap, so `a*b*c` matched nothing and `ab*bc` matched
  `abc`. Single-`*` patterns such as `kanban_*` are unaffected.

- `clanker adr search`, `clanker prd search`, `clanker rfc search` and
  `clanker research search` now cap each record at 50 printed matching
  lines and name how many they hid (`… N more matching line(s) in
  <path>`), the way `clanker reports search` already did. A record that
  matched a query in hundreds of places used to push every other hit
  below the fold in those four stores. The five stores' commands now
  share one renderer (`src/records/common.zig`) rather than five copies
  of it, along with the tool seam and the JSON field readers.

- The reply fold header in `clanker repl` is now hard to overlook: bold,
  underlined, and worded as the control it is — `▸ reply, N more lines
  (click to expand)` / `▾ reply (click to fold)`. It is the fold's only
  toggle and used to draw in the dim tool tint, vanishing into the tool
  lines around it; a bold-accent attempt was no better on themes whose
  accent sits near the body-text color, so the prominence now comes from
  the underline and the wording, which hold in every theme.
- Compare-and-swap locks moved out of the source tree. `ck_fs_write_if`
  now locks on `state/locks/<sha256-of-target-path>.lock` instead of a
  `<target>.ck_cas.lock` sidecar beside the file it guards (ADR 0031,
  from RFC 0006). A lock file is permanent by design — unlinking one
  that is held breaks mutual exclusion — so every record ever written
  through a record store left a zero-byte file next to it, and every
  improve worktree inherited a copy. Existing sidecars are inert and can
  be deleted; nothing creates them now.
- A compare-and-swap lock file carries a fixed-width holder record
  (`pid`, `acquired_ms`, `tool`, `target`), so a write that hangs names
  the run and the moment instead of being a zero-byte name. It records
  the last acquisition, not a live hold: whether a lock is held right
  now is answered by `flock -n state/locks/<name>.lock true`.
- `clanker janitor` sweeps compare-and-swap lock files whose recorded
  acquisition is more than 12 hours old. This is a retention window for
  the lock *file*, not a liveness timeout — an `flock` is released by
  the kernel when the holding descriptor closes, crash included, so a
  lock is never stale. A lock whose target recurs keeps re-acquiring and
  never ages out; only one for a target that will not be written again
  (a test tmp tree, an improve staging copy) does.
- `GET /api/stats` relays the `model_stats` guest. The CLI table stays
  native (`src/stats` cannot be imported from WASM).
- `GET /api/catalog` and `clanker providers catalog` share one search
  (`catalog.collectHits`).
- Web UI plugin assets honor `inherit_on`: an older
  `state/webui_plugins.json` that only listed files+music no longer
  404s Schedule, Search, or Compare.
- `GET /api/providers` relays the `providers` guest list. A live
  `/models` fill for a provider with no static models stays native.
- Advisor parse/summarize/inject is a host-tested helper
  (`advisor_logic`); the `advisor` guest runs the same review via
  `ck_llm`. The auto-thinking classifier has the same split:
  `thinking_logic` plus a `thinking` guest via `ck_llm`.
- The Schedule, Search, and Compare web views are disk plugins
  (`ui/plugins/schedule/`, `ui/plugins/search/`, `ui/plugins/compare/`),
  not part of `app.wasm`. They stay on after a pre-migration
  `state/webui_plugins.json` that only listed files+music.
- Web UI themes are data files under `themes/*.json`. Drop one in and
  `GET /webui/themes/catalog.json` lists it; the page applies the tokens
  instead of shipping a `:root[data-theme]` block per palette.
- Composer slash commands are `commands/slash.json`. Adding one is a
  data edit; the page loads `/webui/commands/slash.json`.

- Guests and web UI plugins can emit onto the serve live bus. A descriptor
  with `"live_publish": true` may call `ck_publish`; a view may call
  `api.emit(data)` (`POST /api/live`). Both land on the `plugin` topic
  as `{"t":"plugin","from":...,"data":...}` and cannot pick chat, run,
  or metrics.

- Fenced code in chat bubbles follows the active theme. The well used
  to stay GitHub-dark (`#0d1117`) while highlight tokens used the page
  palette, so light / Latte / Tokyo Night Day painted dark-on-dark.
  Each theme now sets `--code-bg` / `--code-fg`, and the inline-code
  pill no longer paints over a fenced `pre`.
- The web UI view formerly labelled Board is Kanban: rail tab, page
  heading, Tools category, and `#kanban` / `#kanban/<card>`. `#board`
  and `#goals` still open it.

- Opening the web UI starts a new conversation instead of replaying the
  last session. The old chats stay in the sidebar. A `#chat?session=`
  link still opens that conversation.

- User chat bubbles render the prompt as markdown (lists, bold, fences)
  instead of dumping the raw marks as a single pre-wrap text node. The
  source stays on the bubble so Edit, Copy and export are unchanged.
  Rooms messages sit under the name row, not beside it, so a heading or
  list is not crushed into the leftover width.

- Chat fills the main column instead of a 46rem stripe: header,
  transcript and composer share that width, and rendered markdown
  (lists, tables, code) is no longer re-capped at 70ch. Rooms uses the
  same markdown renderer as the agent transcript (`**bold**`, fences,
  lists) and the message log fills the pane instead of a leftover 24rem
  box.

- Tool categories are a closed vocabulary (`agent`, `chat`, `code`,
  `compute`, `harness`, `kanban`, `knowledge`, `media`, `transform`,
  `web`, `other`). The Tools view groups in that work-first order
  (Kanban for `kanban`) and no longer repeats the group name in the
  detail header. `knowledge` holds notes, memory, research, rfc,
  reports, and roadmap. `peers` sits with the harness (phonebook and
  machine notifications, not chat), `todo_*` with the agent (private
  run lists, not the board), `jobs` with the agent, `patch_apply` with
  code. `clanker plugins validate` warns on an unknown category and on
  a prefix in the wrong group (`chat_*` must be `chat`).
- Tool names: the multiplexed Kanban guest is `kanban` (was `board`);
  JSON pretty/validate is `json` (was `json_tool`); self-improve
  history is `improve_history` (was `history`, which collided with
  `clanker history` / `/history` for conversations). `/api/board`
  still calls the multiplexed guest. Zig helpers are one family:
  `zig_check`, `zig_std` (was `std_api`), `zig_test` (was `test_file`).
  Identifier generation is `ids` (was `id_gen`). Multi-op families are
  `noun_verb`: `web_fetch` (was `fetch_web`, pair with `web_search`),
  `goal_write` / `goal_add` / `goal_update` (were `write_goal` /
  `add_goal` / `update_goal`; CLI stays `write-goal` / `add-goal`),
  `skill_edit` (was `edit_skill`), `config` (was `config_view`).
  `note_write` / `note_forget` (were `write_note` / `forget_note`).
  `clanker plugins validate` also expects `goal_*`/`skill_*` in agent,
  `note_*` in knowledge, and `web_*` in web (`webui*` is harness).

- The REPL's `/research` now means what `clanker research` means: the
  research note store, same subcommands (`list`, `search`, `open`,
  `plan`, `sweep`, `create`, `append`, `update`, `status`), same
  rendering, folded into the transcript. The old `/research` was an
  unrelated web-preference toggle squatting on the name; that toggle is
  now `/websearch [on|off]`. Multi-word arguments take double quotes:
  `/research create embedded-kv "Embedded KV stores" "Which one fits?"`.

- The committed `config.toml` ships one default model per provider, not
  a catalog. Extra SKUs belong in `config.local.toml` or Discover.
- `clanker serve` greets a terminal with a startup card: robot badge,
  version, clickable Local URL, whether the network can reach it, the
  proxy mount when enabled, and how to stop. A piped stdout still gets
  the original bare `http://host:port/webui` line, so scripts that
  parsed it keep working; colors honor NO_COLOR.
- The models.dev catalog is a local snapshot (`state/models-dev.json`),
  not a 24-hour cache. Serve start and catalog search do not hit the
  network when that file exists. First use (or a missing file) downloads
  it once; `clanker providers refresh` and Refresh catalog on the Models
  view replace it. An older `state/cache/models-dev.json` is still read
  so an existing download is kept on upgrade.
- Discover and `providers catalog` only list models.dev providers
  clanker can run. Support is the catalog `npm` package plus a base URL,
  mapped in `src/llm/catalog.zig` to `openai_compat` (Bearer API key),
  `anthropic` (API key or OAuth by token shape), `vertex_anthropic`
  (GCP `oauth_refresh`), `gemini` (`x-goog-api-key`), or `azure_openai`
  (`api-key` plus a resource host). Vertex Gemini and Bedrock stay out.
  A missing `[providers.*]` table in a snippet is now filled from that
  mapping (kind, base_url, api_key_env) instead of a comment.
- `kind = "gemini"` talks to Google Gemini generateContent (AI Studio).
  `kind = "azure_openai"` talks to Azure OpenAI chat completions
  (deployment in the URL, optional `api_version`).
- `kind = "vertex"` is Google Vertex AI: Gemini generateContent by
  default, Anthropic `:rawPredict` when the model id is Claude. Same GCP
  project/location/ADC auth as `vertex_anthropic`, which stays the
  Anthropic-only kind.
- Web UI shell follows a session-first layout: conversations stay in the
  left rail, Watch and Set up fold away, and Chat is a header / transcript
  / docked-composer column. PatternFly page chrome and cabinet colors stay.
- Phone Chat header keeps More only so empty-state suggestions sit above
  the docked composer instead of under it. More holds the same Fork/Rename/
  Delete nodes and find-in-transcript on a phone.
- Operator web UI pages (Runs, Fleet, Models, Board, Rooms, and the rest)
  fill the main column instead of sitting in Chat's ~46rem centered
  measure. Chat keeps that reading width.
- Files view uses the full main column when no preview is open, and
  filename / crumb / sort controls are no longer painted as 40px accent
  pills by the host button rule.
- Muted text meets 4.5:1 contrast on every theme's raised surface: Latte,
  Frappé, and Tokyo Night Day each read under the WCAG AA floor on
  surface-2 and got a palette-native `--fg-muted` step.
- Touch targets grow to a 44px minimum on coarse-pointer (touch) devices;
  desktop keeps the 40px density.
- Vendored PatternFly CSS is subset to the twelve components the UI
  actually uses (1.8MB to 625KB); `scripts/subset-patternfly.py`
  regenerates it from a stock release file after an upgrade.
- The composer's Run and Stop controls are one circular icon spot, the
  send arrow / stop square convention of mainstream chat UIs. The
  keyboard-shortcut hint moved into the tooltip and accessible name, and
  the two buttons still hand focus to each other across a run.
- An empty conversation centers a greeting and the composer mid-screen
  with the suggestions underneath, the mainstream chat empty state; the
  first turn docks the composer back to the bottom. Turn actions (Copy
  answer, Run again, Edit & resend, Branch, Apply plan) already matched
  the convention and are unchanged.

### Removed

- The deprecated `clanker serve --port` flag. It was deprecated in
  [0.1.0] in favor of `--webui-port`; scripts and service files that pass
  `--port <n>` fail against this build. Migration: replace
  `--port <n>` with `--webui-port <n>`, which takes the same value
  ([serve].webui_port and CLANKER_WEBUI_PORT are unchanged).

### Fixed

- A `wait` on the first background subagent a process starts no longer hangs
  forever. The starter spawns the worker before it registers the job row, so
  a worker that finished first found no allocator recorded, its completion was
  dropped, and the row read `running` for the life of the process while
  `wait` spun on it at 100% of a core. The worker records the allocator itself
  before it can complete.
- `POST /api/mesh/join` answers `404` with the module's own message when the
  mesh is on in the config but its listener never came up (bind failed, no
  instance id), matching `POST /api/mesh/leave` and `POST /api/mesh/pending`,
  which already do; it used to fold that state into a `400` `join failed`, so
  a dead listener read as a client error instead of a module that is not
  answering.
- The "prompt cache likely cold (ttl 300s)" warning no longer fires on
  local `openai_compat` backends (llama.cpp, ollama, vLLM). The 300s
  idle clock is Anthropic's hosted prompt-cache window and now defaults
  only on `anthropic` / `claude` / `vertex_anthropic`. Other kinds
  default to off. Override per provider with `cache_ttl_ms` (`0` =
  disable).
- A `.env` line whose value carries a side note (`DEEPSEEK_API_KEY=sk-...
  # staging key`) no longer loads the note as part of the value: an unquoted
  value now ends at a `#` that whitespace introduces, so the credential
  sent to the provider was previously the note text and every request
  401'd with a key nobody could tell was wrong. A `#` glued to the value
  (`a#b`) or opening it (`#b`) stays literal, as bash reads it, and quoted
  values keep their `#` untouched. `.env.example` no longer annotates keys
  with trailing comments for the same reason and gains the missing
  `XAI_API_KEY` for the configured `[providers.grok]`.
- `clanker gate --help` lists every gate the command runs: the text omitted
  `webui-budget`, which `clanker gate` has run since it joined the gate
  runner.
- A fenced block comment or multi-line string in `clanker repl` keeps its
  colour past its first line. Both vaxis render paths built a fresh
  highlighter state inside their per-line loop, so the second line of a
  `/* ... */` read as ordinary code — `const` bold inside a comment, a stray
  `*/` in plain style — while `clanker run` rendered the same bytes dim
  throughout, because its renderer already carried the state. The live
  streaming path now carries it across the block's lines, and the transcript
  draw, which starts at an arbitrary scroll row, rebuilds it by rescanning
  from the block's own first line (one rescan per visible block per frame).
  Two back-to-back fences do not share a state either: the ``` markers are
  not stored as transcript lines, so the block boundary is now marked on the
  line itself.

- `clanker reports status` no longer writes its own "<Label> on <date>."
  sentence twice when the note opens by repeating it — the natural thing to
  write, since it is what the finished record reads like. The echo is
  absorbed, narrowly: an authored note that merely starts with the label
  ("Resolved by reverting the merge") survives whole, and a note that is
  nothing but the echo is refused as carrying no evidence rather than
  silently accepted.

- A web UI plugin's `refresh` hook is reached again. The page marks a view
  loaded after its first successful mount and never calls its loader a second
  time, so the re-entry hook the registration API documents fired only from the
  error panel's Retry: a plugin that stopped its own polling while hidden
  stayed stopped when you came back to it. Switching to an already-loaded
  plugin view now calls it, never in the same switch that ran `mount`. Mesh
  picks up its 4s poll again on return, and Health and Office no longer need
  the `MutationObserver` on their panel each had grown to work around it.

- Each web UI plugin announces into its own live region instead of one shared
  with every other plugin and with the System panel's own messages. Health
  writes a status line from the 1 Hz metrics feed, which meant a screen reader
  got a fresh announcement every second while that tab was open, a fresh toast
  with it, and an enable or disable confirmation asked for at the same moment
  was overwritten inside the second. Health now announces a read you asked for
  (open, Refresh, coming back to the view) rather than every live sample.

- Arrow keys on the web UI's navigation rail follow the rail again when a
  plugin is enabled. A plugin's tab is placed in its own group but registered
  last, and both the roving-tabindex moves and the tablist's `aria-owns` read
  registration order, so ArrowUp from a Work-group plugin tab jumped to System,
  `End` selected the last-registered plugin rather than the bottom tab, and a
  screen reader read the rail out of order. Both now read the rail itself.

- An `@path` mention typed into the REPL composer while a turn is running is
  now inlined, the way it already was when the composer was idle. The composer
  *is* the steer box mid-run, but only the submit path expanded mentions, so
  `look at @src/main.zig` handed the model a fenced copy of the file when idle
  and the literal string `@src/main.zig` mid-run, leaving it to guess or spend
  a `read_file` round trip. The refuse rules (absolute paths, `..`, secret
  dotenv files) were not consulted on that path either, and now are. Both
  paths go through one transform, so the same line cannot mean two different
  things depending on whether a turn happens to be running.

- The REPL's `/attach` now refuses at the command what it used to fail on a
  turn later. A path that is not a png, jpg, jpeg or webp is rejected by name
  (it used to queue, and the submit path then labelled anything unrecognised
  `image/png`, so `/attach report.pdf` died as an opaque provider 400), as is
  an attach made with `modules.multimodal` off or against a model that does
  not declare the `image_in` capability — the same two gates the HTTP run path
  already applied and named. Extensions match case-insensitively, so
  `SHOT.PNG` attaches.

- An attachment that changed between `/attach` and submit is no longer dropped
  in silence. Every failure in the submit-time read (moved or unreadable file,
  emptied file, one grown past the 4 MiB cap, out of memory) now puts one line
  in the transcript naming the path and the reason. When some attachments
  survive, the turn is sent with those; when none do, the turn is **not** sent
  and the queue is kept so a re-save can be retried, where before the task
  went out with no images at all and the model answered as if none had ever
  been queued. `/attach clear` empties the queue.

- The pending attachment queue is cleared only once the worker thread owns the
  images. Clearing it before `Thread.spawn` meant a spawn failure lost the
  queue outright, since that path's `errdefer` restores only the streaming
  flag.

- Web UI: a board card's member avatar is reachable without a mouse, and
  picking a member closes the picker. The avatar was a `span` with
  `role="button"` built inside the card's own `<button>`, which hosted the
  member picker too: a button's children are presentational, so neither the
  avatar nor any name in the picker was in the accessibility tree, a picker
  item's click bubbled into the avatar's listener and reopened the picker
  instead of closing it, and the card's `overflow: hidden` clipped the popup
  to the card. The reassign control is now a real button beside the card, with
  the picker beside it, in the card's own list item. The avatar keeps its place
  and the card its height.

- Web UI: the composer's task field is announced as the multi-line text box it
  is. It carried `role="combobox"`, which ARIA does not allow on a
  `textarea` — whose implicit role already is a text box with
  `aria-multiline` — so an assistive technology was told the field took one
  line. The role, the popup state and the popup reference moved to a wrapper
  around the field and its suggestion list; the field keeps
  `aria-autocomplete` and `aria-activedescendant`.

- `clanker serve`: one failed allocation no longer pins a web UI asset to the
  slow path for the rest of the process's life. The render cache retried the
  render but could never publish the result again, because the state meaning
  "an attempt failed" was not the state the publish accepted, so a single
  transient failure cost every later request the full render (348ms and 187 KB
  for `app.js`) with nothing in the log to say why.

- `scripts/verify.sh` applies the dependency patches before running
  `clanker gate`, not after. The gate's twelfth check `dep-patches` fails
  while `zig-pkg/` holds pristine upstream trees, so on a fresh clone or any
  hand-made worktree the documented pre-push check failed on the line
  immediately before the one that would have fixed it — and the gate's own
  remedy message named that next line.

- A fenced line longer than 4 KiB is no longer silently cut in `clanker run`.
  The streaming markdown renderer buffers each fenced line before handing it
  to the highlighter, and every byte past the buffer was discarded with no
  flag, no fallback and no truncation marker, so a minified bundle, a
  one-line JSON blob or a base64 payload stopped mid-line and read as though
  the model had produced a short line. The overflow is now flushed
  unhighlighted, in buffer-sized pieces, and the rest of that line follows
  unhighlighted so it is never half coloured — which is what the code always
  documented. Nothing is dropped, so nothing needs a marker.

- An escape sequence split across two streamed deltas no longer prints its
  tail as prose in `clanker run`. The renderer scanned a CSI/OSC only within
  one delta window: a trailing lone `ESC` was consumed with nothing held, and
  a sequence running to the end of the window took the whole remainder, so
  `"a\x1b[3"` followed by `"1mB"` rendered `a1mB`. The renderer now carries
  the sequence state across deltas the way it already did for a split C1
  control, so the sequence is dropped whole however the deltas fall. No ESC
  reached the terminal before or after; this was visible junk, not a
  sanitisation hole.

- `scripts/apply-patches.sh` now exits 1 when a dependency tree is missing,
  instead of printing a skip note and exiting 0 with "0 applied, 0 already
  up to date" — by exit code and summary line, a run that applied nothing
  was indistinguishable from one where everything was already patched, so
  `apply-patches.sh && zig build test` (and `scripts/verify.sh`, which
  trusts the exit code) proceeded against pristine vaxis/zwasm. A missing
  tree is always fatal: the documented order is `zig build` first, and a
  tree that never appears means the patch went stale against
  `build.zig.zon`.

- A `## Blocked on` body consisting only of the store's `- … none yet`
  placeholder lines no longer suppresses the report from the improve
  backlog: `blockedOn` now reads such lines as empty, the same way
  `isPlaceholderBody` does in the scaffold tooling. Before this, a filer
  writing "- none yet" under the heading would silently keep an otherwise
  workable report out of every autonomous run.

- An unreadable or oversize `state/improvements.jsonl` no longer reads as no
  history. Both read paths ended in `catch return &.{}`, which is
  indistinguishable from a first run, so the improve loop's dedup and revert
  gates silently answered "not accepted, not reverted" and it re-promoted work
  already merged and re-proposed work a human had reverted. Only a MISSING log
  is empty now; anything else is reported, and `improve-self` refuses to start
  rather than run with those gates off. The log is also bounded for the first
  time, trimmed to its newest records well before it can reach the size at
  which a reader gives up.

- `improve-self` no longer advances a merge-back's pinned merge base past a
  branch resync that did not happen. `created_from` is what the next promotion
  hands `git merge-tree`, and it was advanced before the `git reset --hard`
  that moves the branch ref, whose failure was only a warning. A failed reset
  therefore left the pin claiming a position the ref never reached, and the
  next merge read the branch side as a deletion of everything the previous
  merge folded in.

- An agent preset's denied tools are no longer offered to the model. The mask
  was applied at one call site in `clanker run`, and `Agent.init` then rebuilt
  the tool list from the registry whenever the tool catalog was on (the
  default), throwing that filtered list away; the preset itself was assigned
  onto the agent only after `init` returned, so the system prompt's tool
  catalog enumerated every denied tool too. `load_tools` could re-reveal a
  denied tool with its full schema, and a mid-run `rebuildToolDefs` un-masked
  the list again. Only the dispatch gate refused, so a `--preset research` run
  degraded into the model repeatedly reaching for `edit_file` and being told
  no. The preset is now a parameter of `Agent.init`, the registry's tool-list
  and catalog-text builders take it, `load_tools` reports a denied name as
  `denied` rather than revealing it, and `load_tools` itself stays offered so a
  preset with a `tools_allow` list keeps the catalog's only door.

- `clanker repl --preset <name>` does something. The flag was accepted,
  documented in `repl --help`, and listed as valid for `repl`, but nothing
  passed it through: the session opened with no preset, no status pill and no
  `system_prompt_append`. It now seeds the same session preset `/preset <name>`
  sets, and a preset that does not exist or does not parse refuses to open the
  session instead of starting one silently unfiltered.

- A preset's `system_prompt_append` survives the first turn. It was appended to
  the agent's prompt once, after construction, and the per-turn prompt refresh
  then rebuilt the prompt from scratch without it, so the preset persona was
  present for exactly as long as it took to send the first request.

- A whitespace-only hook command in `hooks.json` no longer panics the agent.
  The command validator's trim set was written as a plain string literal with
  unescaped backslashes, so it trimmed the bytes `\`, `t`, `r` and `n` instead
  of whitespace: a command that was a bare tab passed validation, split to a
  zero-length argv, and the runner's warning then indexed `argv[0]` on the
  empty slice. The same literal rejected a whole hooks file for a command
  spelled `nrt`, which disabled every hook for the run. The trim set is
  `std.ascii.whitespace` and the runner's three warning lines no longer index
  an argv they did not check.

- A hook with `"timeout": 0` is refused instead of running without a deadline.
  It passed validation and the host reads a zero timeout as *no* timeout, so
  such a hook could block the turn forever.

- `auto_thinking` with an unresolvable classifier says so. A typo'd
  `agent.thinking_classifier_model` disabled the feature invisibly: the "no
  classifier provider" path logged at debug level, on every turn. It now warns
  once per process, names the spelling that resolved to nothing, and says the
  turn falls back to the configured `reasoning_effort`.

- `kind = "grok"` no longer discards a configured per-model `temperature` and
  `top_p`. The Responses codec read only `RequestParams.temperature`/`top_p`,
  which the agent loop never sets and the web UI's per-run override writes
  past, so a `[models."grok/…"] temperature = 0.2` was dropped on every turn
  along with the PRD 0024 use-case default. It now resolves the same
  three-tier chain the chat-completions wire does, and its
  `max_output_tokens` goes through `clampedMaxTokens`, so the
  half-the-context-window clamp applies there too. Codex's deliberate opt-out
  is unchanged.

- `gemini` no longer keeps its own copy of the sampling precedence chain. It
  spells `topP` inside `generationConfig` itself, but the three tiers are now
  resolved once in `common.resolveSampling`. (The Gemini thinking row is still
  inert: `generationConfig` has no equivalent field and the correct
  `thinkingConfig` shape is not established — see the report.)

- `--dump-config` no longer prints the secret half of an `mcp_servers` header
  whose value contains `=`. The redaction helper served both `env`
  (`NAME=value`) and `headers` (`Name: value`) and preferred `=`
  unconditionally, so a base64-padded credential such as
  `Authorization: Basic dXNlcjpwYXNzd29yZA==` was cut at the padding and
  dumped one character short of whole, onto stdout. The separator now comes
  from the caller, which knows which field it is dumping.

- A `--profile` name with no `profiles/<name>.toml` is now reported as itself.
  The overlay reused the base config's `error.MissingConfig`, so
  `clanker run --profile typo` printed "config.toml not found; run
  `clanker setup` to create one" — naming a file that exists and prescribing a
  remedy that cannot help. The error is now `MissingProfile`, with a log line
  naming the path it looked for.

- `profiles/<name>.local.toml` is now loaded. It is the checkout-private half
  of a named profile, exactly as `config.local.toml` is of the base file, and
  merges last; only `profiles/<name>.toml` was ever built as a path, so the
  file beside it had no effect at all.

- `--dump-config` reports the load error it hit instead of erasing it. It did
  `catch null` and printed one "check config.toml syntax" line for every
  failure, so a missing profile, an unknown `default_provider` and a
  non-integer field were indistinguishable — and the two that have nothing to
  do with `config.toml` still blamed it. It now uses the same per-error hint
  table the normal command path uses.

- `clanker serve --profile <name>` keeps its profile across a hot-reload
  re-exec. `buildServeArgvTail` did not repeat `--profile`, so the rebuilt or
  config-edit-restarted process reverted to base+local with no log line saying
  so. The watcher also validates the profile stack now: the overlay name was
  `threadlocal` and armed on the main thread, so `ConfigWatch`'s spawned
  thread read null and judged a config the process was not running — logging
  "config changed but does not load … keeping the last known good config"
  against a process that was fine, or green-lighting a restart into a config
  that cannot boot. An edit to either half of the named profile is watched too.

- `reports rename` now prints leftover-reference paths that open. The store
  root was joined onto every `ck_fs_grep` hit, but the host already reports
  each hit rooted at the repository, so the one output the verb exists to
  produce named `docs/reports/docs/reports/bugs/<name>.md` for every entry --
  a path that cannot be read or pasted anywhere. The walk existed twice; the
  copy the four numbered stores use had a guard against exactly this, aimed at
  `isPathIn`, which requires a single directory level and so said no for
  `docs/reports/bugs/` -- the only store that nests was the only one the guard
  could not recognise. There is now one walk (`records_grep.collectRenameReferences`)
  behind a nesting-tolerant predicate (`doc_scaffold.isUnder`), and a
  sandbox-runtime test asserts every path the verb prints can be opened.

- `create` on all five record stores now warns when a caller's
  `YYYY-MM-DD-` slug disagrees with the UTC date the store stamps. The stores
  date records in UTC deliberately and the caller types the slug, so east of
  Greenwich a hand-typed slug is off by one for a third of every day; `create`
  held both values and compared neither. The record is still created -- a
  record about an older event is legitimately backdated -- and the reply
  carries `date_warning`, printed by the CLI. The comparison is a pure
  function of (slug, stamped date), so it is tested on both sides rather than
  passing vacuously wherever local time is already UTC.

- `reports append` can now fill `## References`. `appendOrFill` fills a
  section the record carries empty, and `create` seeds that one section with
  `- Investigation: none yet`, so it was the single scaffolded section the
  fill structurally could never reach: a `## References` block always landed
  at the end as a second copy of the heading. A body that is nothing but the
  scaffold's own "none yet" line now counts as empty; one authored reference
  in the section and it is left alone as before.

- `GET /api/events` at the 32-subscriber cap now sends a `503` a strict client
  can actually read. The refusal was one hand-written literal whose
  `Content-Length` said 52 for a 48-byte body, so a client honoring the header
  waited for four bytes that never came and reported a truncated response
  instead of `too many live subscribers` — Python's `http.client` raised
  `IncompleteRead(48 bytes read, 4 more expected)`. `curl` and the browser's
  `EventSource` take the connection close as end-of-body and were unaffected,
  which is why it went unnoticed. The response is now framed from the body at
  comptime, so the declared length cannot drift from it again.
- The web UI Arena view follows a running match again. Its poll tick skipped
  the fetch whenever the `/api/events` stream was up, but nothing publishes a
  `t:"arena"` event, so stage, combatant chips, HP graph and transcript froze
  on the first fetch until the page was refreshed by hand and the elimination
  sequence never played.

- A `kernel` cell now sees the environment the `kernel` tool's `env_allow`
  grants it, built by the same filter `ck_exec` and `ck_job` use. The
  supervisor was spawned with no environment named at all, which left it to the
  `Io` implementation: cells got two platform-injected variables and no `HOME`
  or `PATH`, and on an `Io` that inherits they would have carried every key the
  harness loaded, including API keys the guest is denied through `ck_env`.
  Naming variables in `env_allow` replaces the default set (`PWD`, `HOME`,
  `PATH`, `LANG`, `LC_ALL`, `TERM`, `TZ`, `USER`) rather than adding to them,
  so re-list what a cell still needs. A cell has no `TMPDIR`.
- The `kernel` tool's description, `config.toml` and `docs/configuration.md` no
  longer claim Python cells run under a WASI sandbox. They do not: `ck_kernel`
  reaches an unsandboxed host `python3` supervisor, and the WASI-confined
  function ADR 0010 describes has no production caller, so
  `scripts/setup-python-wasi.sh` does not change what a `kernel` call does.
  The `llm_description` said it too, so the model was being told it as well.
- A `GET /api/events` subscriber that hangs up now releases its live-bus slot
  and its connection thread within one 50ms tick on macOS, instead of holding
  both until the 15s keepalive ping failed to write. The idle tick polled for
  `POLLRDHUP` alone, and macOS has no such constant — so `events` was 0 and the
  poll requested nothing, degrading the tick into a sleep that always answered
  "still there". It now also asks for `POLLIN` and tells EOF from inbound bytes
  with a zero-length `MSG_PEEK`, which additionally catches a peer that shut
  only its write half (a case `POLLHUP` does not report, since the server's own
  half stays open). A page reload opens two streams, so the leak accumulated
  toward the 32-subscriber cap.
- A `clanker-<name>` binary on `PATH` (or under `~/.clanker/plugins/`) is no
  longer exec'd unsandboxed unless `state/cli_plugins.json` names it. The
  Tier 2 dispatcher went through bare discovery with no enabled-list check, so
  a plain `clanker <word>` ran any executable `clanker-<word>` on PATH with no
  opt-in, and *disabling* a sandboxed Tier 1 plugin promoted an unsandboxed
  binary of the same name into its place. `clanker help` now also lists
  `~/.clanker/plugins/` alongside PATH, names the source of each row, and
  marks each one on or off.

- A REPL composer `@path` mention of a file over the 32 KiB cap is truncated
  with a `[truncated]` notice instead of being dropped. The read was
  `readFileAlloc(.limited(per_file_cap + 1))`, and that limit answers
  `error.StreamTooLong` when it is reached or exceeded, so every file at or
  over the cap read as unreadable and the mention was sent to the model as a
  bare `@path` token with no fenced block and no notice. The truncation also
  lands on a UTF-8 codepoint boundary now, so a cut inside a multi-byte
  character no longer puts invalid UTF-8 in the request body and the saved
  session.
- A panic now always terminates the process instead of sometimes turning into
  a silent, unkillable hang. The panic reporter went through `std.debug.print`,
  whose stderr flush re-enters `std.Io.Threaded`; when the panic came from that
  dispatcher (`Syscall.start`'s `.blocked => unreachable`, which a signal
  landing on a pool thread mid-syscall reaches) the flush raised the same panic
  again, with no re-entry guard to stop it — nothing printed, no exit status,
  and nothing for a supervisor to reap, so a crashed `clanker repl` wedged
  instead of dying. The panic line is now written with a raw `write(2)` that
  touches no `std.Io`, and `handlePanic` latches per thread and `abort()`s on
  re-entry the way Zig's own default handler does.
- A `kernel` cell now returns as soon as it finishes instead of being held for
  the whole of `timeout_ms`. The timeout watchdog slept the entire budget and
  only then checked whether it was still needed, and the round trip joins that
  thread before returning, so a cell the supervisor reported at 5 ms took the
  full 10 second default. The watchdog now waits on an event the reader sets
  when the round trip ends; the timeout itself and its SIGTERM are unchanged.
- A `kernel` cell that writes to file descriptor 1 no longer breaks the reply.
  `subprocess.run(...)` without `capture_output`, or a bare `os.write(1, ...)`,
  put its bytes in front of the supervisor's JSON line and the host returned a
  parse error for a correct cell; `run_cell`'s `sys.stdout` swap is
  Python-level and never covered the descriptor. The supervisor now keeps the
  line protocol on a descriptor of its own and repoints fd 1 and fd 2 at
  capture files, so descriptor-level writes are returned as the cell's
  `stdout`/`stderr` instead. A child's `stderr` used to go to `/dev/null` and
  is now reported too.
- `clanker schedule` read stepped day fields (`*/2`) as if they were bare
  stars in the day-of-month/day-of-week rule: `0 0 */2 * 5` fired every
  Friday instead of Fridays on an odd date, and two stepped day fields
  (`0 0 */2 * */3`) fired every day. The star flag is now Vixie's — set
  whenever the field starts with `*` (including star-led lists like `*,5`)
  and a starred field ANDs with the other one — so these specs fire on the
  intersection crontab(5) means.
- Image attachments now reach a coding-agent backend (`--backend` /
  `[agent] backend`) over HTTP. `session/prompt` carries one ACP `image`
  ContentBlock per attachment after the text block, `POST /api/run` no longer
  refuses a backend run because the configured *LLM* model lacks the `image_in`
  capability, and it no longer swaps in a vision LLM provider that is not going
  to be called. A headless fallback with images refuses with a named error
  rather than spawning the child text-only, since no vendor's headless image
  argv is pinned yet. The TUI and the web UI model picker are unchanged, so
  PRD 0043's Goal 6 is not complete; see its Known issues.
- The two `zig build e2e` pty journeys no longer need a locally patched
  dependency to complete their terminal-capability handshake. `answerQueries`
  waited for the XTSMGRAPHICS sixel geometry query and gated its DA1 answer
  behind having answered it; upstream vaxis 0.6.0 declares that query and never
  sends it (only `patches/vaxis-sixel-graphics.patch` does), so DA1 went
  unanswered even though it had arrived, and both journeys failed in any tree
  where `scripts/apply-patches.sh` had not run — every fresh worktree, since
  `zig-pkg/` is gitignored. The geometry query is now answered when present and
  skipped when absent, and the handshake's 60-iteration budget is a 5s
  wall-clock deadline (`pump` returns the moment bytes are available, so an
  iteration count is not a timeout).

- Hitting `agent.max_iterations` in the REPL now lands the turn on the
  model's partial work instead of rendering `[error: ...]` and discarding
  every tool round: the last prose the model produced renders as the partial
  answer, followed by a note naming the limit and offering to continue with
  "keep going" (the transcript persists across turns, so the follow-up
  resumes where the run stopped). The turn receipt still prints. Other limit
  errors (token budget, compaction stall) keep the error path.
- DAP stop events are attached to the request that caused them. Event
  buffering used to decode only bytes a previous blocking read had
  over-read, so a `stopped` event sitting unread in the OS pipe was
  invisible until the next request's response wait swallowed it — `continue`
  to a breakpoint essentially never reported its own stop, which surfaced on
  whatever tool call came next. Draining now polls the pipe without
  blocking, and resuming ops (`continue`, `step_*`, `next`, `pause`) wait up
  to `HandleOpts.stop_wait_ms` (default 1000ms, 0 disables) for a
  stop-shaped event; expiry is not an error and never kills the adapter.
- Arena Battle Royale no longer pays the weak-confidence floor for an
  untargeted `concede` or `final_stand`. The move prompt requires `target`
  only for attack, block and counter, and scoring ignores the target of the
  other two — yet a protocol-following untargeted concession was recorded
  `weak` at confidence 0.15 and misrepresented in the verdict. Untargeted
  offensive moves keep the documented default-aim-plus-floor behaviour.
- A corrupt or unreadable `state/tui_plugins.json` / `state/cli_plugins.json`
  now logs a warning naming the file and what failed instead of silently
  treating every TUI/CLI plugin as disabled. The empty enabled-list fallback
  is unchanged, a missing file stays silent (off-by-default is the normal
  state), and the next successful toggle rewrites a clean file — the
  behaviour PRD 0012's failure modes promise, already delivered for
  `state/webui_plugins.json`.

- `zig build e2e` builds and runs on macOS. `tests/e2e/pty.zig` allocated its
  pty with `/dev/ptmx` plus the Linux-only `TIOCSPTLCK`/`TIOCGPTN` ioctls and
  sized it with `posix.T.IOCSWINSZ`, which the Darwin branch of `std.c.T` does
  not declare, so the file failed to compile and took all 38 e2e journeys with
  it. It now allocates the pty through POSIX `posix_openpt`/`grantpt`/
  `unlockpt`/`ptsname` and holds one slave fd open on non-Linux targets, where
  a master is not a terminal until a slave has been opened and a released
  slave leaves the master hung up. The master is also non-blocking now, with a
  bounded `POLLOUT` wait: both sides of the resize journey write more than they
  drain, and a blocking master deadlocked the two of them against each other
  with no timeout to end it. Teardown drains the pty while reaping and gives up
  rather than blocking, and a repl that stops reading its tty now fails the
  resize journey with a diagnostic instead of hanging it: a wedged child used
  to hang the suite rather than fail it, in two separate unbounded waits.
- An unknown provider `kind` in `config.toml` now fails with a diagnostic
  naming the provider, the offending spelling, and every kind the binary
  accepts. It used to emit only the generic "configuration validation failed
  (UnknownProviderKind); inspect the setting named by the preceding
  diagnostic" line, with no preceding diagnostic to inspect — most
  misleading when a stale binary reads a config written for a newer one.
- `improve_history` reads the improve ledger over a new `ck_improve_history`
  host channel instead of through the sandbox filesystem, and its
  `fs_prefixes` grant is gone. Inside a `clanker improve-self` worktree that
  path is a symlink to the checkout's file, which the sandbox's no-follow walk
  refuses even for a granted leaf; the guest reported the refusal as
  "no history yet", so every improve run was told it had never attempted
  anything. An unreadable ledger is now a named read error rather than an
  empty history.
- `clanker`'s eval kernel no longer claims a confinement it does not have.
  Every `kernel` reply carries `"sandboxed": false` with the reason, and
  starting a kernel supervisor logs the exposure. ADR 0010 described a
  WASI-sandboxed Python kernel, but the confined code path has no production
  caller: cells run in a host `python3` process with the harness's full
  filesystem and network access, and `exec_allow` applies to neither `%%bash`
  nor `subprocess`. This is a reporting fix and adds no sandbox; the gap is
  tracked in
  `docs/reports/bugs/2026-08-23-kernel-persist-path-is-unsandboxed.md`.
- The improve loop's tool-descriptor gate now covers every configured
  in-tree `tools_dir` entry instead of only the hardcoded `tools/manifests`.
  A descriptor staged in a second in-tree directory used to reach a promoted
  checkout without the duplicate-name/missing-wasm check; out-of-tree
  entries (absolute, or escaping with `..`) remain outside the
  staged-worktree gate by design.
- `preset.toml` files are parsed by the same TOML parser as `config.toml`
  (`util/toml_bridge.zig`) instead of a line-based approximation. The
  approximation silently read a `tools_allow`/`tools_deny` written across
  multiple lines as empty, which flipped a preset's access posture (an empty
  deny list exposes every write-capable tool), truncated strings at the first
  escaped quote, and mistook any key starting with a known key's name for that
  key. An array field holding the wrong shape now fails the load loudly rather
  than reading as empty.
- `clanker auth login` now streams and flushes its authorization URL and
  device code before entering the polling loop. It previously buffered all
  login output until authorization completed, leaving the terminal apparently
  blank while waiting for a code the operator had never been shown.
- The shipped Codex OAuth provider now defaults to the subscription-supported
  `gpt-5.6-sol` SKU instead of the API-only `gpt-5.6` alias, which the Codex
  backend rejects after an otherwise successful ChatGPT login.

- ACP hang handling actually unblocks a silent child: `ChildTransport.readLine`
  used to wait forever on `readStreaming`, so `timeout_ms` between reads never
  fired and hang → cancel → failed ACP node → headless could not run. A watchdog
  now SIGTERMs the child when the budget elapses.
- `clanker goal --backend`, TUI `/goal`, and a goal-loop `POST /api/run` used
  to parse or persist the backend then still call `Agent.run` for each work
  turn. Work turns now go through `runIfBackend`.

- A non-streaming `POST /api/run` never claimed a steer slot, so every
  `POST /api/steer` naming that run answered 404 `no_run` while the run was
  still going — the same answer a finished run gives, so a caller could not
  tell "already over" from "never steerable". Only the streaming branch called
  `runRegister`; both branches do now.

  `runRegister` also returned a bare `bool`, collapsing three unrelated
  outcomes into one answer: no key to register under, every one of the 64 slots
  taken, and a key over the length cap. It returns a `SteerRegister` enum
  (`ok`, `unkeyed`, `key_too_long`, `table_full`) instead, so an unsteerable run
  can be explained rather than merely observed. None of them stops the run: an
  unkeyed one-shot has nothing to address it by and is the ordinary case.
  Covered by `tests/e2e/steer_nonstreaming_test.zig`, which holds the mock
  provider's answer open so the steer lands while the run is provably alive.

- `clanker reports --help` states the byte caps the tool enforces, in their
  own LIMITS section: title 180, summary 500, status note 500, search query
  240. They were discoverable only by exceeding one and reading the refusal.
  A test pins the numbers against `tools/zig/reports.zig`, so a cap that
  moves in the guest cannot leave the help quoting the old one.

- `POST /api/steer` reaches every run the keys it names address, not the
  first slot found: two concurrent runs registered under one goal id — a
  goal resumed at serve startup while a browser streams the same goal —
  left one of them silently unsteerable behind a 200. A body naming both
  `goal` and `session` is now an AND, so a pair belonging to no single run
  addresses nothing instead of steering whichever run matched one half,
  and a body naming neither key cannot broadcast. The success body carries
  how many runs took the message: `{"ok":true,"delivered":N}`.

- `improve-self` survives a reasoning model that answers entirely in
  `reasoning_content` with empty `content` (`finish_reason: stop`). The
  engine used to re-ask the identical question (reasoning still on), the
  model re-buried its answer in chain-of-thought, and every attempt of an
  iteration failed the same way. A response with empty content now pins the
  next proposal/plan call to `reasoning_effort: "none"` — forcing the JSON
  answer into `content` — and the pin clears as soon as content comes back.
  Plan and proposal both honor it.

- REPL slash commands and `!` shell escapes typed while a turn streams are
  no longer queued as steering text. `/help` and `/quit` run at once (the
  exit path stops and joins the in-flight worker); every other command
  is answered with a notice that it runs once the turn is idle (Ctrl+C
  stops it) and the line is repeated so it can be re-sent; a typo'd
  `/command` gets the same unknown-command diagnostic as at the idle
  prompt. Before, the model read `/help` as a course correction and the
  user got no command.

- The web UI conversation rail states a failed load instead of showing the
  empty state. `loadSessions()` caught every fetch and JSON failure and
  rendered an empty list, so a stopped server, an auth failure and a
  genuinely empty history were indistinguishable. The rail now shows
  "Could not load conversations: <reason>" with a Try again button, and
  says so in the live region too; `modules.sessions = false` is reported
  separately as a switched-off module, with no retry, because retrying it
  answers the same thing forever. `readJson` carries the HTTP status onto
  the error it throws, which is what tells those two apart.

- A mid-run steering message is no longer saved as the user having typed
  the harness's framing sentence. `POST /api/steer` and the REPL composer
  each prefixed the message with "[The user interjected while this run was
  in progress...]" and the run stored that text verbatim as a `role=user`
  message, so every transcript reader — the web UI, exports, search — read
  the harness's words as the user's. Senders now queue the user's words
  alone; the agent loop applies the framing to the *request* copy only, and
  the saved message carries a `steered` marker instead (persisted in the
  session store, emitted by `GET /api/sessions/<id>`, rendered by the web
  UI as the interjection it was). The bytes the model receives are
  unchanged, on the steering turn and on every later one. Transcripts saved
  before this change still render correctly: the web UI falls back to
  detecting the framing sentence in the text.

- The web UI composer's model and reasoning-effort choices are pinned per
  conversation instead of per browser. Both were single `localStorage` keys,
  so changing the model while reading one chat silently changed what every
  other chat and every other tab sent next. A conversation is pinned when a
  select is changed while it is open, or by its first turn, to whatever it
  ran on; switching conversation puts its own values back. The two old keys
  stay as the default a *new* chat starts from, a fork or import carries the
  pin onto the new id, and deleting a conversation drops it. The effort
  fold's summary and the composer hint say "pinned for this conversation"
  again, which is true once more.

- The web UI chat's Archive, Delete and Rename buttons work again and say
  what they did. Their feedback went only to a visually hidden live region,
  so every outcome — including the silent refusal when the conversation was
  missing from the picker's stale list — looked like the button doing
  nothing; outcomes now also toast. The handlers refresh the conversation
  list and retry once before refusing, and the list itself refreshes after
  every run outcome instead of only fully finished ones, so a stopped or
  half-streamed first turn no longer strands the page with dead session
  actions.

- Archiving or renaming a conversation that was never saved answers 404
  again. The SQLite session-store port opened metadata edits with
  `SQLITE_OPEN_CREATE`, so an unknown id "succeeded", changed nothing
  visible, and left a junk titleless `<id>.db` behind that the listing then
  filtered out.

- Deleting a conversation now also removes its rows from the cross-session
  search index (`state/session_fts.db`). Before, the full text of a deleted
  transcript stayed findable there indefinitely.

- A steering message typed into the REPL composer mid-run is now visible
  the moment it is queued: the transcript echoes
  `steering queued (N pending): <text>` immediately, and the status line
  shows `N steer queued` while any are waiting, counting down as the run
  drains them. Previously the echo went through a buffer only flushed
  after the turn ended, so the typed text vanished with no feedback until
  then. The queue also gains the server's 16-message ceiling; a steer over
  the cap is refused with a line that repeats the message text.

- A `POST /api/run` carrying a `temperature` or `top_p` override no longer
  corrupts the serve-lifetime provider config. The handler's provider struct
  copy still shared the models map's entries with the config, so one
  override wrote through as the model's new default for every later run —
  and a map growth left the config pointing into the request's arena, after
  which every run naming a model of that provider got 400 `no such model
  for that provider` and the next `GET /api/providers` crashed the server.
  The override is now cloned request-local.

- The web UI chat now names who answered each turn: the turn footer shows
  the provider and model from the run's `done` event (plus the pinned
  reasoning effort when one was set). Before, nothing in the chat reflected
  a mid-conversation model or effort switch, so a switch that applied
  correctly still looked like it had been ignored.

- Post-launch debug ops (`continue`, `stackTrace`, `variables`, ...) no
  longer block a run forever when the adapter goes silent: every request
  runs under the new `debug.request_timeout_ms` (default 15000 ms, `0`
  disables), with the same kill-and-reap expiry as the launch bound.
  `disconnect`/`terminate` treat the timeout as success with a note —
  teardown wanted the adapter gone and the expiry killed it.

- The chat composer's steer row now keeps a visible ledger of every
  steering message sent for the running turn (sending / queued / applied /
  failed per entry), so a second message no longer looks like it replaced
  the first — the server always queued them all (FIFO, 16 per run); the
  client just kept no record. The `[ steering applied ]` transcript line
  now echoes which message landed, messages still queued when the run ends
  are called out as never applied, a reloaded transcript renders a steered
  message as `[ steered mid-run: … ]` inside the turn it steered instead
  of impersonating a typed user turn (and no longer marks the real
  question unanswered), Ctrl+Enter can no longer double-send the same
  text, and the steer box gets the same 8000-character cap the goals
  view already had.

- `debug.launch_timeout_ms` actually bounds a debug launch. The whole
  launch handshake (initialize + launch/attach) runs under the configured
  cap; a silent or wedged adapter is terminated (SIGTERM, then SIGKILL
  after a short grace), reaped, and the tool returns a timeout error
  instead of blocking the run forever. `launch_timeout_ms = 0` disables
  the bound (PRD 0017 known issue).

- The REPL no longer dies with `panic: Invalid free` on the first `[ERROR]`
  log record of a session (a failed provider request, a sandbox refusal).
  The transcript log sink stored `sanitizeAlloc`'s no-copy alias of the
  logger's stack buffer and the draw loop then freed that stack address;
  the sink now owns a copy of every record it buffers.

- Chat tools answer a denial and a bad argument with actionable text:
  `rooms` and `todo_*` name their fields (the todo messages point at the
  run's private list and at `kanban_*` for shared work), chatrooms-off
  names `modules.chatrooms` / `chatrooms.on` and the restart the way the
  board already did, and a chat-access denial names the rebuild instead
  of a bare `SandboxDenied` (PRD 0001 known issue).

- Session end deletes `state/kernels/<session-id>/` once the session's
  processes are reaped, and sweeps orphan kernel directories older than
  `kernel.cleanup_delay_ms` whose session has no live process. Directories
  used to pile up forever; the knob was parsed and never read (PRD 0016
  known issue).

- DAP `disconnect` honors `debug.disconnect_timeout_ms`: the adapter gets
  that window to exit on its own after the disconnect response before the
  registry SIGTERMs it. It used to be killed immediately, making the
  config knob a no-op (PRD 0017 known issue).

- `clanker improve-self` no longer dies with `ProposalRequestFailed` when the
  primary provider goes down or goes quiet: its proposal and plan LLM calls
  now route through the same `chatWithFallbackChain` the agent loop uses, so a
  down primary falls back to a configured `agent.fallback_providers` provider
  instead of aborting the whole improve run after the deadline. The
  caller-thread `chatWithDeadline` ceiling (`agent.request_timeout_ms`) is
  preserved, so a provider that accepts and goes silent still aborts rather
  than hanging
  ([bug](docs/reports/bugs/2026-08-18-improve-engine-llm-calls-have-no-deadline.md)).

- The `UnknownProvider` hint no longer claims the name is missing from
  `config.toml`: providers merge from `config.toml` + `config.local.toml`,
  so a provider defined only locally made the old wording a false lead —
  it sent the vertex HTTP 400 re-evaluation to the wrong file. The hint
  now names the merged config.

- The parallel tool worker builds its sandbox through `host.sandboxFor`
  instead of a hand-rolled `Sandbox` literal, which had drifted to omit the
  descriptor's `session` grant. Session tools (`sessions`, `session_search`,
  `session_export`) running in parallel were denied `ck_session`, so the
  `session_search` capability eval failed and improve-self rejected every
  staged tree. Delegating to the single source of truth also restored
  `network_from_config` and the research `web.allow` hosts on the parallel
  path.

- `DELETE /api/sessions/<id>` now deletes the conversation's spills and its
  exported transcript, not only `state/sessions/<id>.json`.

  Both stores hold the same conversation text under the session's own name:
  `state/spills/<session>/` keeps the verbatim middles of tool results the
  request pruner dropped, and `state/exports/<id>.html` is the whole
  transcript rendered for sharing. Deleting a session left both on disk, so
  a deletion did not delete the content it was asked to. `janitor` ages
  spills out but deletes nothing on its own (ADR 0008) and never looked at
  exports. The deletes go through the guests that own those paths, as new
  host-internal ops (`spill` `forget`, `session_export` `forget`).

- Two log lines stopped echoing payloads onto stderr: a malformed `ck_docker`
  tool call logged the whole guest input (container names, mounted host
  paths, exec argv) and a failed synchronous subagent logged the operator's
  task prose. Both now log the byte count beside the error, as `ck_chat`
  already did.

- The TUI no longer leaks CSI escape-sequence parameter bytes as visible
  text. `sanitize.zig` (`writeSanitized`, `sanitizeAlloc`) and the
  transcript's `cardPreview` consumed OSC sequences whole but stripped only
  the ESC byte of a CSI sequence (`ESC [ params final`), so `\x1b[31mred`
  rendered as `[31mred`. Both now consume CSI whole, and `syntax.zig`
  strips the whole line before tokenizing (the Zig tokenizer splits a lone
  ESC from the `[2J` that follows, which would otherwise still leak the
  parameters). This is the improvement the improve-self loop tried five
  times to land and failed because each patch only touched `sanitize.zig`.

- `clanker reports status` no longer keeps the old text of a multi-line
  TL;DR bullet. `findTldrField` in `tools/zig/doc_scaffold.zig` returned
  `line_end` at the bullet's first `\n`, so `replaceTldrField` wrote the new
  value and then re-emitted every continuation line of the old one, leaving
  two contradictory accounts stacked under one bullet with nothing reported.
  A markdown list item's indented continuation lines belong to the item, so
  `findTldrField` now extends over them — non-blank, indented deeper than the
  marker, stopping at the next bullet, a blank line, or the section end — and
  `tldrField` reads the bullet whole. `replaceFirstLine`, which handles the
  `## Status` section, stays deliberately first-line-only: there the prose
  underneath explains what the state means and must survive.

- `clanker rfc checklist` prints the `rfc` tool's own next steps, which the
  CLI renderer dropped: the questions came out and none of the guidance that
  turns the answers into an RFC. That guidance now also states what the
  option set has to contain (two real candidates, the status quo among them,
  one out-of-the-box possibility), that the record closes with a `recommend`
  carrying a confidence from 0 to 10, and that a claim taken from a
  `docs/research/` note is unverified until its own cited source is reopened.
  Long sentences wrap between words instead of at the terminal margin, sharing
  one wrap helper with `clanker prd checklist`. Two `rfc` fixes ride along:
  `create`'s seeded "Seeded from" link was written as `research/x.md`, which
  resolves to `docs/rfcs/research/x.md` and is dead, and `clanker rfc --help`
  never named the fourth `create` positional that takes the research note.

- Two `clanker commit` invocations on one checkout no longer interleave
  their index writes: the writing form takes a non-blocking exclusive flock
  on `state/commit.lock` for the whole plan → confirm → write window (the
  same kernel-held lock `clanker schedule run-due` uses, released whenever
  the holder dies, so it is never stale), and a second writer is refused
  with a message naming the lock instead of silently racing the first. A
  dry run reads only and takes no lock. This is the enforcement half of
  docs/reports/bugs/2026-08-16-concurrent-sessions-commit-each-others-work.md;
  sessions that bypass clanker with raw `git` remain covered only by the
  concurrent-sessions runbook, since nothing in this process can lock them.

- A failing Vertex provider now says why. The vertex kinds parsed error
  bodies with their model publisher's codec only, which cannot read Google's
  platform envelope in the array-wrapped form `rawPredict` answers with, and
  a body no codec recognised was discarded outright — so every
  platform-side refusal (quota, IAM, addressing) reached the operator as a
  bare "HTTP 400" and google-vertex-anthropic's every-request failure could
  not be root-caused. Both vertex kinds now read Google's
  `{"error":{"message","status"}}` envelope (object and array forms, with
  the status label kept), and an HTTP error body no codec recognises is
  logged capped at warn instead of vanishing; caller-facing error strings
  still never carry raw body bytes
  (docs/reports/bugs/2026-08-19-vertex-error-bodies-discarded.md).

- A lapsed LLM deadline can no longer wedge the caller forever. The abort
  that unblocks a stalled provider read fired exactly once, so a deadline
  that lapsed before the request had armed it (or pooled its connection)
  shut down nothing, and the follow-up cancel parked the caller at 0% CPU
  alongside the stuck read — `zig build test` hung indefinitely in the
  never-answering-provider tests, and every production
  `request_timeout_ms` / `stream_idle_timeout_ms` deadline carried the same
  race. The abort now latches, retries are refused after a deliberate
  abort, and the deadline side retriggers every 250ms until the request
  thread actually returns
  (docs/reports/bugs/2026-08-19-bounded-chat-one-shot-abort-wedges.md).

- The web UI's Goal activity, Tools and Usage panels have working Refresh
  buttons. All three shipped with an id and a slot in the element map but no
  listener anywhere behind them, so a press did nothing and looked exactly
  like a press on one of the fifteen that worked. Every Refresh button in the
  page now goes through one `wireRefresh` helper in `ui/app/core/utils.js`
  that disables the button for as long as the load takes and restores it on
  success or failure, replacing a dozen hand-rolled wirings of which half
  gave no busy feedback at all. `ui/app/core/refresh.test.mjs` walks the
  shipped HTML for every Refresh control and the shipped JS for how it is
  wired, so a new view cannot add a fourth dead button.

- After `clanker improve-self` promotes a change, the checkout the command
  was invoked from no longer sits on the promotion's inverse diff.
  `mergeBack` fast-forwards the shared branch ref and used to resync only
  its own throwaway worktree, so the invoking checkout's index and files
  stayed at pre-promotion content — presented by git as a staged change
  whose commit deletes the promotion (how 124d592e removed two verified
  improvements from origin/main). The merge-back now finds the checkout
  holding the base branch and, when its index and files are byte-identical
  to the pre-merge base, resyncs it with a bare `reset --hard`; a checkout
  with its own work in progress is left alone with a warning naming the
  danger and the manual sync
  (docs/reports/bugs/2026-08-19-improve-self-merge-leaves-worktree-reverted.md).
- `clanker research sweep` and the `web_search` tool no longer return pages
  unrelated to the query. Bing's RSS endpoint has decayed upstream and answers
  a multi-word query with items matching at most one of its words (thesaurus
  entries, hardware-vendor sites); parsed hits are now checked against the
  query's vocabulary (`search_parse.keepRelevant`), an all-junk page reads as
  empty so the sweep falls through to the keyed backends and Marginalia, and
  the sweep notes once when that happened
  (docs/reports/bugs/2026-08-19-research-sweep-web-backend-returns-unrelated-results.md).
- `clanker rfc recommend` (and the `rfc` tool's `recommend` action) keeps an
  RFC's existing **Why this confidence** and **Reversibility** paragraphs when
  the caller does not pass `moves_confidence`/`reversibility`, instead of
  overwriting them with the template placeholders. The CLI verb passes
  neither, so every CLI recommend on a filled-in RFC silently destroyed
  operator-written reasoning
  (docs/reports/bugs/2026-08-19-rfc-recommend-replaces-fields-it-was-not-given.md).
- The web UI's Skills list (under Tools and Prompts) renders again when at
  least one skill exists. The row-building callback in
  `core/tools.js: loadSkills` shadowed the `#skills` container variable with
  the row's own checkbox, so every card was appended into its checkbox — a
  DOM hierarchy cycle the browser refuses — and the whole panel fell into its
  error branch, showing "Could not load skills." with a Try again that reran
  the same failure. Only an empty skills list ever displayed.
- `clanker write-goal` (and the TUI `/write-goal` and the `goal_write` tool)
  no longer pastes the whole intent into every field its keywords cover: a
  rich intent used to come back with the objective, criterion, proof and
  boundaries all holding the same blob. Each field now holds only the
  sentence(s) — or, for a one-sentence intent, the clause — of the intent
  that answer that fork, a fork the intent left open still gets its stated
  default under Assumed / Still open, and a fork whose only matching text is
  already claimed by another field defaults rather than duplicating it. The
  raw intent survives once, as the record's `intent`. The draft logic moved
  to `tools/zig/write_goal_logic.zig` and is host-tested, so its tests now
  actually run (`test` blocks in a wasm guest never did).

- `zig build` failed at HEAD: the `an unreadable log is an error, not an empty one` test in `src/peers/notifications.zig` mixed `expectError` with a `catch` block and did not parse, so no build mode could compile the tree.

- The web UI's tool settings panel types each field from the descriptor's
  declared default (`config_types` in `GET /api/plugins`, read off the
  manifest's `config`) instead of `typeof` on the current value. A
  `config_editable` key with no saved value yet was typed `"undefined"` and
  saved back as a string — a numeric setting silently became a string the
  first time it was set from the page — and an override hand-edited to the
  wrong type kept that wrong type on every later save.

- The `memory` tool's `search` no longer collapses under a large knowledge
  store. It duped every chunk scoring above the threshold into the guest's
  1 MiB arena and sorted at the end, although only `top_k` of them can ever
  be returned; once the arena ran out, the remaining hits were dropped
  through a bare `catch` with nothing said. It now keeps only the best
  `top_k` and copies a chunk's text only when it makes the cut. Scoring one
  chunk no longer allocates and frees an embedding buffer per record, and
  the similarity is a plain dot product (`hashEmbedInto` L2-normalizes every
  vector it writes, so the two norms it recomputed per chunk were both 1).
- `memory` `search` rejects a negative `top_k` or `dim` instead of taking the
  guest down: both were converted from the request's float straight to a
  `usize`, which is illegal behaviour on a negative value, and `top_k` was
  clamped nowhere at all so it also sized an unbounded allocation.
- `GET /api/files` caps a directory listing at 2000 entries and reports
  `truncated`. It statted, copied and serialized every name a directory held,
  so browsing to `.zig-cache/o` or `node_modules` in the Files view spent
  thousands of syscalls building a response no one could read; the view now
  says the folder holds more instead of presenting the first page as all of
  it.

- A goal loop resumed by `clanker serve` at startup now claims a steer slot,
  so it appears in `GET /api/goals`' `running` list and accepts steering.
  It previously ran invisibly: the board drew the goal as idle while the
  server spent its whole turn budget on it, and there was no way to steer it.
- A goal loop's terminal outcome now clears its in-flight marker in a write
  of its own, separate from the `active` compare-and-swap that moves the
  status. Bundled together, a goal moved off `active` by hand mid-loop had
  the whole patch refused and kept its in-flight marker forever, which would
  silently auto-resume a loop nobody started once the goal was `active` again.

- Each record store (`reports`, `research`, `rfc`, `adr`, `prd`) now states
  its status vocabulary once instead of twice. `prd` had already drifted:
  its listing recognised `Implemented` and `Partial`, which `prd status`
  refused to set. A listing also reads the Status line against that
  vocabulary in every store, so a decorated line (`**Decided.**`) no longer
  lists as `**Decided`.

- An empty string in a descriptor's `fs_prefixes` no longer grants a tool
  every file under the sandbox root. `fsPrefixAllows` matched `""` against
  every path and its `p.len == 0` boundary arm returned "allowed", so one
  stray entry was the whole root — the same defect an empty *list* was fixed
  for. Empty entries are now skipped (no authority), and
  `clanker plugins validate` reports one as an error instead of silently
  passing over it; write `"."` to ask for the whole root.
- A config file that exists and cannot be read is no longer an empty one.
  `GET /api/config/raw` returned an empty editor with `ok:true`, and
  `POST /api/config/table/set` / `.../remove` spliced their table into `""`
  and wrote that back, so one unreadable read replaced the operator's whole
  `config.local.toml` with a single table while reporting success. Only a
  genuinely absent file reads as empty now; every other failure answers 500
  and names the cause in the server log.
- `state/notifications.jsonl` likewise: the append is a read-modify-write of
  the whole log, and a read that failed for any reason other than the file
  being absent rewrote the ledger down to the one record being stored,
  dropping the delivery-id dedupe history with it. `POST /api/notify` now
  answers 500 instead.
- `clanker autoresearch` no longer overwrites a target file with just the
  patch fragment. A file that exists but cannot be read (past the 1 MiB cap,
  permissions, I/O) was staged as absent, so an append-shaped change built
  the staged copy from the fragment alone and a run that improved the metric
  wrote that fragment back over the real file. The proposal is refused
  instead.
- `clanker serve --proxy` no longer ends a truncated stream with a terminal
  event. A mid-stream read failure was silently swallowed and the synthetic
  `data: [DONE]` (or Anthropic terminal event) still went out, so the client
  read a cut-off answer as a complete one. Mid-stream failures are now logged
  with the provider and byte count, and the terminal event is withheld.

- `state/goals.json` joins the stores above: a file that exists and cannot be
  read back is no longer an empty goal list. `clanker run --goal <id>` used to
  report the goal not found (and `POST /api/run` answered 404) when the store
  was unreadable rather than the goal absent, and an auto-steered run silently
  dropped its steering. The read now names which of the two it was: the
  explicit form refuses, the HTTP form answers 500, and auto-steering still
  degrades to an unsteered run but says so.
- The REPL no longer loses a conversation without saying anything. Every
  failure on the exit-path save (a session id that will not mint, an invalid
  id, a failed write) was logged at `warn`, below the `error` threshold the
  REPL raises before taking the alt screen, so nothing reached the operator.
  A transcript that could not be fully assembled also used to be written
  anyway, overwriting the saved session with a shorter one; it now refuses
  rather than truncating.
- `/goal` in the REPL reports what it could not record. A failed `goal_add`
  or Kanban card creation was swallowed at every step, so the goal loop
  started with nothing on the board and no explanation. The run still starts;
  the transcript now carries the warning.
- `clanker mesh` gives up on a local `clanker serve` that accepts the
  connection and never answers. `std.http.Client` has no read timeout, so the
  command blocked forever with nothing printed; each call now runs under a 15s
  ceiling and reports the stall.
- Chat fan-out names an encode failure instead of returning quietly, and a
  staging copy that cannot list a directory says the staged tree is
  incomplete rather than letting the staged build fail as a missing file.
- A `state/` file that exists but cannot be read back is no longer treated as
  an empty one. `state/schedule.json`, `state/workspaces.json` and
  `state/room_meta.json` are each read-modify-write: every mutation loads the
  whole file, edits one record, and writes all of it back. Answering an I/O
  error or unparseable JSON with an empty list therefore did not degrade the
  next `clanker schedule add`, workspace `add`, or `clanker chat topic`/`pin`
  — it made that command persist the empty list, silently deleting every
  other entry and reporting success. Only a missing file now means empty;
  anything else refuses the write and names the file to fix. `clanker
  schedule list` likewise reports the unreadable store instead of printing an
  empty schedule.
- Room topics and pins no longer stop saving once `state/room_meta.json`
  outgrows 64 KiB. The whole file was serialised into a fixed stack frame, so
  past that every `clanker chat topic` and `clanker chat pin` failed
  `TooLarge` for good; the buffer is now sized by the content. Pins are also
  capped at 200 per room, oldest dropped first — they were the one chatroom
  structure with no bound, inside the file every metadata write rewrites
  whole.
- A chatroom log larger than 1 MiB no longer reads as an empty room. The
  writer trims the log to `chatrooms.max_history` entries and sizes its own
  read to that window, but the readers kept a fixed 1 MiB cap;
  `readFileAlloc` answers `error.StreamTooLong` rather than a short read,
  and each reader turned that into an empty result. Past roughly 250
  messages at the 4 KiB send cap — well inside the default 500-entry
  history — the agent inbox stopped surfacing peer messages, `clanker chat
  history` and `GET /api/chat/messages` returned nothing, `clanker chat
  rooms` and `GET /api/chat/rooms` listed no rooms, and the board's forward
  fold saw an empty log. All of them now read under the same cap the writer
  trims to, computed in one place.

- `POST /api/run` no longer replaces a session's whole history when it
  cannot read it. The handler loads the stored messages, appends the turn,
  and rewrites the file from that list, but every load failure was
  swallowed: an unreadable-but-present session file (permissions, a
  truncated write, an I/O error) started the request from an empty list and
  the save then deleted the conversation and reported success. Only
  `FileNotFound` now means "first turn"; any other read failure answers 500
  and leaves the file untouched, and an invalid session id answers 400.
  `clanker run --session` already drew that line.
- `POST /api/plugins/<name>/config` no longer wipes every other plugin's
  overrides when it cannot read `state/plugin_config.json`. The edit is a
  read-modify-write of the whole document, and an unreadable or unparseable
  file was treated as "no overrides yet", so the write replaced it with just
  the plugin being edited. A missing file still starts from empty; a read or
  parse failure answers 500 and changes nothing.
- `clanker janitor` no longer de-registers a live worktree when it runs out
  of memory mid-pass. `reconcile` rebuilds `state/worktrees.json` from the
  rows it decided to keep, and an allocation failure while collecting one
  dropped it silently, stranding the commits that worktree holds. A failed
  collection now leaves the registry exactly as it was, and says so.
- Session compaction no longer strands a tool result with no `tool_calls` to
  answer, which providers reject outright (OpenAI 400s on a `tool` message not
  preceded by `tool_calls`; Anthropic rejects an unmatched `tool_result`).
  `session.compactMessages` drops a prefix of the non-system messages, so the
  budget cutoff could land between an assistant message carrying the calls and
  the results answering it; the surviving results then led the history. It hit
  a resumed session on the turn it was compacted for (`clanker run --continue`,
  `--session`) and a REPL session on the launch after the one that saved it,
  and nothing downstream repaired it — `dropDanglingToolExchange` only cleans
  the *tail*. Leading tool results now go with the prefix that orphaned them,
  the invariant the agent loop's own compactor already guarded.
- The agent loop's compaction now declines when the walk back past tool results
  reaches the system prompt without finding a safe split, instead of *inserting*
  a summary at index 1: `replaceRange` with a zero-length range grew the history
  the pass was called to shrink, and left the tool result behind a synthetic
  user message that had issued no calls.
- The Vertex access-token exchange now runs under a wall-clock ceiling (10s).
  `std.http.Client` has no read timeout of its own, so a token endpoint that
  resolved, accepted the connection and then said nothing blocked forever, and
  this call is made *holding* the token cache's mutex via `lockUncancelable`:
  one wedged connection parked every Vertex caller in the process behind it,
  uncancellably. The chat call's own `request_timeout_ms` never got a chance to
  fire, because minting happens before the request it guards.
- `clanker schedule` no longer replaces the whole run ledger with a single
  record when it cannot read the existing one. `state/schedule/log.jsonl` was
  read with a limit equal to its own trim cap and every read error was treated
  as "no ledger yet", so a ledger that had grown past the cap was refused on
  read and then overwritten with the one new line, silently discarding the
  entire audit trail and reporting success. The read now allows headroom so the
  trim can bring an over-cap file back under it, and only `FileNotFound` counts
  as empty: any other error costs that one record, never the file.
- Workspace mutations (`add`, `remove`, root changes) no longer wipe the
  registry when `state/workspaces.json` is present but unreadable. Every read
  error read as an empty list, and those calls load, mutate and save the whole
  list, so the next mutation wrote a one-entry file over every registered
  workspace. Only `FileNotFound` is empty now; anything else is logged and
  surfaced, so the mutation refuses instead.
- Every HTTP fetch of a models listing now runs under a wall-clock ceiling, so
  a host that resolves, accepts the connection and then says nothing can no
  longer wedge the caller forever. `std.http.Client` has no read timeout of its
  own, and three call sites still went out unbounded: the models.dev catalog
  fetch (`clanker providers refresh`, `POST /api/catalog/refresh`, and the
  first-populate path of `GET /api/catalog`, which reached it *holding*
  `catalog_cache_mutex` and so took the catalog away from every later request
  in the process, not just its own) and `GET /api/providers/models`. The
  catalog fetch gets 30s; `GET /api/providers/models` gets the same
  `check_timeout_seconds` / `agent.provider_check_timeout_seconds` budget the
  Models view's live listing already used. Failures now name their cause
  (`Timeout` rather than a collapsed "did not answer"), so
  `clanker providers refresh` and the serve log say which one it was.
- Record search matches every word of a multi-word query instead of the query
  as one exact substring, so `clanker reports search "concurrent sessions"`
  now finds
  `docs/runbooks/concurrent-agent-sessions-on-one-checkout.md`, which says both
  words on different lines and which the old matching answered "no report or
  runbook mentions it" for. A `"quoted phrase"` still asks for the adjacent
  form, and a one-word query is unchanged. Shared by all five stores
  (`reports`, `rfc`, `adr`, `prd`, `research`), so the CLI, the HTTP endpoints
  and the agent tools all inherit it.
- A `[[peers]]` entry that does not answer no longer ends an ordinary command
  in a memory leak trace, and the backoff it records is no longer read back out
  of a freed arena. The per-peer chat cooldown table is process-lifetime state
  with one slot per peer, so it is a fixed-size table that copies the peer name
  rather than a heap list borrowing the name out of the request that filled it.
- `clanker commit` no longer reports success when it could not put the index
  back. The restoring `git read-tree` discarded the error from the call itself
  and only inspected the stderr it wrote, so a read-tree that never ran left
  the half-built index the routine exists to avoid and said nothing. The
  restore failure is now reported whether or not the commits went through.
- `state/autolearn.jsonl` and `state/reasoning.jsonl` say so when a record is
  dropped. Both append paths logged a failed open and then discarded every
  error after it, so a full disk or a revoked permission lost records while the
  run looked healthy. All three state logs now share one appender
  (`src/util/append_line.zig`) that returns its error.
- `clanker mesh join` no longer leaks a socket per failed handshake. Only the
  longhand failure branches closed the connection; a short allocation or a peer
  frame that was malformed or over `mesh.max_frame` returned past them. A peer
  is also registered only once its reader thread owns the descriptor.
- `clanker serve` and the mesh listener log when a socket read timeout could
  not be set, instead of falling back to unbounded reads silently: 64 such
  connections exhaust the connection threads and stop the server accepting.

- `clanker stats` and `GET /api/stats` no longer stop working once enough
  models have been used. The response was assembled in a fixed 64 KiB buffer
  while the list it holds has one row per (provider, model) pair ever
  recorded, so past roughly 150 pairs the write overflowed and `ck_stats`
  answered `too_large` -- the whole surface went from working to erroring on
  a threshold nothing announced. The body now grows to fit.
- `clanker stats` no longer reports zero usage when the log is over its cap.
  The cap is enforced by the *next* append, so `state/token_stats.jsonl`
  legitimately sits above it between the write that crosses it and the write
  that trims it; the reader allowed no such headroom, failed on that file,
  and answered "no records", which reads as a fresh install. Readers now
  allow the same slack the trimmer already did, and a read that fails for any
  reason other than a missing file is logged instead of being reported as no
  usage.
- A sandboxed tool's HTTP request (`ck_http`, so `web_fetch` and every other
  network-granted tool) now runs under a 60s wall-clock ceiling instead of
  waiting forever. `std.http.Client` has no read timeout, so an allowlisted
  host that completed the TCP handshake and then sent nothing blocked the
  agent's turn indefinitely, with no error for the run to classify and
  nothing in the log; the connection is now shut down the way the LLM client
  already rescues a wedged completion, and the timeout is logged with the URL.
- A sandboxed tool's failed HTTP request now says why. Every failure --
  DNS, TLS, refused connection, a body past `max_http_bytes` -- collapsed
  into the same unlogged `network` code, so an on-call operator saw one
  indistinguishable error for four different causes. The transport failure
  is now logged with its cause and an oversized response reports `too_large`
  rather than `network`.
- `clanker stats`' log trim no longer fails silently. Every other failure on
  the token-stats append path was logged; a trim that kept failing left
  `state/token_stats.jsonl` growing past its cap with nothing reporting it.
- Each agent turn now sends the model's configured `max_tokens` as the
  completion grant. `llmChat` and the streaming path used to send
  `agent.max_tokens_per_turn` (default 4096), which is the per-turn
  input/compaction floor. On a reasoning model those 4096 tokens were
  spent on `reasoning_content`, the final reply arrived
  `finish_reason: length` with empty content, and the run died
  `AnswerTruncatedToEmpty` (escalation `run-1787011404`,
  `deepseek-v4-pro` configured at 32768).
- A `ck_exec` result whose stdout or stderr exceeds the keep budget
  (`56 KiB` / `8 KiB`) now carries its truncation `note` as a JSON
  string. `Stringify.print` was writing the sentence as raw text, so the
  object did not parse; `repo_search` then handed the blob back and the
  agent warned that the tool returned malformed JSON (escalation
  `run-1787001820`, query `repair`, 65148 bytes).
- The provider fallback chain skips a configured name whose credentials
  are missing, the same `unconfiguredReason` gate TUI `/model` already
  uses. A DeepSeek stream `ReadFailed` used to then try `openai` and die
  `MissingApiKey` even though `OPENAI_API_KEY` was unset.
- The `recent_commits` host test parses the tool's JSON and asserts the
  `text` field has no raw newline. Searching the serialized JSON for the
  two-byte sequence backslash-n also matched a subject that literally
  mentioned `\n` (improve-self commit `83784944`), so `zig build test`
  failed on a healthy tool.

- An atomic write to a symlinked path no longer replaces the symlink with a
  private regular file. The write is a temp file plus a rename, and a rename
  lands on the *link itself*, so every later write went somewhere no other
  reader looks; the destination's link target is now resolved first and the
  rename lands on that. This is what detached each `clanker improve-self`
  worktree's `state/improvements.jsonl` from the checkout's ledger: the link
  was made correctly, the first whole-file rewrite replaced it, and the
  improvements recorded afterwards were discarded with the worktree, so the
  loop could re-propose ideas it had already rejected. The same worktree's
  `config.local.toml` is linked the same way and had the same defect.
  Directory symlinks were never affected, which is why a `state -> …` link to
  durable storage kept working.
- `clanker commit --yes` no longer auto-applies the guest's fallback plan.
  When the grouping call fails or its reply is unusable (a reasoning model
  can spend the whole `max_tokens` grant on its trace and truncate the plan
  JSON), smart_commit falls back to one generic `chore: update working
  tree` commit; that fallback is now marked `degraded` in the reply, and
  `--yes` refuses it with a nonzero exit and the diff still staged instead
  of writing a commit nobody approved. Interactive confirmation can still
  accept it, with the note on screen. The smart_commit grant also rises
  8192 → 16384 so the ceiling is harder to hit in the first place.
- A compare-and-swap lock is now named for the target *file* rather than
  for the text that named it, so two writers to one file cannot each take
  a lock of their own. `ck_fs_write_if` hashed the joined path string, and
  one file is spelled several ways: `./state/goals.json` under the default
  `agent.sandbox_root`, `/abs/checkout/state/goals.json` under an isolated
  run's `shared_root`, and the guest's own path under an absolute
  `fs_prefixes` grant. Each spelling got its own lock inode, so an
  isolated run and the checkout both passed the hash compare and both
  wrote, losing the earlier write — the outcome the compare-and-swap
  exists to refuse. The name now hashes the target with its directory part
  resolved, which is also what makes two checkouts sharing one `state/`
  independent rather than merely uncollided. The sidecar this replaced
  could not split that way: every spelling named one file on disk.
- Compare-and-swap lock files no longer accumulate in a state directory
  they have nothing to do with. The lock directory resolved against the
  process cwd while the target resolved against the sandbox root, so a
  sandbox rooted in a test's tmp tree wrote a permanent lock file into the
  operator's real `state/locks` — 328 of the 387 files there on
  2026-08-17 named a `.zig-cache/tmp` target. It now resolves against the
  run's own root (the checkout's `shared_root` when there is one, since
  that is the tree an isolated run shares `state/` with) and honours
  `state_base_dir`, so a throwaway tree's locks die with it. What remains
  in a real `state/locks` is one file per document ever CAS-written, which
  is re-acquired rather than added to.
- The 12h lock sweep now happens on its own. ADR 0031 said `state/locks`
  was swept, but the only sweeper was `clanker janitor`, which reports by
  default and deletes with `--yes` — and nothing in clanker fires on its
  own (ADR 0008), so on a host with no cron entry for
  `clanker schedule run-due` the directory grew forever. `ck_fs_write_if`
  now sweeps it: the code that creates lock files removes the ones nothing
  will reuse, which adds no daemon and no scheduling thread. A pass runs at
  most hourly, paced by the mtime of a `.swept` marker in the directory so
  every write does not walk it, and it deletes at most 512 files per pass.
  A candidate is opened with `lock_nonblocking` first and skipped if
  `error.WouldBlock` says someone holds it — the record dates the last
  acquisition, not a live hold, so age alone must never license the delete
  — and the unlink happens while holding the lock so nothing can take it in
  between. The window lives in one place, `cas_lock_record.keep_ms`, read
  by this pass and by the `janitor` guest. Lock files written under the old
  name are orphans from this release and age out through the same sweep.
- A lock file carrying no record at all is swept too, on its mtime, once it
  has gone untouched for longer than the sweep interval. Retention reads the
  timestamp out of the holder record and treats one it cannot parse as
  unknown rather than old — right for a garbage record, which must not date
  to 1970 and take live locks with it, but it left a file with *no* record
  invisible to every sweeper and accumulating without limit. Zero length is
  the discriminator and is deliberately narrower than "unparseable": a live
  acquisition is zero-byte only between creating its lock file and writing
  the record, and it holds the lock across both, so the `lock_nonblocking`
  probe already refuses that case.
- A goal loop no longer dies on a single failed turn. A turn that errors
  (for example a completion whose whole token grant is spent on
  reasoning, `AnswerTruncatedToEmpty`) used to terminate the loop and
  discard the run's context; it now counts as a failed turn — the next
  turn is told the error and to re-check state before redoing work — and
  only three consecutive failures block the goal. An evaluator error is
  treated as a conservative continue, matching how unreadable evaluator
  output was already handled.
- Tool-result spilling no longer reloads the `spill` WASM guest and
  rewrites the same file on every agent iteration. Pruning is
  request-only, so the pruned copy carrying the locator is discarded
  after each request and the same oversized result is re-pruned from the
  pristine history next iteration; the spill id is a content hash, so
  every one of those writes wrote bytes already on disk. Ids written in a
  run are now remembered, and the guest is loaded only when there is
  something new to write. Locators are still applied every iteration —
  they are what the request copy carries.

- Resizing the terminal during `clanker repl` no longer aborts the
  process and wrecks the terminal. vaxis ran its winsize callbacks
  inside the SIGWINCH handler, and those callbacks use `std.Io`; a
  `std.Io` call from a signal that interrupted an `Io.Threaded` pool
  thread mid-syscall hits `.blocked => unreachable`, and the read thread
  sits in `readv` on the tty for the whole run, so it is the thread the
  signal lands on. SIGWINCH now writes one byte to a self-pipe and a
  plain thread runs the callbacks in normal context. Measured on a pty
  harness: the old build aborted between 246 and 1594 resizes, the new
  one survives 5000, and resizes are still applied (the app redraws at
  each new geometry — bursts coalesce, none are lost).
  ([bug](docs/reports/bugs/2026-08-17-tui-resize-crash-sigwinch-in-signal-handler.md))
- A panic anywhere in `clanker repl` now leaves the terminal usable.
  `vaxis.recover()` wrote the reset through a buffered `std.Io` writer,
  so a panic raised *by* `std.Io` was raised again by the recovery
  itself, from inside the panic handler, recursing until the stack
  overflowed — 2 MB of trace, 3336 repeated frames, and not one of the
  four reset sequences delivered, leaving raw mode, the alt-screen and
  mouse tracking all still on with the panic message invisible inside
  the alt-screen. `recover()` now uses raw `write(2)` plus `tcsetattr`,
  and `handlePanic` claims the reset once so a panic during recovery
  falls through to `std.debug.defaultPanic`. Same crash now prints three
  frames and hands the terminal back.
- `clanker autolearn --model <reasoning model>` no longer fails with
  "synthesizer returned an empty section". `max_tokens` bounds output,
  and on a reasoning model reasoning *is* output, so the 2500-token grant
  sized for the section was spent entirely on `reasoning_content`: the
  provider answered 200 with empty `content` and `finish_reason: length`.
  The grant is now 16000, and `ck_llm` logs why any completion came back
  empty — a truncated reasoning spend, a truncation with no reasoning, or
  a model that simply answered nothing — instead of handing every guest
  an indistinguishable empty string. The deterministic Autolearn section
  was always written before the synthesis pass ran, so a failing run
  still updated `docs/ROADMAP.md`.
- Every other tool that reaches a model through `ck_llm` is now budgeted
  for a reasoning model too, not just `autolearn`. `thinking`, `advisor`,
  `compare`, `arena`, `chain`, `mutate`, `translate` and `smart_commit`
  each granted what their answer needed and nothing for the reasoning
  that precedes it, so on a thinking model each returned empty content.
  The two fail-open ones failed silently: the effort classifier asked for
  5 tokens — one word — and got `''` back on every call, so `auto_thinking`
  had been resolving to `medium` for every turn of every run, and the
  post-turn advisor's 256 never parsed as a note. Each grant is now its
  content budget plus a 4096-token reasoning headroom
  (`tools/zig/llm_budget.zig`), and `toolDescriptorGate` fails any
  `"llm": true` descriptor granting less, so a new tool cannot
  reintroduce it. Measured on `deepseek-v4-pro`: the classifier prompt
  returns `''` at the old grant and `xhigh` at the new one, spending 95
  tokens of it — the grant is a ceiling, not a spend, so this does not
  make a non-reasoning model cost more.
  `providers` is deliberately unchanged: its liveness ping asks for one
  token and never reads the completion. `rlm`, `subagent` and `swarm`
  reach a model through `ck_subagent`/`ck_swarm`, which the harness
  budgets, not through this grant
  (docs/reports/bugs/2026-08-17-ck-llm-grant-spent-on-reasoning.md).
- Scrolling in `clanker repl` can now reach the messages above an expanded
  reply. The scroll guards, the anchor floor, the search jump, and the
  scrollbar all measured the transcript in *lines* against a screen
  measured in *rows*; an expanded fold's header row and any wrapped line
  broke that equivalence, so a reply taller than the screen either
  disabled scrolling entirely (tall terminal: overflow in rows, "fits" in
  lines) or stranded the window partway with the earliest lines
  unreachable. Every scroll bound now comes from a wrap- and fold-aware
  row walk
  (docs/reports/bugs/2026-08-17-scroll-cannot-reach-above-expanded-reply.md).
  Found alongside: the width used to judge whether a reply folds was never
  recorded, so foldability had always been judged at an 80-column
  fallback; it now follows the drawn width.
- `clanker run` no longer exits 0 with nothing on stdout when the final
  reply is cut at the completion-token cap before any text arrives: the
  run now fails with an error naming the limit, and a truncated but
  non-empty final answer is returned with a loud warning
  (docs/reports/bugs/2026-08-17-run-reports-success-on-empty-length-stop.md).
- An expanded reply fold in `clanker repl` no longer shows a stray `›` on
  its first body line. The turn arrow marks where a reply's prose begins,
  but a folded reply's `▾ reply` header already does that, so the arrow
  under it read as a prompt marker; a reply now drops the arrow when it
  folds and keeps it when it stays unfolded
  (docs/reports/bugs/2026-08-17-fold-first-line-keeps-turn-arrow.md).
- Scrolling in `clanker repl` now advances through a fully expanded fold.
  The layout treated a fold as an atomic block in every state, so with the
  anchor anywhere inside an expanded reply taller than the screen, every
  wheel notch or PgDn re-rendered the same frame (pinned at the header)
  until the anchor passed the whole reply, then jumped past it. An open
  fold is now measured per-line, exactly as it is drawn; the block remains
  atomic only while collapsed or animating
  (docs/reports/bugs/2026-08-17-expanded-fold-cannot-be-scrolled-through.md).
- `ck_fs_write_if` no longer creates the target's parent directories on a
  hash mismatch. The lock used to live inside that directory, so the
  directories had to exist before the compare; an ordinary contention
  refusal therefore left a directory tree behind for a file it never
  wrote. Parents are now created after the compare.
- A long reply in `clanker repl` can be folded back in after being expanded.
  The `▸ reply, N more lines` header is the fold's only toggle, and the draw
  loop stopped drawing it (and registering its click target) once the reply
  was fully open, so expansion was a one-way door. The header now persists as
  `▾ reply` while open and clicking it collapses the reply again; this also
  removes a one-row bottom-alignment error on expanded replies, whose header
  row the layout counted but the draw never drew
  (docs/reports/bugs/2026-08-17-fold-header-vanishes-when-expanded.md).
- `clanker commit` now writes the plan it previewed. It called `smart_commit`
  twice — a dry run for the preview, then an independent apply — and each call
  asked the model to group the diff again, so the messages and the grouping
  that landed could differ from the ones just confirmed. Observed on a ten-file
  diff whose second reply was truncated at the tool's token grant: an approved
  `fix(smart_commit): …` plan was committed as one
  `chore: update working tree`. The confirmed plan is now handed to the write
  through a new `commits` input on `smart_commit`, which writes it as given and
  refuses any file the current diff does not hold. One grouping call per
  `clanker commit` instead of two, so runs are also cheaper.
- `clanker commit` in the default `staged` scope now commits the staged
  content, not the working-tree copy. It staged each group's files with
  `git add` and then committed them by pathspec, and both of those take the
  working-tree copy — so an index narrowed to one session's hunks (what
  `docs/runbooks/concurrent-agent-sessions-on-one-checkout.md` tells a session
  to do on a shared file) was silently widened with the rest of the file,
  including another session's half-finished edits, and what landed was not
  what the dry run previewed. Each group's commit is now built in the index
  from the staged state, so unstaged edits stay unstaged; the index is put
  back afterwards, including after a failure. `clanker commit --all` is
  unchanged, since taking the working tree is the point of that scope.
  each group's files and then ran a bare `git commit`, which commits the whole
  index — so anything staged before the verb ran was swept into the first
  group's commit and every later group found nothing left to commit. Each
  group is now committed with a pathspec, leaving the rest of the index alone.
  The condition needed something staged up front, which is what the
  concurrent-sessions runbook asks a session to do; `clanker commit --all` on
  a clean index was unaffected.
- A `git` command that `clanker commit` runs and that fails is now a refusal
  naming git's stderr. The exit status arrives inside the sandbox's exec
  reply rather than as an error, and the result was discarded, so a
  `git commit` with nothing to commit was still counted in the
  "committed N commit(s)" line.
- `clanker serve` no longer logs every completed `GET /api/events` at ERROR,
  nor counts it as a server error. The SSE handler writes its own `200 OK`
  rather than going through the shared responder, and it did not report that
  status back, so each finished subscription was logged with `status=0` and
  added to `http.errors_total` in `GET /api/metrics` — two per web UI page
  load, which made the instance's own health number unusable.
- A `GET /api/events` subscriber whose client has gone now releases its
  subscriber slot and connection thread immediately instead of at the next
  write. On an idle bus the first write is the 15-second keepalive ping, so
  dead subscriptions accumulated over that window against the 32-subscriber
  and 64-connection ceilings; a browser that reloads often could be answered
  `503 too many live subscribers`.

- The web UI's Activity view shows every action the board recorded, not only
  the `log` ones. A card's `log` array is written by exactly one action —
  `log` — so adding, moving, claiming, closing or archiving a card produced
  no row, and a board being actively worked on read as idle; the view's own
  empty state told the reader to move a card, which was one of the actions it
  could not show. The timeline is now merged from the card logs and the board
  room's action messages, because neither feed is complete alone: the logs
  outlive the room's history window, and the room is the only record of every
  other action. On one board this went from 23 entries ending 2026-08-14 to
  65 ending 2026-08-16
  (docs/reports/bugs/2026-08-17-activity-view-shows-only-log-actions.md).
- `clanker janitor` now sweeps the graphs of nested runs. Its predicate
  matched only `run-*.json`, while a sub-agent run writes
  `sub-<unix nanoseconds>.json` to the same directory, so those graphs were
  outside both the newest-200 retention and the check made before deleting —
  they accumulated for good and could not be removed even when named. A
  directory of 208 graphs reported nothing to reclaim because only 187 of
  them were `run-`; it now reports the 8 beyond the newest 200. The predicate
  also now requires a parsable timestamp, so a hand-made `run-notes.json` is
  left alone
  (docs/reports/bugs/2026-08-17-janitor-never-prunes-sub-run-graphs.md).
- Typing `failed` in the web UI's Runs filter no longer throws. The filter's
  failure test read `nodes` as the node array of a whole graph, but the run
  listing sends `nodes` as a count, so it threw a `TypeError` on the first
  run with any steps. It could never have matched either, because the listing
  carried no failure signal at all; it now does (see Added)
  (docs/reports/bugs/2026-08-17-runs-filter-failed-keyword-throws.md).
- Shift+Enter in `clanker repl` inserts a line break instead of spraying
  `warning(vaxis_parser): unhandled ss3: 4d` over the screen. Konsole's
  default keytab sends Shift+Return as `ESC O M`, which the vendored vaxis
  parser dropped (now mapped to keypad Enter by
  `patches/vaxis-ss3-keypad-enter.patch`); terminals speaking the kitty
  keyboard protocol report the chord as Enter+Shift and land in the same
  handler. The composer grows one row per line, each line renders on its own
  row, and the submitted task carries real newlines, echoed into the
  transcript as one row per line. Up/Down move the cursor between draft
  lines — which also scrolls a draft taller than the box, since the box
  follows the cursor's line — and fall through to history recall at the
  first/last line; the mouse wheel does the same when the pointer is over
  the input box. Mouse drag now selects inside the input box too (it was
  transcript-only, and Konsole intercepts the Ctrl+Shift+C fallback), with
  the same copy-on-release. Multi-line pastes (bracketed and Ctrl+Shift+V)
  keep their line structure instead of being folded to spaces, and history
  recall restores it. Documented in the repl keys help
  (docs/reports/investigations/2026-08-17-tui-shift-enter-ss3-unhandled.md).
- `std.log` output from vendored dependencies (vaxis included) is routed
  through clanker's leveled logger instead of std's raw stderr handler, so
  it can no longer paint over the repl's alt-screen and follows the same
  one-line format and runtime threshold everywhere else.
- The web UI's run history and `clanker graph` no longer show months-old
  sub-agent runs as the newest ones. `state/runs/` holds top-level runs as
  `run-<unix seconds>` and nested ones as `sub-<unix nanoseconds>`, and both
  listings ordered the raw filenames, where every `sub-` sorts after every
  `run-`. The newest-50 page was therefore filled with the oldest sub-runs, so
  the System view's history panel and the Runs picker's default selection both
  opened on a run from days earlier. Listings now order by the timestamp in the
  id, so the two id shapes interleave chronologically; `clanker janitor`'s
  newest-200 retention uses the same order
  (docs/reports/investigations/2026-08-17-web-ui-run-history-stale.md).
- `clanker commit` no longer collapses a describable staged diff into one
  generic `chore: update working tree` commit: the `smart_commit` descriptor
  now grants `ck_llm` 4096 completion tokens (the 1024 default truncated the
  grouping reply mid-JSON), and when the guest does fall back it says why in
  the plan's note instead of failing silently
  (docs/reports/bugs/2026-08-16-smart-commit-generic-message.md).
- The `zig_std` tool's host call (`ck_std_api`) no longer leaks the
  PATH-resolved `rg` path on every symbol lookup; debug builds printed one
  DebugAllocator leak trace per lookup at shutdown
  (docs/reports/bugs/2026-08-17-resolveexecpath-candidate-leak.md).
- `clanker repl` copy (mouse-drag release and Ctrl-Shift-C) now also pipes
  the text into the host clipboard tool (`wl-copy`, `xclip`, `xsel`, or
  `pbcopy`, chosen from the desktop session) as a fallback to OSC 52, so a
  terminal that ignores OSC 52 clipboard writes still receives the copy.
  The keys help documents that Shift+drag uses the terminal's own selection
  and that the hosting terminal may intercept Ctrl-Shift-C.
- `agent.sandbox_follow_symlinks` now also applies when a turn issues two or
  more tool calls. The parallel tool path builds its own sandbox and omitted
  the flag, so symlinked granted paths (`state/`, `.local`) were still
  refused there while single-call turns worked.
- The `file_ops` tool can now reach `zig-out/gate-failure.txt`, so a model
  can inspect why a gate run failed instead of being refused by sandbox
  policy.
- `clanker autolearn` no longer fails with "no observations to synthesize"
  (with `--model`) or silently aggregates nothing (without) once
  `state/autolearn.jsonl` exceeds 1 MiB. The guest read the whole log with a
  single `ck_fs_read`, which returns TooLarge past the 1 MiB host arena, and
  a `catch null` turned that into an empty log. It now tails the newest
  256 KiB via `ck_fs_read_range`, like the `reasoning` and `improve_history`
  guests.
- TUI: Ctrl+C is no longer swallowed while the model/theme picker, command
  palette (Ctrl+P), or transcript search (Ctrl+R) is open. It now closes the
  modal like Escape, and with a turn streaming it also interrupts the turn —
  previously those two modals consumed every unmatched key, so a streaming
  turn could not be stopped until the modal was dismissed by hand. The ask
  modal already handled this.
- `clanker commit` works again. It called the `smart_commit` guest through a
  helper that wraps its argument as `{"args": "<string>"}` and requires a
  `text` field in the reply; the guest emits neither, so the verb always
  failed with "the internal tool returned unreadable output" — after paying
  for the grouping model call — and never received `dry_run` or `scope`, which
  made the post-confirmation write a second dry run that reported success.
  The command now sends a structured body and renders the reply host-side
  through `commit_logic.renderPlan`, with different wording for a proposal and
  an applied commit so it cannot claim a write it did not make.
- `improve-self` reclaims its own worktree when a run promotes nothing.
  `cleanup` used to keep every unmerged worktree "for manual recovery",
  but the `merged` flag is only ever set by the promotion path, so a run
  that promoted nothing left behind a worktree whose branch was
  byte-identical to its base. Those accumulated indefinitely and
  `clanker janitor` will not remove them. `cleanup` now asks git whether
  the branch holds commits the base lacks, and keeps the worktree only
  when it does.
- `improve-self` folds commits made inside its worktree outside the
  promotion path back into the base branch at the end of a run, instead
  of stranding them on an abandoned branch. Conditioned on a fully
  passing final gate — the same bar a promotion clears — and on
  `agent.git_commit`; a run that ends on a failing gate still keeps its
  worktree for manual recovery.
- Lifecycle hooks that never read stdin (`printf`, `echo`) no longer fail
  the hook when the child exits before the payload write finishes. The
  decision on stdout still applies.
- `GET /api/goals` no longer 500s on a valid store. The list guest wrote
  `"goals"` then the array without a colon (`{"ok":true,"goals"[...]}`),
  so the HTTP handler rejected it as bad JSON.
- Plugin `app.js` / `app.css` responses are logged as 200. The handler
  already sent 200 but never set `request_status`, so every load looked
  like a status-0 error.
- `GET /webui/core/slash.js` no longer serves `app.js`. The slash module
  was on the asset list but reused `app.js`'s render/gzip slot, so a
  gzip client executed `app.js` at the slash URL and then requested
  `/webui/core/core/*.js`. Each first-party module now has its own
  cache kind; the default slot is only `app.js`.
- A run can no longer spend itself compacting a history it cannot shrink.
  Compaction preserves the system message and the last six messages, so when
  those alone exceeded `agent.max_history_tokens` it was asked to compact on
  every iteration and freed nothing on any of them — a run seen doing this past
  iteration 173, printing throughout, was making no progress at all. The
  threshold is now lifted for the run when it falls below what compaction cannot
  remove (with headroom, never past what the model's window allows) and says so
  once; a run that still needs to compact five iterations in a row ends with
  `CompactionStalled`, reported as an outcome with partial work rather than a
  crash, naming both the configured cap and what the model's window leaves
  compaction, since raising the cap only helps when the model has room. The
  16000 default is unchanged and is still small for a large-window model —
  `docs/configuration.md` and a new
  `docs/runbooks/agent-run-compaction-thrash.md` cover setting it.

- The compaction summary no longer fails on every compaction on a thinking
  model. Its 512-token budget was the combined allowance for reasoning and
  answer, and reasoning runs first, so a real transcript spent the whole budget
  before a single content token: the LLM summary was replaced by the extractive
  fallback every time, at the price of a round trip each. The call now asks for
  a budget that fits both and the least reasoning the model will do, uses the
  model's own reasoning text when content comes back empty, distinguishes a
  summary truncated at the budget from an empty one, and stops asking after two
  failures in a run rather than paying for the same failure per compaction.

- HTTP API status codes now distinguish client mistakes from missing
  resources. Tool-backed routes (`/api/board`, `/api/knowledge`,
  `/api/prompts`, `/api/compare`, `/api/arena`) map `no such …` / `not
  found` refusals to 404 instead of 400. `POST /api/notify` with unreadable
  JSON is 400, not 500. `POST /api/sessions` without `import_chat` is 400
  instead of listing chats; `DELETE /api/sessions` is 405. A query string
  is no longer treated as part of a session, run, log, or knowledge id.
  Chat edit/delete/react answer 404 for a missing message and 403 when
  the caller is not the sender (reacting to a missing message used to
  look like a successful un-react). `GET /api/files` on a missing
  directory is 404 instead of silently listing the workspace root. A
  malformed body on `POST /api/compare/<id>` or `POST /api/prompts` is
  400, not 405.
- Web UI ES modules no longer 404 as `/webui/~tag/core/core/…`. Two
  stacked bugs: `run-metrics.js` reused `app.js`'s gzip slot, so a gzip
  client received `app.js` at the run-metrics URL and then resolved
  `./core/utils.js` under `/core/`; and the import map prefix `/webui/`
  also matched already-tagged URLs. `app.js` never ran, so the page was
  a rail with an empty main column.
- The model picker sat under PatternFly's main column (`z-index: 100`)
  so clicking the model chip opened a panel nobody could see.
- `GET /webui/` (trailing slash) serves the same HTML as `/webui`.
- Opening the phone rail no longer focus-scrolls Work (Chat/Board) off
  the top of the drawer. Picking a section closes the drawer.
- Rooms `#chat-log` is no longer a live region. New messages are
  announced once through `#chat-status`. Theme is a picker, not an
  11-click cycle. Channel list first paint says Loading channels.
- Phone suggestions and attachment remove are 44px. Fleet/Arena canvas
  and mesh lamps read computed theme tokens only. `HEAD /webui` returns
  the same headers as GET with an empty body. Health tiles use a lamp
  dome instead of a left-edge tab.
- System `#progress-log` is no longer a live region (status goes through
  `#progress-status`). The header model chip is not live either. The
  Runs graph flushes layout once, then reads node heights.
- Chat run metrics tick every frame and update tokens, cache and tok/s
  mid-turn from stream `usage` events plus a live output estimate.
- Isolated `clanker run` now provisions a checkout `state/` path that is a
  symlink to shared durable storage. Previously Zig reported `NotDir` before
  any shared paths were linked, leaving host-side state private to the
  worktree while sandboxed tools used the checkout state.
- Board no longer paints the leftover `#card-form` Add control. PatternFly
  `display: grid` on `.pf-v6-c-form` was beating the UA `[hidden]` rule;
  the form stays in the tree for the board module but stays hidden.
- Unmarked buttons (plugin filenames, crumbs, `#card-add`) are no longer
  styled as the accent Run pill. That look is `button.primary` and `#submit`
  only.
- Empty Chat hides Fork/Rename/Archive/Delete and find until a turn exists.
  Plan, Research, Long run, and Isolated worktree sit in one Run shape
  control. Submit is labeled Run.
- Board filters fold behind “Filter cards”; Only mine is a single checkbox.
  Creating a goal says it saves a Backlog card and does not start a run.
- Rooms’ selected channel is a cabinet lamp on surface-2, not a Slack
  accent slab. Board header is a plate, not a tinted Trello bar.
- Files ships on when `state/webui_plugins.json` is missing, and its
  toolbar uses Hidden / Refresh / Close.

- A status change now carries the store's README inventory with it, in the
  `research`, `rfc` and `reports` tools alike. Previously only `create` ever
  wrote the inventory's copy of the status, so every research note stayed
  `Draft` and every RFC stayed `Draft` however often its own status moved, and
  the reports inventory listed resolved bugs as `Open` indefinitely. All three
  now share one helper, and each reports whether the index write landed.

- `HEAD` on an `/api` route answers what the `GET` answers, minus the body,
  instead of 404ing and closing the connection. Every `/api` predicate in the
  route chain compared the method to `GET` literally — only the `/webui`
  routes went through the GET-or-HEAD predicate — so `HEAD /api/status` fell
  past the whole chain to the terminal 404, and the keep-alive expression had
  the same asymmetry on its two halves, so a client sweeping routes with
  `HEAD` also paid a TCP handshake per probe. A `HEAD` is now routed as the
  `GET` it mirrors, once, before the chain; the responders already suppressed
  the body, and the completion log line still records the real method. Routes
  that dispatch on the method inside their handler (`/api/board`,
  `/api/sessions`, `/api/records/*`) answer a `HEAD` from their read branch for
  the same reason. `GET /api/events` is the one exception and still 404s a
  `HEAD`: an SSE stream has no fixed body to describe, and routing a `HEAD`
  there would open a stream the client is waiting for headers from. Write
  routes are unaffected — the rewrite makes a `HEAD` read-shaped, never
  write-shaped, so `HEAD /api/run` is still a 404.

- `clanker serve` records the connection-limit 503. A saturation refusal is
  answered on the accept thread, outside the request handler where the metric
  and log work lives, so it incremented no counter and wrote no line: the one
  load condition an operator greps `/api/metrics` for was the one the server did
  not record. It now counts as a request and a server error (503 is a 5xx),
  logs a warning naming the limit, and carries its own `X-Request-ID` instead of
  the accept thread's last one. It also no longer inherits the previous
  request's HEAD or keep-alive state, which could make it declare a
  `Content-Length` it did not send or promise to reuse a socket closed on the
  next line. Separately, when the server falls back to serving a connection on
  the accept thread (it cannot spawn a thread), that connection now gets one
  request rather than up to a hundred — it had been holding the listener for the
  whole keep-alive budget, during the overload that caused the fallback.

  Not fixed, and filed: a saturation refusal is delivered over a reset
  connection, because that path never reads the request. The body can be lost.

- Sandboxed tools can read an HTTP response header. `ck_http` returned the body
  and nothing else, so no guest could see `Link`, `ETag`, `X-RateLimit-Reset` or
  `Retry-After` however it was written — pagination past the first page, ETag
  revalidation and a rate-limit reset time were unbuildable rather than unbuilt.
  The new `ck_http_ex` takes the same arguments and answers
  `{"status":N,"headers":{...},"body":"..."}`, so the status arrives with the
  body instead of through a second call that can be forgotten, and an
  allowlisted set of response headers comes with it (`link`, `etag`,
  `last-modified`, `retry-after`, `content-type`, `x-ratelimit-*`). The set is
  fixed host-side and each value is capped, because a response header is
  attacker-controlled text: `Set-Cookie` and the rest do not reach a guest.
  `ck_http` is unchanged, so no existing tool's behaviour moves.

  First use: `gh_read`'s rate-limit error now says when the limit resets
  (`GitHub rate limit exhausted; resets at 2026-08-24T11:43:36Z`), which was
  the one PRD 0019 criterion that could not be met at all. `Link`-based
  pagination and an ETag cache are now buildable and still unbuilt.

## [0.1.0] - 2026-08-14

### Added

- Initial CLI, REPL, HTTP, MCP, peer, and sandboxed WASM tool surfaces.
- Plugin manifest SDK: `manifest_version` in `*.tool.json`, a validator
  (`clanker plugins validate`), a scaffolder (`clanker plugins new <name>`), and
  a written field reference at [docs/manifest.md](docs/manifest.md). A manifest
  whose `wasm` is a bare filename now resolves beside its own manifest, so a
  `{name.tool.json, name.wasm}` directory is a portable plugin.
- Optional per-provider `auth` key (`api_key` / `oauth_static` /
  `oauth_refresh`), selecting how a credential is acquired independently of the
  provider's `kind`. Unset keeps the existing auto-detection, so no existing
  config changes meaning.
- `clanker serve`'s listener can now be set without flags, for a service file
  or a container: a `[serve]` table (`host`, `webui_port`, `serve_as`) and the
  `CLANKER_HOST` / `CLANKER_WEBUI_PORT` environment variables. Precedence is
  config < environment < flags.
- `agent.tools_dir` accepts a list of directories as well as a string, so a
  third-party plugin can live beside the built-in tools instead of replacing
  them. Later-listed wins on a name collision; a missing directory warns and
  continues. Existing `tools_dir = "tools/manifests"` configs are unchanged.
- `agent.fallback_provider` is now an ordered list (`fallback_providers`
  also accepted). After the selected provider exhausts its own retries with
  no content delivered, the next configured name is tried. A bare string
  still means one fallback. Vision routing stays pre-emptive and unchanged.
- The Models view can save a catalog snippet (or set the default
  provider/model) into `config.local.toml`. Writes are surgical table/key
  replacements and take effect on the next `clanker serve` restart.
- `read_file` accepts `hashes: true` (4-hex xxHash per line) and
  `edit_file` accepts `op: "hashline"` so an edit can target those hashes
  instead of reproducing the exact text. A mismatch rejects the whole
  patch; success returns the new hashes for a follow-up edit.
- Optional `[advisor]` second-model critique after each completed turn.
  Off by default; fail-open. A `blocker` asks proceed/abort when a human
  is present and otherwise injects as a one-turn concern.
- Turns with no configured `temperature`/`top_p` now pick a use-case
  default (chat 0.7, tool-use 0.0). Thinking models get
  `reasoning_effort` (`medium`/`high`) instead. An explicit config or
  per-run value still wins.
- Optional `agent.auto_thinking` classifies each user turn and selects a
  `reasoning_effort` row. Off by default; fail-open.
- `[ttsr]` stream rules can abort an in-flight completion on a
  literal/`*` match, inject a note into the system prompt, and retry
  the turn. Off unless rules are configured.
- Session-scoped subprocess registry (`src/agent/subprocess.zig`) plus a
  `kernel` guest that stays off unless `kernel.enabled = true`. Python/JS
  supervisors are still landing; DAP will reuse the same registry.
- `gh_read` fetches GitHub issues/PRs via `gh://` URLs with an
  allowlisted `GITHUB_TOKEN`. Repeat reads within 5 minutes hit
  `state/gh_cache/`. `read_file` stays network-free.
- `clanker commit` / `smart_commit` groups a staged diff into
  conventional commits. A dense import cycle becomes one commit with a
  note instead of looping.
- `write_goal` drafts a structured goal without persisting it.
  `proof` and `stop_rule` now appear in the active-goal run preamble.
- An opt-in REPL mascot (`--mascot`, `[tui] mascot`), off by default. Five
  modes: it can track what you type, loop across the screen, run on the
  spot above the composer, or run inside the composer, which grows to make
  room. `--mascot-size` picks a 6x1, 7x2, 8x4, 10x5, or 21x10 cell grid and
  `--mascot-facing` mirrors it. Drawn with kitty graphics where the
  terminal supports it and unicode half-blocks everywhere else.

### Changed

- `clanker goal`, `/goal`, and `clanker run "/goal …"` start the supplied goal
  loop. The loop keeps taking turns until it reaches the condition or reports a
  blocker; it does not require a `write_goal` draft or persisted record. Use
  `run --goal <id>` to start the loop from a saved goal.
- `serve --webui-port` is the documented spelling for the web UI listen port.
  A second surface (`--proxy-port`) now has a peer name instead of overloading
  a generic `--port`.

### Deprecated

- `serve --port` is deprecated in favor of `--webui-port`. The old flag still
  works and logs a warning; migrate service files and scripts before it is
  removed in a future minor release.

### Fixed

- `clanker serve` and the REPL exited immediately with signal 12 (`SIGSYS`) on
  macOS and any other non-Linux host whenever `modules.hot_reload` was on (the
  default). The hot-reload watcher issued raw Linux `inotify` syscalls
  unconditionally, which trapped before the fallback that was supposed to
  handle inotify being unavailable could run. The watcher now uses inotify only
  on Linux and polls the binary's mtime elsewhere.
- Hot reload never fired on macOS even once the watcher survived: a rebuild was
  only recognised by an ELF header, which a Mach-O binary never has. The check
  is now per-platform.

### Compatibility notes

- This is the first tagged release. There is no prior version to be
  compatible with; the `0.MINOR.0` policy in [RELEASES.md](RELEASES.md)
  governs breaking changes from here on.
- `manifest_version` is optional and absence means version 1, so existing
  `*.tool.json` files load unchanged. A manifest declaring a version this build
  does not understand is refused rather than read under version 1 rules.

[unreleased]: https://github.com/maci0/clanker/compare/v0.17.0...HEAD
[0.17.0]: https://github.com/maci0/clanker/releases/tag/v0.17.0
[0.16.0]: https://github.com/maci0/clanker/releases/tag/v0.16.0
[0.15.0]: https://github.com/maci0/clanker/releases/tag/v0.15.0
[0.14.0]: https://github.com/maci0/clanker/releases/tag/v0.14.0
[0.13.0]: https://github.com/maci0/clanker/releases/tag/v0.13.0
[0.12.0]: https://github.com/maci0/clanker/releases/tag/v0.12.0
[0.11.1]: https://github.com/maci0/clanker/releases/tag/v0.11.1
[0.11.0]: https://github.com/maci0/clanker/releases/tag/v0.11.0
[0.10.0]: https://github.com/maci0/clanker/releases/tag/v0.10.0
[0.9.0]: https://github.com/maci0/clanker/releases/tag/v0.9.0
[0.8.0]: https://github.com/maci0/clanker/releases/tag/v0.8.0
[0.7.0]: https://github.com/maci0/clanker/releases/tag/v0.7.0
[0.6.2]: https://github.com/maci0/clanker/releases/tag/v0.6.2
[0.6.1]: https://github.com/maci0/clanker/releases/tag/v0.6.1
[0.6.0]: https://github.com/maci0/clanker/releases/tag/v0.6.0
[0.5.0]: https://github.com/maci0/clanker/releases/tag/v0.5.0
[0.4.0]: https://github.com/maci0/clanker/releases/tag/v0.4.0
[0.3.0]: https://github.com/maci0/clanker/releases/tag/v0.3.0
[0.2.1]: https://github.com/maci0/clanker/releases/tag/v0.2.1
[0.2.0]: https://github.com/maci0/clanker/releases/tag/v0.2.0
[0.1.0]: https://github.com/maci0/clanker/releases/tag/v0.1.0
