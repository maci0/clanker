# Vendored web UI dependencies

Third-party JavaScript committed here and embedded by `ui/vendor.zig` for
offline serving from `/webui/vendor/*` (`src/cli.zig`). Do not hand-edit minified
files; replace from upstream releases and update this table.

The whole tree's third-party inventory, this directory included, is
`THIRD_PARTY_LICENSES.md` at the repository root.

| File | Upstream | Version | License | SHA-256 (committed bytes) |
|------|----------|---------|---------|---------------------------|
| `preact.module.js` | [preact](https://www.npmjs.com/package/preact) `dist/preact.module.js` | 10.27.3 ESM | MIT | `f9c9a62cb9465e2e3debdf902f2577027466c967a9667ddceac5c30e36522967` |
| `htm.module.js` | [htm](https://www.npmjs.com/package/htm) `dist/htm.module.js` | 3.1.1 ESM | Apache-2.0 | `ab33dd3f38059b9be4d5f5350128eefb2356639c4e0bbe9d9e8b3ba75847e9e4` |
| `signals-core.module.js` | [@preact/signals-core](https://www.npmjs.com/package/@preact/signals-core) | 1.12.2 ESM | MIT | `a2261b3791bb800e7b268783e459a362f5da84f9c038be9b9509f3a6c632ad34` |
| `d3-dag.min.js` | [d3-dag](https://www.npmjs.com/package/d3-dag) | 1.x | ISC | `c646048f14fc222189f8acb683b574625c1cf48e3eaf594b34722f51b18cf3c0` |
| `hljs.min.js` | [highlight.js](https://www.npmjs.com/package/highlight.js) | 11.12.0 | BSD-3-Clause | `8ab71eb09c51f501e5e25157d9cff100e46cc29bcbfc744d0b746d451fca7f53` |
| `mermaid.min.js` | [mermaid](https://www.npmjs.com/package/mermaid) UMD `dist/mermaid.min.js` | 11.16.1 | MIT | `18327bef70d96fb505fe7287d9f6a7362ebf07ff6576ddfaffb1a06f3e1a2954` |
| `three.module.min.js` | [three](https://www.npmjs.com/package/three) | r180 module | MIT | `e2b5ee6bccd38fd6d8a2428546b83c5f2426d84b152ef82be8055556e3b40eb6` |
| `three.core.min.js` | [three](https://www.npmjs.com/package/three) | r180 core split | MIT | `61ba0df005b05991361d040d8ff670e1aadfd0ce7aeebd1fdb0725957a8957de` |

The SHA-256 column is the integrity reference for the committed bytes: after
re-copying or subsetting a file from upstream, `sha256sum ui/vendor/*` must
reproduce the recorded digest before the README table is updated alongside it.
It is what ties "the file clanker serves" to "the upstream release named in the
Version column" without trusting the git history alone.

`patternfly.min.css` was removed with the Tailwind port: every `pf-v6-u-*`
utility and every `pf-v6-c-*` component rule became a utility or a hand-written
rule in `ui/app/tailwind.src.css`, so the sheet was unlinked first and then deleted from
the tree and the host wiring (`ui/vendor.zig`, `cli.zig`, `webui_assets.zig`,
the size gate). Its subset script (`scripts/subset-patternfly.py`) and the
`@font-face` caveat went with it. No `pf-v6-*` class name and no
`--pf-t--global--*` token alias remains under `ui/app` or `ui/plugins`, and
`ui/app/core/harden.test.mjs` fails if either spelling returns.

`patternfly-addons.css` was removed 2026-08-26: it stayed unlinked from
`index.html`, no view or plugin used any `pf-v6-u-*` utility class, and serving
the ~180KB sheet for nothing only widened the network surface. Re-add it from
npm (and register it in `webui_assets.zig` + `cli.zig`) if a utility class is
ever actually needed.

`three.module.min.js` imports `./three.core.min.js`; both must be updated
together from the same Three.js release.

`d3-dag.min.js` is the one row whose Version cell is a range rather than a
release, and the range cannot be narrowed from the bytes: the committed file
is a hand-built UMD bundle (banner plus `!function…` body) whose body matches
no shipped `*.min.js` of d3-dag 0.11.5–1.3.0 at the byte level, and it carries
no version constant to read back. `1.x` is what is actually known of it and
the SHA-256 column is the real pin: the SBOM repeats `1.x` verbatim and also
carries that digest as a `SHA-256` hash, so a scanner verifies the bytes
without trusting the version cell. A re-vendor must replace the file with a
shipped bundle from one concrete release and set the cell to that release,
the way every other row does — do not just edit the cell to a guessed
release, which would claim a provenance the bytes do not prove.

Bundles whose own bytes carry no license text (a minifier strips the header)
ship the grant beside them in `ui/vendor/licenses/`, which
`ui/vendor/licenses/UPSTREAM.md` explains.

Zig host dependencies live in `build.zig.zon` (zwasm, vaxis) and
`vendor/toml/` (zig-toml, MIT). AssemblyScript build tooling is
`tools/ts/package.json` only (`assemblyscript`, dev-only).
