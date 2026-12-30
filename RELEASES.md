# Release and compatibility policy

Development happens at the version declared in `build.zig.zon`; that value alone
does not make a release. A version is published only when an immutable
`vMAJOR.MINOR.PATCH` Git tag and a matching dated `CHANGELOG.md` section exist
for the same commit.

`build.zig.zon` is the single source of truth for the program version. The build
passes it to `clanker --version`, HTTP agent cards, MCP server metadata, and HTTP
user agents. The build rejects values that are not valid Semantic Versioning.

## Compatibility contract

clanker uses Semantic Versioning with the following explicit pre-1.0 policy:

- `0.MINOR.0` may make breaking changes. Release notes must label each break and
  give a concrete migration, including before/after config or command examples.
- `0.MINOR.PATCH` is backward compatible and contains fixes only. New
  consumer-visible capabilities wait for the next minor release.
- From `1.0.0`, incompatible public changes require a major release, compatible
  features require a minor release, and compatible fixes require a patch.
- Pre-release identifiers such as `-rc.1` are for testing the exact prospective
  release. Build metadata does not encode compatibility or replace a version
  bump.

The public contract includes more than Zig declarations: documented CLI commands
and flags; exit behavior and stdout/stderr formats; configuration keys and
defaults; HTTP, MCP, A2A, peer, and WASM host/guest protocols; tool names and
descriptor schemas; and persisted files under `state/`. A signature-preserving
change to results, errors, defaults, side effects, wire data, or persisted data
can therefore be breaking.

Anything described as experimental or internal in documentation is outside the
stable API. A tool descriptor's `"internal": true` is not such a marker: it
removes the tool from the model's catalog, and many of those tools are reached
by a REPL slash command, an HTTP route, or the web UI, all of which stay in the
contract above. An underscore, source-file location, or absence from the
README does not by itself make a reachable surface private.

## Deprecation and migration

A stable surface is deprecated before removal. The deprecation must name its
replacement, emit a useful runtime or compile-time warning where practical, and
remain available through at least the next minor release. Documentation and
examples switch to the replacement immediately. Removal is listed under
`Removed` and `Breaking` in the changelog with a migration example.

Readers for config and persisted state must accept data written by the previous
minor release unless the new release is explicitly breaking. New required fields
need a default or a transition period. A release that changes an on-disk format
must migrate it automatically or document backup, migration, and rollback steps.

## Release gate

Before creating a tag:

1. Review changes since the previous tag across every public surface above.
2. Move relevant `Unreleased` entries into a dated version section, grouped as
   `Breaking`, `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`, and
   `Security`. Give users outcomes and migrations rather than commit summaries.
3. Choose the SemVer bump from compatibility impact, then update
   `build.zig.zon`. The changelog heading and intended tag must match it exactly.
4. Run `./scripts/verify.sh`. It runs everything the CI verify job runs,
   including the four `zig build`/test steps above plus the checks the list
   omits and a release tag is the one chance to catch: shellcheck, oxlint,
   ruff, the two committed build artifacts (`tools/ts/dist/`, `ui/app/tailwind.css`
   rebuilt and diffed against what is committed), and SBOM generation.
   Smoke-test the packaged release binary and its `--version` output, not only a
   checkout build.
5. Run `./scripts/release-check.sh vMAJOR.MINOR.PATCH zig-out/bin/clanker`. CI repeats
   this check for every version tag and rejects a tag, changelog, manifest, or
   binary version mismatch. CI runs it on the x86_64 Linux binary and on both
   macOS binaries. No job runs the `aarch64-linux-musl` binary, so for the
   release as a whole CI also runs `./scripts/release-check.sh manifests
   vMAJOR.MINOR.PATCH`: the same tag, `build.zig.zon`, `package.json` and
   `CHANGELOG.md` checks without the `--version` half.
6. Check that `verify-macos` passed for this commit on `main`. The tag run does
   not repeat the macOS unit and end-to-end tests and does not check that they
   passed: it compiles them on Linux, then starts both finished macOS binaries
   (`--version` and `--help`) on a Mac before publishing. Running the CI
   workflow by hand on a branch builds and smoke-tests all four targets without
   publishing.
7. Create release notes from the changelog and create the immutable version tag.
   Never move a published tag or replace an artifact for an existing version;
   publish a new patch release instead. The tag's release job builds one binary
   per target with a `.sha256` sidecar and refuses to publish unless every
   sidecar verifies against the merged artifacts
   (`scripts/release-checksum.sh`, see [scripts/README.md](scripts/README.md));
   both the binaries and the sidecars are attached to the Release. Re-running
   the publish job after a failure finishes the release rather than refusing the
   tag: it uploads onto the release the tag already carries, replacing files of
   the same name with the identical bytes. That replace is a `--clobber`, which
   deletes an asset before re-uploading it, so the job's last step reads the
   release's asset list back and fails if any target the matrix builds is not
   attached. A clobber that dies mid-upload therefore ends as a named red job
   naming the targets to re-upload by hand, not as a green publish on a release
   that has quietly lost an architecture.
8. If you generate an SBOM locally rather than letting the tag's
   `release-publish` job do it, export `SOURCE_DATE_EPOCH` first. The
   generated document is byte-identical for a given tag only with it set;
   without it `scripts/sbom.py` omits the timestamp field and the local
   document no longer matches the published one. CI pins
   `SOURCE_DATE_EPOCH=1704067200` for every job.

## Supported versions

| Version | Supported until |
|---|---|
| 0.17.x | Next `0.MINOR.0` release |
| 0.16.x | Ended at 0.17.0 |
| 0.15.x | Ended at 0.16.0 |
| 0.14.x | Ended at 0.15.0 |
| 0.13.x | Ended at 0.14.0 |
| 0.12.x | Ended at 0.13.0 |
| 0.11.x | Ended at 0.12.0 |
| 0.10.x | Ended at 0.11.0 |
| 0.9.x | Ended at 0.10.0 |
| 0.8.x | Ended at 0.9.0 |
| 0.7.x | Ended at 0.8.0 |
| 0.6.x | Ended at 0.7.0 |
| 0.5.x | Ended at 0.6.0 |
| 0.4.x | Ended at 0.5.0 |
| 0.3.x | Ended at 0.4.0 |
| 0.2.x | Ended at 0.3.0 |
| 0.1.x | Ended at 0.2.0 |

`v0.2.0` was tagged but never published: its tag build failed, so no release
or artifact exists for it. `0.2.1` is the first published 0.2 release.

There is no security-backport branch. Fixes for the current `0.MINOR` line
land on `main` and ship in the next patch release; there is no guarantee a fix
is backported once a new `0.MINOR.0` has shipped.
