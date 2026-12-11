# Security

Report vulnerabilities privately to **maci.stgn@gmail.com**. Include the commit
or release, configuration, reproduction steps, and expected security impact.
Do not include real credentials or disclose an unpatched vulnerability publicly.

Reports should cover Clanker code and its permission enforcement (the host, the
sandbox, and the first-party guests under `tools/zig/` and `ui/app/`). Report
defects in a vendored or fetched dependency (vaxis, zwasm, the vendored TOML
parser, AssemblyScript/npm packages) to its maintainer; `.github/dependabot.yml`
tracks version updates for the GitHub Actions and npm surfaces. A defect
reachable only through Clanker's sandbox policy, proxy, or HTTP surface is
still a Clanker report even when the underlying library is upstream.

Only the current `0.MINOR` line (today `0.15.x` in `build.zig.zon`) is
supported; see the supported-versions table and the no-security-backport note
in `RELEASES.md`. No response-time or disclosure deadline is promised.
