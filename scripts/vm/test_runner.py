import hashlib
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import runner


class FixtureSeedTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.host = Path(temp.name).resolve() / "host"
        self.guest = self.host.parent / "guest"
        self.guest.mkdir()
        self.artwork = b"draw();"
        digest = hashlib.sha256(self.artwork).hexdigest()
        self.script = Path("build/test-artwork-sources/ArtworkScripts") / f"{digest}.js"
        self.manifest = Path("build/test-collection-manifests/CollectionManifests/sample.json")
        self.valid = b'{"version":2,"count":2,"firstId":"1","hash":["abc",null]}\n'
        self.stale = b'{"version":2,"count":1,"firstId":"1","hash":["abc"]}\n'
        for root in (self.host, self.guest):
            for path in (self.script, self.manifest):
                (root / path).parent.mkdir(parents=True)
        catalog = self.host / "Suggested Items/items.json"
        catalog.parent.mkdir()
        catalog.write_text(json.dumps([{
            "internal_slug": "sample", "manifestTokenCount": 2,
            "aspectRatio": [1, 1], "hasUniformAspectRatio": True,
            "script": {"kind": "js", "expectedByteCount": len(self.artwork), "sha256": digest},
        }]))

    def stage(self, suite, *, hydrate=False, capture_output=False):
        with tempfile.TemporaryFile() as archive:
            with patch.object(runner, "ROOT", self.host), patch.object(
                    runner.subprocess, "check_output", return_value=b"Suggested Items/items.json\0"):
                runner.snapshot(archive, suite)
            with tarfile.open(fileobj=archive) as contents:
                contents.extractall(self.guest)
        command = ["node", runner.TOOLS / "seed-fixtures.mjs"]
        if hydrate:
            command.append("--hydrate")
        subprocess.run(command, cwd=self.guest, check=True, capture_output=capture_output)

    def test_oversized_descriptor_leaves_both_staged_caches_untouched(self):
        (self.host / self.script).write_bytes(self.artwork)
        (self.host / self.manifest).write_bytes(self.valid)
        catalog = self.host / "Suggested Items/items.json"
        items = json.loads(catalog.read_text())
        items.append({"internal_slug": "oversize", "manifestTokenCount": 1_000_001})
        catalog.write_text(json.dumps(items))
        for hydrate in (False, True):
            with self.subTest(hydrate=hydrate):
                with self.assertRaises(subprocess.CalledProcessError) as failure:
                    self.stage("ios", hydrate=hydrate, capture_output=True)
                self.assertIn(b"oversize: invalid manifestTokenCount", failure.exception.stderr)
                for path in (self.script, self.manifest):
                    self.assertFalse((self.guest / path).exists())
                    self.assertTrue((self.guest / ".vm-fixtures" / path).is_file())

    def test_stale_host_fixtures_cannot_overwrite_guest_repairs(self):
        (self.host / self.script).write_bytes(b"junk();")
        (self.host / self.manifest).write_bytes(self.stale)
        self.stage("macos")
        self.assertFalse((self.guest / self.script).exists())
        self.assertFalse((self.guest / self.manifest).exists())
        (self.guest / self.script).write_bytes(self.artwork)
        (self.guest / self.manifest).write_bytes(self.valid)
        self.stage("exec")
        self.assertEqual((self.guest / self.script).read_bytes(), self.artwork)
        self.assertEqual((self.guest / self.manifest).read_bytes(), self.valid)

    def test_valid_seeds_fill_missing_or_corrupt_files_but_keep_valid_guest_data(self):
        (self.host / self.script).write_bytes(self.artwork)
        (self.host / self.manifest).write_bytes(self.valid)
        (self.guest / self.manifest).write_bytes(self.stale)
        self.stage("exec")
        self.assertEqual((self.guest / self.script).read_bytes(), self.artwork)
        self.assertEqual((self.guest / self.manifest).read_bytes(), self.valid)
        (self.guest / self.script).write_bytes(b"junk();")
        (self.host / self.manifest).write_bytes(self.valid.replace(b'"firstId":"1"', b'"firstId":"3"'))
        self.stage("all", hydrate=True)
        self.assertEqual((self.guest / self.script).read_bytes(), self.artwork)
        self.assertEqual((self.guest / self.manifest).read_bytes(), self.valid)

    def test_same_count_seeds_repair_format_missing_hashes_and_aspect_ratio_drift(self):
        (self.host / self.script).write_bytes(self.artwork)
        for stale in (
            self.valid.rstrip(),
            b'{"version":2,"count":2,"firstId":"1"}\n',
            b'{"version":2,"count":2,"firstId":"1","hash":["abc",null],"aspectRatio":[null,[1,2]]}\n',
        ):
            with self.subTest(stale=stale):
                (self.host / self.manifest).write_bytes(self.valid)
                (self.guest / self.manifest).write_bytes(stale)
                self.stage("ios", hydrate=True)
                self.assertEqual((self.guest / self.manifest).read_bytes(), self.valid)
                subprocess.run(["node", runner.TOOLS.parent / "update-token-metadata.mjs",
                                "--items-path", "Suggested Items/items.json",
                                "--manifest-directory", self.manifest.parent, "--check"],
                               cwd=self.guest, check=True, stdout=subprocess.DEVNULL)


class LauncherCacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = self.root / "state"
        self.state.mkdir()

    def build(self, worktree, source, rights):
        tools = self.root / worktree
        tools.mkdir(exist_ok=True)
        for name, contents in [("VMHost.swift", source), ("virtualization.entitlements", rights)]:
            path = tools / name
            path.write_bytes(contents)
            os.utime(path, (1, 1))
        with patch.multiple(runner, STATE=self.state, TOOLS=tools):
            return runner.build_launcher()

    @staticmethod
    def compile_launcher(command, *args, **kwargs):
        if command == "/usr/bin/xcrun":
            args[-1].write_bytes(args[-3].read_bytes())

    def test_worktrees_share_only_identical_builds_at_equal_timestamps(self):
        with patch.object(runner, "run", side_effect=self.compile_launcher) as run:
            first = self.build("a", b"first", b"rights")
            second = self.build("b", b"second", b"rights")
            self.assertEqual(second.read_bytes(), b"second")
            self.assertNotEqual(first, second)
            self.assertNotEqual(second, self.build("b", b"second", b"changed"))
            run.reset_mock()
            self.assertEqual(self.build("b", b"first", b"rights"), first)
            run.assert_not_called()

    def test_failed_signing_never_publishes_a_launcher(self):
        def fail_signing(command, *args, **kwargs):
            if command == "/usr/bin/codesign":
                raise RuntimeError("Signing failed")
            self.compile_launcher(command, *args, **kwargs)

        with patch.object(runner, "run", side_effect=fail_signing):
            with self.assertRaisesRegex(RuntimeError, "Signing failed"):
                self.build("a", b"first", b"rights")
        self.assertEqual(list(self.state.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
