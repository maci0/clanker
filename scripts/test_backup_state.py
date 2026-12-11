"""Drill tests for scripts/backup-state.sh.

The backup script's exit code is the only signal systemd ever sees, so these
drive the shipped script against a real checkout layout (with `state` linked
to an external storage root, which is the arrangement the script insists on)
and assert the properties a snapshot has to have: every database in the store
is checkpointed into something loadable, a corrupt conversation store refuses
promotion, and the derived search index does not take the backup down with it.
"""

import os
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("backup-state.sh")
# check=False is spelled out because the return code IS the answer here, not
# something to raise on; PLW1510 asks the question every call has to answer.
HAVE_SQLITE3_CLI = subprocess.run(
    ["sh", "-c", "command -v sqlite3"], capture_output=True, check=False
).returncode == 0


class BackupStateTest(unittest.TestCase):
    maxDiff = None

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.repo = self.root / "checkout"
        self.storage = self.root / "storage"
        self.state = self.storage / "state"
        self.state.mkdir(parents=True)
        (self.repo / "scripts").mkdir(parents=True)
        (self.repo / "state").symlink_to(self.state, target_is_directory=True)
        self.backups = self.storage / "backups"
        # The script derives the checkout from its own path, so the drill runs
        # a copy placed inside the fake checkout rather than the repo's own.
        self.script = self.repo / "scripts" / "backup-state.sh"
        self.script.write_bytes(SCRIPT.read_bytes())
        self.script.chmod(0o755)

    def run_backup(self, **env_extra: str) -> subprocess.CompletedProcess:
        # The drill's exit status is the assertion, so a non-zero code must
        # come back as a value the test can read, not as a raise. `env_extra`
        # overrides one variable per call (used to drop a tool from PATH).
        return subprocess.run(
            [str(self.script)],
            cwd=self.repo,
            env=dict(os.environ, HOME=str(self.root), **env_extra),
            capture_output=True,
            text=True,
            check=False,
        )

    def open_db(self, rel: str) -> sqlite3.Connection:
        path = self.state / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        connection = sqlite3.connect(path)
        connection.execute("PRAGMA journal_mode=WAL;")
        connection.execute(
            "create table if not exists messages (id integer primary key, body text)"
        )
        connection.commit()
        return connection

    def latest(self) -> Path:
        return (self.backups / "latest").resolve()

    def session_db(self, session_id: str) -> str:
        return f"sessions/{session_id}.db"

    def mesh_db(self, owner: str, session_id: str) -> str:
        return f"mesh/{owner}/sessions/{session_id}.db"

    @unittest.skipUnless(HAVE_SQLITE3_CLI, "sqlite3 CLI not installed")
    def test_hot_wal_databases_are_checkpointed_into_the_snapshot(self) -> None:
        # A live writer with an uncheckpointed wal is the case the checkpoint
        # exists for: the snapshot has to carry the committed row as a single
        # loadable file, for a conversation and for a replicated peer
        # conversation alike.
        handles = []
        try:
            for rel, body in (
                (self.session_db("s1"), "own turn"),
                (self.mesh_db("peer", "s9"), "replicated turn"),
            ):
                connection = self.open_db(rel)
                connection.execute("insert into messages (body) values (?)", (body,))
                connection.commit()
                handles.append(connection)
            self.assertTrue((self.state / "sessions/s1.db-wal").exists(), "writer left no wal")

            result = self.run_backup()
            self.assertEqual(result.returncode, 0, result.stderr)
            snapshot = self.latest()
            for rel, body in (
                (self.session_db("s1"), "own turn"),
                (self.mesh_db("peer", "s9"), "replicated turn"),
            ):
                copied = snapshot / "state" / rel
                self.assertTrue(copied.exists(), f"{rel} missing from snapshot")
                rows = sqlite3.connect(copied).execute("select body from messages").fetchall()
                self.assertEqual(rows, [(body,)], f"{rel} lost its committed row")
            # A wal left carrying committed rows in the snapshot is a database
            # whose main file and sidecar never existed together on disk, so a
            # copy of one without the other is unrestorable.
            uncheckpointed = [
                p.name for p in (snapshot / "state").rglob("*-wal") if p.stat().st_size
            ]
            self.assertEqual(uncheckpointed, [], "snapshot carries a live wal")
        finally:
            for connection in handles:
                connection.close()

    @unittest.skipUnless(HAVE_SQLITE3_CLI, "sqlite3 CLI not installed")
    def test_corrupt_replicated_conversation_refuses_promotion(self) -> None:
        # A peer's conversations are the ones this instance has no live peer
        # left to re-sync from, so a replica that does not load is as fatal to
        # the snapshot as a local one.
        healthy = self.open_db(self.session_db("s1"))
        healthy.close()
        good = self.run_backup()
        self.assertEqual(good.returncode, 0, good.stderr)
        promoted = self.latest()

        (self.state / self.mesh_db("peer", "s9")).parent.mkdir(parents=True, exist_ok=True)
        (self.state / self.mesh_db("peer", "s9")).write_bytes(b"not a sqlite database at all")
        result = self.run_backup()
        self.assertEqual(result.returncode, 1)
        self.assertIn("refusing to promote a corrupt snapshot", result.stderr)
        self.assertEqual(self.latest(), promoted, "latest moved onto a corrupt snapshot")

    @unittest.skipUnless(HAVE_SQLITE3_CLI, "sqlite3 CLI not installed")
    def test_corrupt_conversation_database_refuses_promotion(self) -> None:
        healthy = self.open_db(self.session_db("good"))
        healthy.execute("insert into messages (body) values ('keep')")
        healthy.commit()
        healthy.close()
        good = self.run_backup()
        self.assertEqual(good.returncode, 0, good.stderr)
        promoted = self.latest()

        broken = self.state / self.session_db("bad")
        broken.write_bytes(b"not a sqlite database at all")
        result = self.run_backup()
        self.assertEqual(result.returncode, 1)
        self.assertIn("refusing to promote a corrupt snapshot", result.stderr)
        self.assertEqual(self.latest(), promoted, "latest moved onto a corrupt snapshot")

    @unittest.skipUnless(HAVE_SQLITE3_CLI, "sqlite3 CLI not installed")
    def test_derived_search_index_does_not_fail_the_backup(self) -> None:
        # The FTS index is rebuilt from the session databases and read
        # fail-open, so a corrupt one is reported and the snapshot is kept.
        healthy = self.open_db(self.session_db("s1"))
        healthy.close()
        (self.state / "session_fts.db").write_bytes(b"not a sqlite database at all")
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("search index is derived", result.stderr)
        self.assertTrue(self.latest().exists())

    @unittest.skipUnless(HAVE_SQLITE3_CLI, "sqlite3 CLI not installed")
    def test_backup_root_inside_the_checkout_is_refused(self) -> None:
        # A real (unsymlinked) `state` in the checkout would snapshot onto the
        # same disk as the data; that must fail, not exit 0.
        (self.repo / "state").unlink()
        (self.repo / "state").mkdir()
        result = self.run_backup()
        self.assertEqual(result.returncode, 1)
        self.assertIn("is inside the checkout", result.stderr)

    def test_absent_agents_and_local_directories_do_not_block_state(self) -> None:
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("is absent; skipping", result.stderr)
        self.assertTrue((self.latest() / "state" / self.session_db("s1")).exists())

    def test_local_config_and_env_are_in_the_snapshot(self) -> None:
        # These three exist nowhere but the checkout: they are gitignored, so a
        # lost checkout or volume takes them with it and a restored store has
        # no provider to call.
        for name, body in (
            ("config.local.toml", 'default_provider = "anthropic"\n'),
            (".env", "ANTHROPIC_API_KEY=secret\n"),
        ):
            path = self.repo / name
            path.write_text(body)
            path.chmod(0o600)
        connection = self.open_db(self.session_db("s1"))
        connection.close()

        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        snapshot = self.latest()
        self.assertEqual(
            (snapshot / "config" / "config.local.toml").read_text(),
            'default_provider = "anthropic"\n',
        )
        self.assertEqual(
            (snapshot / "config" / ".env").read_text(), "ANTHROPIC_API_KEY=secret\n"
        )
        # Credentials ride along, so neither the entry nor the root may be
        # readable by anyone else.
        self.assertEqual((snapshot / "config" / ".env").stat().st_mode & 0o777, 0o600)
        self.assertEqual(snapshot.joinpath("config").stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.backups.stat().st_mode & 0o777, 0o700)
        self.assertFalse((snapshot / "config" / "config.toml").exists())

    def test_absent_local_config_adds_no_config_entry(self) -> None:
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.latest() / "config").exists())

    def test_a_fresh_staging_directory_is_not_pruned(self) -> None:
        # A staging dir can only be another run's while that run is copying,
        # and a run used to delete every one it found. That run then promoted
        # a half-copied tree. Age is what separates garbage from work in
        # progress, so a fresh dir survives this run and an hour-old one does
        # not.
        self.backups.mkdir(parents=True)
        live = self.backups / ".20260101T000000Z.incomplete.LIVEONE"
        dead = self.backups / ".20260101T000000Z.incomplete.DEADONE"
        for path in (live, dead):
            (path / "state").mkdir(parents=True)
        old = time.time() - 7200
        os.utime(dead, (old, old))

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(live.is_dir(), "pruned a staging directory a live run owns")
        self.assertFalse(dead.exists(), "left abandoned staging garbage behind")
        self.assertTrue((self.latest() / "state" / self.session_db("s1")).exists())

    def test_a_snapshot_promoted_in_the_same_second_is_not_overwritten(self) -> None:
        # The snapshot name is second-granular, so a manual run landing in the
        # same second as the timer's would `mv` its staging tree *into* the
        # snapshot already there, report success, and leave the copy
        # unreachable.
        self.backups.mkdir(parents=True)
        occupied = self.backups / time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
        (occupied / "state").mkdir(parents=True)
        (occupied / "marker").write_text("first run\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        self.assertTrue(self.latest().is_dir())
        self.assertNotEqual(
            self.latest().resolve(), occupied.resolve(), "second run reused the name"
        )
        self.assertEqual((occupied / "marker").read_text(), "first run\n")
        self.assertEqual(sorted(p.name for p in occupied.iterdir()), ["marker", "state"])
        self.assertTrue(
            (self.latest() / "state" / self.session_db("s1")).exists(),
            "the second run's own copy is not reachable from latest",
        )

    def test_device_global_agent_rules_are_snapshotted(self) -> None:
        # `~/.agents/AGENTS.md` is the first instruction layer of every system
        # prompt and lives in no repository. The checkout's own `.agents` is a
        # different, per-project directory, so covering only that left the
        # device-wide rules with no copy anywhere.
        home_agents = self.root / ".agents"
        home_agents.mkdir()
        (home_agents / "AGENTS.md").write_text("device rules\n")
        project_agents = self.repo / ".agents"
        project_agents.mkdir()
        (project_agents / "AGENTS.md").write_text("project rules\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        latest = self.latest()
        self.assertEqual(
            (latest / "home-agents" / "AGENTS.md").read_text(), "device rules\n"
        )
        self.assertEqual((latest / "agents" / "AGENTS.md").read_text(), "project rules\n")

    def test_tier2_cli_plugin_executables_are_snapshotted(self) -> None:
        # `clanker <command>` resolves a bare single-word command no built-in
        # claims against two tiers (PRD 0012), and Tier 2 is a `clanker-<name>`
        # executable on PATH or under `~/.clanker/plugins`, exec'd with
        # inherited stdio and trusted like a PATH entry. Those binaries live in
        # no repository and are in neither `~/.agents` nor
        # `~/.config/clanker`, so nothing else carried them: a lost storage
        # root brought back the transcripts, the credentials and the device
        # rules and left every operator-installed Tier 2 command gone. The
        # checkout's `cli-plugins/` (Tier 1 manifests) rides in the
        # `checkout-data` entry; this is the device-local half.
        home_plugins = self.root / ".clanker" / "plugins"
        home_plugins.mkdir(parents=True)
        (home_plugins / "clanker-demo").write_text("#!/bin/sh\necho demo\n")
        (home_plugins / "clanker-demo").chmod(0o755)

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        latest = self.latest()
        self.assertEqual(
            (latest / "home-plugins" / "clanker-demo").read_text(), "#!/bin/sh\necho demo\n"
        )
        # The staged entry holds executables and is owner-only, like the backup
        # root `copy_local_config` and `copy_home_config` tighten.
        self.assertEqual((latest / "home-plugins").stat().st_mode & 0o777, 0o700)

    def test_backup_env_is_snapshotted_so_the_second_failure_domain_survives(self) -> None:
        # `~/.config/clanker/backup.env` names the off-site mirror, the
        # retention window and the drill's staleness bound, and both units read
        # it as their whole configuration. The installer writes it once and
        # never rewrites it, so a re-install on a fresh host reproduces the
        # commented template rather than the destination: a store restored
        # without a copy of this file comes back with the second failure
        # domain silently unset, which is the one backup setting nothing else
        # notices missing.
        backup_env = self.root / ".config" / "clanker"
        backup_env.mkdir(parents=True)
        (backup_env / "backup.env").write_text(
            "CLANKER_BACKUP_OFFSITE_DEST=/mnt/second-disk/clanker-backups\n"
        )

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        self.assertEqual(
            (self.latest() / "home-config" / "clanker" / "backup.env").read_text(),
            "CLANKER_BACKUP_OFFSITE_DEST=/mnt/second-disk/clanker-backups\n",
        )

    def test_out_of_tree_tools_under_home_config_are_snapshotted(self) -> None:
        # PRD 0022 documents out-of-tree tools at `$HOME/.config/clanker/plugins`
        # (`agent.tools_dir` beside the checkout's `tools/manifests`). Those are
        # operator-built, in no repository, and were left behind by a restore
        # that carried only the backup configuration file from that directory:
        # the whole directory rides now, so the restored host keeps its tools.
        plugins = self.root / ".config" / "clanker" / "plugins"
        plugins.mkdir(parents=True)
        (plugins / "demo.tool.json").write_text("{}\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        self.assertEqual(
            (self.latest() / "home-config" / "clanker" / "plugins" / "demo.tool.json").read_text(),
            "{}\n",
        )

    def test_fetched_python_wasi_interpreter_rides_in_checkout_data(self) -> None:
        # `vendor/python-wasi/` is gitignored fetched data (~25 MB WASI
        # CPython, `scripts/setup-python-wasi.sh`), rebuildable only with
        # network. Like `agency/` it rides in `checkout-data`, so a restore
        # onto a host without that network path still brings the kernel
        # tool's interpreter back.
        interp = self.repo / "vendor" / "python-wasi" / "bin" / "python-3.12.0.wasm"
        interp.parent.mkdir(parents=True)
        interp.write_bytes(b"\0asm\x01\0\0\0")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        copied = (
            self.latest()
            / "checkout-data"
            / "vendor"
            / "python-wasi"
            / "bin"
            / "python-3.12.0.wasm"
        )
        self.assertEqual(copied.read_bytes(), b"\0asm\x01\0\0\0")

    def test_absent_backup_env_adds_no_entry(self) -> None:
        # A host whose installer never ran has no
        # `~/.config/clanker/backup.env`, and must not carry a hollow entry
        # that every later check reads as coverage. Same soft skip as the
        # device-global rules beside it.
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.latest() / "home-config").exists())

    def test_mirrored_agency_corpus_rides_in_the_checkout_data_entry(self) -> None:
        # `agency_sync` mirrors the agency-agents persona corpus into
        # `agency/`, which .gitignore excludes as "fetched data, not project
        # source". Every persona file a sync fetched is therefore in no git
        # history and in no snapshot, so the corpus can only be rebuilt by
        # re-downloading it a division at a time.
        personas = self.repo / "agency" / "engineering"
        personas.mkdir(parents=True)
        (personas / "code-reviewer.md").write_text("# reviewer\n")
        (self.repo / "agency" / "index.json").write_text("[]\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        data = self.latest() / "checkout-data"
        self.assertEqual(
            (data / "agency" / "engineering" / "code-reviewer.md").read_text(),
            "# reviewer\n",
        )
        self.assertEqual((data / "agency" / "index.json").read_text(), "[]\n")

    def test_absent_home_agents_directory_is_a_soft_skip(self) -> None:
        # A device with no `~/.agents` (the harness reads it fail-open) must
        # still snapshot the store; the entry is skipped, not fatal.
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.latest() / "home-agents").exists())
        self.assertTrue((self.latest() / "state" / self.session_db("s1")).exists())

    def test_profile_local_overlays_travel_with_the_local_config(self) -> None:
        # `profiles/<name>.local.toml` is the checkout-private half of a named
        # profile, gitignored exactly like `config.local.toml`, so it was as
        # absent from a re-clone as the files beside it.
        profiles = self.repo / "profiles"
        profiles.mkdir()
        (profiles / "web.local.toml").write_text("base_url = \"http://localhost:1234\"\n")
        (profiles / "web.toml").write_text("name = \"web\"\n")
        (self.repo / ".env").write_text("TOKEN=abc\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        config = self.latest() / "config"
        self.assertEqual(
            (config / "profiles" / "web.local.toml").read_text(),
            "base_url = \"http://localhost:1234\"\n",
        )
        self.assertEqual((config / ".env").read_text(), "TOKEN=abc\n")
        self.assertFalse(
            (config / "profiles" / "web.toml").exists(),
            "the committed half of the profile is git's backup, not this one's",
        )

    def test_checkout_data_created_at_runtime_is_in_the_snapshot(self) -> None:
        # Web UI addons, plugin manifests, presets and the per-project rule
        # directories are written into the checkout, never into `state/`, and
        # git holds only the half a human committed. A lost checkout brought
        # the store back and left every operator-built addon behind.
        (self.repo / "ui" / "plugins" / "timer").mkdir(parents=True)
        (self.repo / "ui" / "plugins" / "timer" / "app.js").write_text("// timer\n")
        (self.repo / "cli-plugins").mkdir()
        (self.repo / "cli-plugins" / "myreport.json").write_text("{}\n")
        (self.repo / "presets").mkdir()
        (self.repo / "presets" / "night.toml").write_text('name = "night"\n')
        (self.repo / ".claude").mkdir()
        (self.repo / ".claude" / "settings.json").write_text("{}\n")
        (self.repo / "docs").mkdir()
        (self.repo / "docs" / "ROADMAP.md").write_text("- item\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        data = self.latest() / "checkout-data"
        self.assertEqual((data / "ui" / "plugins" / "timer" / "app.js").read_text(), "// timer\n")
        self.assertEqual((data / "cli-plugins" / "myreport.json").read_text(), "{}\n")
        self.assertEqual((data / "presets" / "night.toml").read_text(), 'name = "night"\n')
        self.assertEqual((data / ".claude" / "settings.json").read_text(), "{}\n")
        self.assertEqual((data / "docs" / "ROADMAP.md").read_text(), "- item\n")

    def test_workflows_hooks_and_cursor_fallback_are_in_the_snapshot(self) -> None:
        # `workflows/` (`agent.workflows_dir`), `hooks/` + the default
        # `hooks.json` (`hooks.config_path`), and the `.cursor/workflows/`
        # fallback the `workflows` guest reads are operator-written checkout
        # data read on every run, like the trees above. They were absent from
        # the checkout-data list, so a lost checkout brought the store back
        # and left every workflow and hook behind -- the same gap this entry
        # exists to close, one directory set over.
        (self.repo / "workflows").mkdir()
        (self.repo / "workflows" / "plan.md").write_text("# plan\n")
        (self.repo / "hooks").mkdir()
        (self.repo / "hooks" / "ponytail.json").write_text("{}\n")
        (self.repo / "hooks.json").write_text('{"hooks":{}}\n')
        (self.repo / ".cursor" / "workflows").mkdir(parents=True)
        (self.repo / ".cursor" / "workflows" / "review.md").write_text("# review\n")

        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)

        data = self.latest() / "checkout-data"
        self.assertEqual((data / "workflows" / "plan.md").read_text(), "# plan\n")
        self.assertEqual((data / "hooks" / "ponytail.json").read_text(), "{}\n")
        self.assertEqual((data / "hooks.json").read_text(), '{"hooks":{}}\n')
        self.assertEqual(
            (data / ".cursor" / "workflows" / "review.md").read_text(), "# review\n"
        )

    def test_docs_record_stores_are_in_the_snapshot(self) -> None:
        # Five record guests and runbooks write under docs/ at run time;
        # uncommitted records exist only on this disk until committed.
        for name in ("reports", "rfcs", "adrs", "prds", "research", "runbooks"):
            tree = self.repo / "docs" / name
            tree.mkdir(parents=True)
            (tree / "record.md").write_text(f"{name}\n")
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.latest() / "checkout-data" / "docs"
        for name in ("reports", "rfcs", "adrs", "prds", "research", "runbooks"):
            self.assertEqual((data / name / "record.md").read_text(), f"{name}\n")

    def test_retention_floor_keeps_the_newest_snapshots(self) -> None:
        # Age-only pruning with a mistyped window collapsed the restore
        # window; the floor keeps the newest N however old.
        self.backups.mkdir(parents=True)
        for day in range(1, 10):
            snap = self.backups / f"2026010{day}T000000Z"
            (snap / "state").mkdir(parents=True)
            (snap / "state" / "marker").write_text("old\n")
        (self.backups / "latest").symlink_to("20260109T000000Z")
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup(CLANKER_BACKUP_RETENTION_DAYS="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        remaining = sorted(
            p.name for p in self.backups.iterdir()
            if p.is_dir() and len(p.name) == 16 and p.name[8] == "T"
        )
        self.assertEqual(len(remaining), 7, remaining)
        self.assertIn("20260109T000000Z", remaining)
        self.assertNotIn("20260101T000000Z", remaining)

    def test_absent_checkout_data_adds_no_entry(self) -> None:
        # A checkout with none of those trees must not carry a hollow
        # `checkout-data/` that every later check reads as coverage.
        connection = self.open_db(self.session_db("s1"))
        connection.close()
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.latest() / "checkout-data").exists())
        self.assertTrue((self.latest() / "state" / self.session_db("s1")).exists())

    def test_installed_symlink_launcher_resolves_the_checkout(self) -> None:
        # What the systemd unit runs: `~/.local/bin/clanker-state-backup` is a
        # symlink to the script in the checkout. Both links matter -- the
        # launcher and the `state` link -- and resolving only the directory
        # part of either put the backup root inside the checkout, which the
        # script then refused. That is every timer run, so the store was never
        # actually being snapshotted.
        launcher_dir = self.root / "bin"
        launcher_dir.mkdir()
        launcher = launcher_dir / "clanker-state-backup"
        launcher.symlink_to(self.script)
        connection = self.open_db(self.session_db("s1"))
        connection.close()

        result = subprocess.run(
            [str(launcher)],
            cwd=self.repo,
            env=dict(os.environ, HOME=str(self.root)),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.backups.is_dir(), "no snapshot root beside the storage root")
        self.assertTrue((self.latest() / "state" / self.session_db("s1")).exists())
        self.assertFalse(
            (self.repo / "backups").exists(), "snapshot landed inside the checkout"
        )

    def path_without_rsync(self) -> str:
        """A PATH holding every ordinary tool but no rsync.

        Every copy the script makes is an rsync, so a host without one (macOS
        ships none by default) cannot run it. The script used to find that out
        at the first copy -- after the staging directory was created, chmod'ed
        and trapped -- leaving a bare `rsync: command not found` at exit 127,
        which reads exactly like the 127 systemd reports for a broken unit and
        names no dependency. Symlinks, not a copy, so the directory still holds
        the real binaries.
        """
        if shutil.which("rsync") is None:
            self.skipTest("rsync is not installed on this host")
        stub_dir = self.root / "path-no-rsync"
        stub_dir.mkdir()
        for name in ("bash", "sh", "dirname", "basename", "readlink", "pwd", "rm",
                     "mkdir", "mktemp", "chmod", "sort", "find", "date", "du",
                     "ls", "sqlite3", "cmp", "diff", "sleep", "stat", "ln"):
            found = shutil.which(name)
            if found is not None:
                (stub_dir / name).symlink_to(found)
        self.assertIsNone(shutil.which("rsync", path=str(stub_dir)))
        return str(stub_dir)

    def test_a_host_without_rsync_is_refused_before_anything_is_staged(self) -> None:
        # A refusal that still created (and trapped, and would have deleted)
        # a full copy of the store costs exactly what it refuses to spend.
        result = self.run_backup(PATH=self.path_without_rsync())
        self.assertEqual(result.returncode, 1)
        self.assertIn("rsync is required", result.stderr)
        # Not 127: nothing is reported as "not found" by the shell, because the
        # script refuses on its own terms rather than exec'ing a missing tool.
        self.assertNotEqual(result.returncode, 127)
        self.assertFalse(self.backups.exists(), "a snapshot root was created anyway")
        self.assertEqual(list(self.storage.iterdir()), [self.state])


if __name__ == "__main__":
    unittest.main()
