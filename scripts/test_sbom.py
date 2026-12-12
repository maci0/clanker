import base64
import hashlib
import json
import subprocess
import sys
import unittest
from pathlib import Path

from scripts import sbom


class SbomTest(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls) -> None:
        result = subprocess.run(
            [sys.executable, "-B", str(Path(__file__).with_name("sbom.py"))],
            check=True, capture_output=True, text=True,
        )
        cls.document = json.loads(result.stdout)
        # Keyed by purl, not name: two lockfiles can resolve the same package
        # at different versions (detect-libc 1.x and 2.x here), and the purl is
        # the document's own bom-ref.
        cls.components = {c["purl"]: c for c in cls.document["components"]}

    def test_registry_hashes_preserve_lockfile_integrity(self) -> None:
        algorithms = {
            "sha256": ("SHA-256", 32),
            "sha384": ("SHA-384", 48),
            "sha512": ("SHA-512", 64),
        }
        packages = sbom.npm_components()
        self.assertTrue(packages)
        for package in packages:
            with self.subTest(package=f'{package["name"]}@{package["version"]}'):
                algorithm, digest = package["integrity"].split("-", 1)
                expected_algorithm, expected_size = algorithms[algorithm]
                hashes = self.components[
                    sbom.purl(package["name"], package["version"])
                ]["hashes"]
                self.assertEqual(len(hashes), 1)
                self.assertEqual(hashes[0]["alg"], expected_algorithm)
                self.assertRegex(hashes[0]["content"], rf"^[0-9a-f]{{{expected_size * 2}}}$")
                self.assertEqual(
                    base64.b64encode(bytes.fromhex(hashes[0]["content"])).decode("ascii"),
                    digest,
                )

    def test_both_lockfiles_are_covered(self) -> None:
        lockfiles = set(sbom.NPM_LOCKFILES)
        self.assertEqual({p["lockfile"] for p in sbom.npm_components()}, lockfiles)
        for name in ("oxlint", "tailwindcss", "@tailwindcss/cli", "assemblyscript"):
            with self.subTest(package=name):
                self.assertTrue(
                    any(c["name"] == name for c in self.components.values())
                )
        for c in self.components.values():
            for prop in c["properties"]:
                if prop["name"] == "clanker:lockfile":
                    self.assertIn(prop["value"], lockfiles)

    def test_project_component_depends_on_every_declared_devdep(self) -> None:
        root = self.document["metadata"]["component"]["bom-ref"]
        entry = next(d for d in self.document["dependencies"] if d["ref"] == root)
        self.assertEqual(set(entry["dependsOn"]), {
            c["bom-ref"] for c in self.components.values()
            if c["name"] in sbom.npm_direct_devdeps()
            or c.get("scope") == "required"
        })

    def test_every_required_component_is_reachable_from_the_root(self) -> None:
        # A required component no edge reaches is invisible to a scanner
        # that walks the graph from the root component.
        root = self.document["metadata"]["component"]["bom-ref"]
        edges = {
            d["ref"]: set(d.get("dependsOn", []))
            for d in self.document["dependencies"]
        }
        for c in self.components.values():
            if c.get("scope") == "required":
                with self.subTest(component=c["purl"]):
                    self.assertIn(c["bom-ref"], edges.get(root, set()))

    def test_shipped_components_carry_an_explicit_scope(self) -> None:
        for name in ("zwasm", "vaxis", "zig-toml", "sqlite", "d3-dag"):
            with self.subTest(component=name):
                matches = self.components_by_name(name)
                self.assertTrue(matches)
                self.assertEqual(matches[0].get("scope"), "required")

    def components_by_name(self, name: str) -> list:
        return [c for c in self.components.values() if c["name"] == name]

    def test_acp_adapters_are_pinned_and_inventoried(self) -> None:
        # `bunx <spec>` executes what the registry serves for that spec, so
        # an unpinned or uninventoried adapter is remote code execution with
        # no pin and no SBOM row.
        adapters = sbom.acp_adapters()
        self.assertTrue(adapters)
        for a in adapters:
            with self.subTest(adapter=a["spec"]):
                self.assertIn("@", a["spec"])
                self.assertTrue(sbom.is_exact_version(a["version"]))
                component = self.components[sbom.purl(a["name"], a["version"])]
                self.assertEqual(component["scope"], "optional")

    def test_opencv_uv_packages_are_capped_and_inventoried(self) -> None:
        # `uv run --with <spec>` executes what the index serves for that
        # spec at tool-run time, so an uncapped or uninventoried spec is
        # remote code execution with no bound and no SBOM row. The specs
        # are ranges (uv --with carries no lockfile), so the check is the
        # cap, not an exact version: each must name an explicit upper
        # bound, and the host must pin the same specs on the exec line.
        packages = sbom.opencv_packages()
        self.assertEqual(
            {p["name"] for p in packages},
            {"opencv-python-headless", "numpy"},
        )
        for p in packages:
            with self.subTest(package=p["spec"]):
                self.assertIn("<", p["spec"])
                matches = self.components_by_name(p["name"])
                self.assertTrue(matches)
                self.assertEqual(matches[0]["scope"], "optional")
                self.assertEqual(matches[0]["licenses"][0]["license"]["id"],
                                 "BSD-3-Clause")
        host = sbom.read("src/sandbox/host.zig")
        for p in packages:
            self.assertIn(p["spec"], host)

    def test_pillow_uv_package_is_capped_and_inventoried(self) -> None:
        # The office generator's `uv run --with` fetch is the same shape
        # as the OpenCV one: what the index serves inside the spec is
        # executed, so an uncapped or uninventoried spec runs unbounded
        # code with no SBOM row. Manual path, so no host byte-pin; the
        # check is the cap plus the inventory row, as for OpenCV.
        packages = sbom.pillow_packages()
        self.assertEqual({p["name"].lower() for p in packages}, {"pillow"})
        for p in packages:
            with self.subTest(package=p["spec"]):
                self.assertIn("<", p["spec"])
                matches = self.components_by_name(p["name"])
                self.assertTrue(matches)
                self.assertEqual(matches[0]["scope"], "optional")
                self.assertEqual(matches[0]["licenses"][0]["license"]["name"],
                                 "MIT-CMU")

    def test_single_file_vendored_components_carry_a_hash(self) -> None:
        for name, version in (("d3-dag", "1.x"), ("mermaid", "11.16.1")):
            with self.subTest(component=name):
                hashes = self.components[sbom.purl(name, version)]["hashes"]
                self.assertEqual(len(hashes), 1)
                self.assertEqual(hashes[0]["alg"], "SHA-256")
                self.assertEqual(len(hashes[0]["content"]), 64)

    def test_dependency_graph_uses_cyclonedx_field(self) -> None:
        dependencies = self.document["dependencies"]
        self.assertNotIn("relationships", self.document)
        by_name = {c["name"]: c for c in self.components.values()}
        assemblyscript = by_name["assemblyscript"]["bom-ref"]
        entry = next(d for d in dependencies if d["ref"] == assemblyscript)
        self.assertEqual(set(entry["dependsOn"]), {
            by_name["binaryen"]["bom-ref"],
            by_name["long"]["bom-ref"],
        })
        refs = {c["bom-ref"] for c in self.document["components"]}
        refs.add(self.document["metadata"]["component"]["bom-ref"])
        for dependency in dependencies:
            self.assertIn(dependency["ref"], refs)
            self.assertTrue(set(dependency["dependsOn"]).issubset(refs))

    def test_manifests_declare_only_pinned_dev_dependencies(self) -> None:
        # `tools-ts-toolchain` (src/gate/checks.zig) reads tools/ts/package.json
        # and nothing refuses the root manifest, so neither of the two facts
        # this repository states about the JS toolchain was enforced on half of
        # it: `bun install` runs a lifecycle script only for a package named in
        # trustedDependencies, and every component in the document is marked
        # dev-only because both manifests declare dev-only dependencies. A
        # range specifier is a third, quieter version of the same gap: the
        # lockfile pins what resolved, so an unlocked range only shows up at
        # the next `bun install`.
        managers: set = set()
        for path, lockfile, manifest in sbom.npm_manifests():
            with self.subTest(manifest=path):
                self.assertNotIn(
                    sbom.NPM_LIFECYCLE_KEY, manifest,
                    f"{path} grants install-time code execution to a package",
                )
                for key in sbom.NPM_PRODUCTION_KEYS:
                    self.assertNotIn(
                        key, manifest,
                        f"{path} declares {key}; the document marks every "
                        "component dev-only",
                    )
                dev = manifest.get("devDependencies")
                self.assertTrue(dev, f"{path} declares no devDependencies")
                for name, spec in dev.items():
                    self.assertTrue(
                        sbom.is_exact_version(spec),
                        f"{path} pins {name} as {spec!r}, which is not one "
                        "exact release",
                    )
                # A manifest edited without re-locking resolves a different
                # tree on the next install than the one this document and the
                # `bun install --frozen-lockfile` gate were built from.
                self.assertEqual(
                    dev, sbom.workspace_devdeps(lockfile),
                    f"{path} and {lockfile} disagree on the direct devDependencies",
                )
                # tools/ts/dist/ is committed, so `tools/ts/verify.sh` rebuilds
                # and diffs it with whatever bun the runner has. The root
                # manifest pinned the package manager; this one did not, so
                # the tree that produces a shipped artifact was the one
                # resolving against an unpinned bun.
                pinned = manifest.get("packageManager", "")
                self.assertTrue(
                    pinned.startswith("bun@"),
                    f"{path} pins no bun version as packageManager",
                )
                managers.add(pinned)
        # One toolchain builds both trees: the AssemblyScript guests and the
        # Tailwind sheet are produced by the same project release.
        self.assertEqual(len(managers), 1)

    def test_ast_grep_grammar_is_recorded_and_commit_pinned(self) -> None:
        # grammars/build.sh clones a third-party repository, checks out a
        # commit and compiles it into zig.so, and nothing named that component
        # in the document or the license inventory. A branch name or a short
        # SHA is not a fetchable ref, so the pin is a full commit id; this says
        # so rather than trusting the comment that says it.
        grammar = sbom.tree_sitter_grammar()
        self.assertIsNotNone(grammar)
        self.assertRegex(grammar["version"], sbom.GRAMMAR_COMMIT)
        purl = f'pkg:github/tree-sitter-grammars/tree-sitter-zig@{grammar["version"]}'
        component = self.components[purl]
        self.assertEqual(component["scope"], "optional")
        properties = {p["name"]: p["value"] for p in component["properties"]}
        self.assertEqual(
            properties["clanker:pin"], "grammars/build.sh:REF_ZIG"
        )
        self.assertEqual(
            component["externalReferences"],
            [{"type": "vcs", "url": grammar["url"]}],
        )

    def test_build_toolchain_is_recorded(self) -> None:
        # Every dependency the binary links was named and no compiler was, so
        # the document could not say what built the artifact it ships. The pin
        # lives in build.zig.zon alone, which is where CI reads the version it
        # installs from.
        toolchain = sbom.zig_toolchain()
        self.assertIsNotNone(toolchain)
        component = self.components[
            sbom.generic_purl(toolchain["name"], toolchain["version"])
        ]
        self.assertEqual(component["scope"], "required")
        properties = {p["name"]: p["value"] for p in component["properties"]}
        self.assertEqual(
            properties["clanker:pin"], "build.zig.zon:minimum_zig_version"
        )

    def test_every_locked_package_carries_a_license(self) -> None:
        # bun.lock records no license field, so tools/deps/npm-licenses.json is
        # the only in-tree record of what each resolved package is licensed
        # under. Without it the document named 159 of its 169 components with
        # an empty `licenses`, among them MPL-2.0 lightningcss (reached through
        # @tailwindcss/node) and Apache-2.0 binaryen (the pinned AssemblyScript
        # nightly) -- both dev-only, and both grants a downstream compliance
        # check has to be able to read. A dependency bump that adds a package
        # without adding it here must fail here rather than ship unlabelled.
        known = sbom.npm_licenses()
        for package in sbom.npm_components():
            with self.subTest(package=f'{package["name"]}@{package["version"]}'):
                self.assertIn(
                    package["name"], known,
                    f"locked in {package['lockfile']} with no license entry",
                )
                self.assertTrue(known[package["name"]].strip())

    def test_license_table_has_no_entry_the_lockfiles_lost(self) -> None:
        # The other direction: a stale row names a package nothing resolves any
        # more, which reads as coverage and is not. Stale and missing are both
        # ways the table drifts from the lockfiles.
        known = sbom.npm_licenses()
        locked = {p["name"] for p in sbom.npm_components()}
        self.assertEqual(sorted(set(known) - locked), [])

    def test_every_component_names_its_license(self) -> None:
        # The document's own contract with a consumer: a CycloneDX reader reads
        # `licenses`, not THIRD_PARTY_LICENSES.md and not a property. An empty
        # list is how a whole subtree becomes invisible to a license scanner.
        for c in self.components.values():
            with self.subTest(component=c["bom-ref"]):
                self.assertTrue(
                    c.get("licenses"),
                    f'{c["name"]}@{c["version"]} reached the document with no license',
                )

    def test_every_license_reaches_the_document_as_spdx_id(self) -> None:
        # An id is machine-comparable and a name is not, so a grant that IS on
        # the SPDX list has to arrive as an id. Asserting against license_obj
        # rather than against the id table directly means dropping an id from
        # that table changes the expectation rather than quietly skipping the
        # packages it used to cover: MPL-2.0 and 0BSD shipped as bare names
        # until the table knew them, and a test that only iterated the table
        # would have reported green throughout.
        for package in sbom.npm_components():
            identifier = sbom.npm_licenses()[package["name"]]
            with self.subTest(package=f'{package["name"]}@{identifier}'):
                emitted = self.components[
                    sbom.purl(package["name"], package["version"])
                ]["licenses"]
                self.assertEqual(emitted, [sbom.license_obj(identifier)])
                self.assertEqual(
                    emitted[0]["license"].get("id") is not None,
                    identifier in sbom.SPDX_LICENSE_IDS,
                )

    def test_the_copyleft_grant_reaches_the_document_as_an_id(self) -> None:
        # lightningcss is the one weak-copyleft package anywhere in either
        # lockfile, and it arrives three levels down (@tailwindcss/cli ->
        # @tailwindcss/node -> lightningcss), so nothing that reads a manifest
        # names it. It was absent from THIRD_PARTY_LICENSES.md entirely and
        # reached the SBOM with an empty `licenses`, which is exactly how a
        # copyleft obligation goes unnoticed. Pin it by name: MPL-2.0 is on the
        # SPDX list, so it has to reach a consumer as an id they can match
        # against their policy, not as free text.
        component = next(
            c for c in self.components.values()
            if c["name"] == "lightningcss"
        )
        self.assertEqual(component["licenses"], [{"license": {"id": "MPL-2.0"}}])

    def test_the_identifiers_that_reach_the_document_are_known(self) -> None:
        # Every distinct license the document actually emits must be one the
        # code recognises, so a typo in the table cannot ship as an opaque
        # free-text name that no scanner can compare.
        emitted = {
            entry["license"].get("id") or entry["license"].get("name")
            for c in self.components.values()
            for entry in c["licenses"]
        }
        for identifier in sorted(x for x in emitted if x):
            with self.subTest(license=identifier):
                if identifier in sbom.SPDX_LICENSE_IDS:
                    self.assertEqual(sbom.license_obj(identifier),
                                     {"license": {"id": identifier}})
                else:
                    self.assertEqual(sbom.license_obj(identifier),
                                     {"license": {"name": identifier}})

    def test_every_manifest_dependency_is_named_in_the_license_inventory(self) -> None:
        # THIRD_PARTY_LICENSES.md claims "adding a dependency means adding a
        # row in the same change"; nothing enforced that, and the Tailwind
        # devDeps shipped unmentioned. The claim needs a test to hold.
        inventory = (sbom.REPO_ROOT / "THIRD_PARTY_LICENSES.md").read_text(
            encoding="utf-8"
        )
        names = [d["name"] for d in sbom.zig_dependencies()]
        names += sbom.npm_direct_devdeps()
        names += [w["upstream"].strip() for w in sbom.vendored_web()]
        sqlite = sbom.vendored_sqlite()
        self.assertIsNotNone(sqlite)
        names += [sqlite["name"], sbom.vendored_toml()["name"]]
        grammar = sbom.tree_sitter_grammar()
        self.assertIsNotNone(grammar)
        names += [grammar["name"]]
        # python-wasi is fetched by scripts/setup-python-wasi.sh into the
        # gitignored vendor/python-wasi/ and reaches the SBOM as a named
        # component; the inventory claim covers fetched code too, so it
        # needs a row here or it ships named in the SBOM and nowhere else.
        names += ["python-wasi"]
        names += [a["name"] for a in sbom.acp_adapters()]
        for name in names:
            with self.subTest(dependency=name):
                self.assertIn(name, inventory)

    def test_vendor_types_resolve_to_the_vendored_release(self) -> None:
        # tsconfig.json maps the three /webui/vendor/* specifiers at npm
        # packages so `tsc --noEmit` has type sources for code the browser
        # loads from ui/vendor/. That mapping is a bare package name, so the
        # type source is whatever version `bun install` resolved, not the
        # release the vendored bytes came from: the preact 10.27.3 bump for
        # GHSA-36hm-qxxp-pg3m moved the vendored file and the declared
        # devDependency together, and nothing said so out loud. Left free, a
        # package.json bump alone re-types the tree against types the shipped
        # bytes never had. The two must name one release, so neither can move
        # without the other.
        tsconfig = sbom.read("tsconfig.json")
        declared = json.loads(sbom.read("package.json"))["devDependencies"]
        checked = 0
        for w in sbom.vendored_web():
            if f"/webui/vendor/{w['file']}" not in tsconfig:
                continue
            package = w["upstream"].strip()
            version = w["version"].split()[0]
            checked += 1
            with self.subTest(package=package):
                self.assertEqual(
                    declared.get(package), version,
                    f"{package} is declared {declared.get(package)!r} but "
                    f"ui/vendor/{w['file']} is {version}, and tsconfig.json "
                    "types that specifier at the declared package",
                )
        # The mapping exists for these three; a renamed table row must not
        # silently leave this checking nothing.
        self.assertEqual(checked, 3)

    def test_vendored_digests_match_the_committed_bytes(self) -> None:
        # ui/vendor/README.md calls its SHA-256 column "the integrity
        # reference for the committed bytes" and vendor/sqlite/README.md the
        # only integrity reference the amalgamation zip had. Nothing checked
        # either against the file, so a re-vendored, re-minified or edited
        # copy left a table asserting a digest the served bytes never had.
        digests = sbom.recorded_digests()
        self.assertTrue(digests)
        for path, recorded in digests:
            with self.subTest(path=path):
                full = sbom.REPO_ROOT / path
                self.assertTrue(full.is_file(), f"{path} is recorded but absent")
                self.assertEqual(
                    hashlib.sha256(full.read_bytes()).hexdigest(), recorded
                )

    def test_every_vendored_file_records_a_digest(self) -> None:
        recorded = {path for path, _ in sbom.recorded_digests()}
        present = {
            str(p.relative_to(sbom.REPO_ROOT))
            for p in sorted((sbom.REPO_ROOT / "ui/vendor").iterdir())
            if p.suffix == ".js"
        }
        self.assertTrue(present)
        self.assertEqual(present - recorded, set())

    def test_vendored_bundles_ship_their_license_grant(self) -> None:
        # MIT requires the copyright notice and permission text to travel with
        # the software, and Apache-2.0 requires its own copy plus attribution
        # (§4) on distribution. A minifier strips both: of the eight bundles
        # embedded in the binary, three carried no license text at all, and
        # three.js was down to an SPDX identifier that names a license without
        # reproducing it. THIRD_PARTY_LICENSES.md claimed they all kept their
        # upstream headers, so the claim read as the compliance story and
        # nothing checked the bytes. Each one now has a notice in-file or a
        # LICENSE shipped beside it.
        for w in sbom.vendored_web():
            path = "ui/vendor/" + w["file"]
            with self.subTest(file=w["file"]):
                if sbom.carries_license_notice(path):
                    continue
                package = w["upstream"].strip()
                license_copy = sbom.vendored_license_copy(package)
                self.assertIsNotNone(
                    license_copy,
                    f"{path} carries no license notice and no LICENSE is "
                    f"shipped for {package}",
                )
                self.assertIn("ui/vendor/licenses/", license_copy)
                self.assertTrue((sbom.REPO_ROOT / license_copy).is_file())

    def test_shipped_license_copies_match_the_pinned_release(self) -> None:
        # A copy is only worth shipping if it is the grant covering the bytes
        # beside it. Each source is a devDependency pinned to the exact release
        # the vendored file came from (the test above in this class ties those
        # two together), so a LICENSE copied from another version is the one
        # thing this catches.
        declared = json.loads(sbom.read("package.json"))["devDependencies"]
        shipped = {}
        for path, _ in sbom.recorded_license_copies():
            package = next(
                (
                    w["upstream"].strip()
                    for w in sbom.vendored_web()
                    if sbom.vendored_license_copy(w["upstream"].strip()) == path
                ),
                None,
            )
            self.assertIsNotNone(package, f"{path} covers no vendored file")
            shipped[package] = path
        self.assertTrue(shipped, "no vendored license copy is recorded")
        for package, path in shipped.items():
            with self.subTest(package=package):
                # The package is a devDependency, which is where the bytes and
                # their types come from; a copy for a package nothing pins has
                # no release to be verbatim from.
                self.assertIn(package, declared)
                installed = sbom.REPO_ROOT / "node_modules" / package / "LICENSE"
                self.assertTrue(
                    installed.is_file(),
                    f"{installed} is absent; run 'bun install --frozen-lockfile'",
                )
                self.assertEqual(
                    hashlib.sha256((sbom.REPO_ROOT / path).read_bytes()).hexdigest(),
                    hashlib.sha256(installed.read_bytes()).hexdigest(),
                    f"{path} is not the LICENSE of the pinned {package}",
                )
        # Each copy has to be reachable from the bundle it covers, or it is
        # inventory nobody is pointed at.
        for w in sbom.vendored_web():
            if sbom.carries_license_notice("ui/vendor/" + w["file"]):
                continue
            with self.subTest(file=w["file"]):
                self.assertIn(w["upstream"].strip(), shipped)

    def test_license_copies_reach_the_document(self) -> None:
        # A grant that lives in a file but not in the SBOM is invisible to
        # every consumer of the document, and the document is what a scanner
        # reads. The copy is a property of the component it covers, not a
        # component of its own, and its digest rides as a property too:
        # "hashes" is what every consumer reads as the package's own lockfile
        # integrity, which a sibling grant is not.
        recorded = dict(sbom.recorded_license_copies())
        carried = {}
        for c in self.components.values():
            paths, digests = {}, {}
            for prop in c.get("properties", []):
                if prop["name"] == "clanker:license-path":
                    paths["path"] = prop["value"]
                if prop["name"] == "clanker:license-sha256":
                    digests["sha"] = prop["value"]
            if paths:
                carried[c["name"]] = (paths["path"], digests.get("sha"), c)
        # Both sides empty would satisfy the comparison below without the
        # document carrying anything, so each is checked on its own.
        self.assertTrue(recorded, "no vendored license copy is recorded")
        self.assertTrue(carried, "no vendored license copy reached the document")
        self.assertEqual(
            {p for p, _, _ in carried.values()}, set(recorded),
            "every shipped grant must be named in the document",
        )
        for name, (path, sha, _) in carried.items():
            with self.subTest(package=name):
                self.assertEqual(sha, recorded[path])

    def test_web_vendor_digests_reach_the_document(self) -> None:
        # A digest that stays in the README is a promise in prose; a consumer
        # or scanner reads the document, so the hash has to be in it.
        for w in sbom.vendored_web():
            component = next(
                c for c in self.components.values() if c["name"] == w["upstream"].strip()
            )
            with self.subTest(file=w["file"]):
                self.assertIn(
                    "ui/vendor/" + w["file"],
                    [p["value"] for p in component["properties"]
                     if p["name"] == "clanker:vendor-path"],
                )
                self.assertIn(
                    w["sha256"],
                    [p["value"] for p in component["properties"]
                     if p["name"].startswith("clanker:sha256-")],
                )


if __name__ == "__main__":
    unittest.main()
