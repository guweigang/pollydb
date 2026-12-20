"""Offline tests for publishing validated archives without creating a real release."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import publish_tag as publisher


class TagPublicationTest(unittest.TestCase):
    tag = "v0.2.1"

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        for name in publisher.packages(self.tag):
            folder = self.root / ("desktop" if "-desktop-" in name else "release")
            folder.mkdir(exist_ok=True)
            (folder / name).write_bytes(name.encode())
        with patch("builtins.print"):
            publisher.prepare(self.root)
        self.remote = {}
        self.commands = []
        self.releases = [dict(tagName="v0.2.0", isLatest=True, isDraft=False, isPrerelease=False)]
        for mock in (patch.object(publisher, "gh", self.github), patch.object(publisher, "verify_ref")):
            mock.start()
            self.addCleanup(mock.stop)

    def github(self, command, action, *args):
        self.assertEqual(command, "release")
        self.commands.append(action)
        if action == "list":
            return json.dumps(self.releases)
        if action == "view":
            return json.dumps({"assets": [dict(name=n, digest=d) for n, d in self.remote.items()]})
        if action == "create":
            self.assertIn("--draft", args)
            self.assertIn("--generate-notes", args)
            self.releases.append(dict(tagName=self.tag, isDraft=True, isLatest=False, isPrerelease=False))
        elif action == "upload":
            for filename in args[1:]:
                path = Path(filename)
                self.assertNotIn(path.name, self.remote)
                self.remote[path.name] = publisher.checksum(path)
        elif action == "edit":
            self.assertEqual(len(self.remote), 9)
            self.assertIn("--draft=false", args)
            self.releases[-1]["isDraft"] = False
        else:
            self.fail(action)

    def test_release_and_retry(self):
        publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands, ["list", "create", "view", "upload", "view", "edit"])
        publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands.count("edit"), 1)
        self.assertEqual(self.commands.count("upload"), 1)

    def test_resume_draft_and_reject_conflicts(self):
        self.github("release", "create", self.tag, "--draft", "--generate-notes")
        archive = next((self.root / "release").iterdir())
        self.remote[archive.name] = "conflicting"
        with self.assertRaises(ValueError):
            publisher.publish(self.root, self.tag)
        self.assertNotIn("edit", self.commands)
        self.remote[archive.name] = publisher.checksum(archive)
        publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands.count("create"), 1)

    def test_changed_archive_invalidates_manifest(self):
        next((self.root / "release").iterdir()).write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands, [])

    def test_missing_linux_arm64(self):
        (self.root / "release" / f"pollydb-{self.tag}-linux-arm64.tar.gz").unlink()
        with self.assertRaises(ValueError):
            publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands, [])

    def test_version_guard(self):
        for tag in ("v0.2.1-rc1", "0.2.1", "v0.2.2"):
            with self.assertRaises(ValueError):
                publisher.prepare(self.root, tag)
        self.releases[0]["tagName"] = "v0.3.0"
        with self.assertRaises(ValueError):
            publisher.publish(self.root, self.tag)
        self.assertEqual(self.commands, ["list"])


class TagReferenceTest(unittest.TestCase):
    tag = "v0.2.1"

    @patch("subprocess.check_output")
    def test_tag_identity(self, output):
        for refs in ("head refs/tags/v0.2.1", "object refs/tags/v0.2.1\nhead refs/tags/v0.2.1^{}"):
            output.side_effect = [refs, "head"]
            publisher.verify_ref(self.tag)
        output.side_effect = ["moved refs/tags/v0.2.1", "head"]
        with self.assertRaises(ValueError):
            publisher.verify_ref(self.tag)


if __name__ == "__main__":
    unittest.main()
