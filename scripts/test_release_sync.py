import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import release_sync as sync


class ReleaseSyncTest(unittest.TestCase):
    tag = "v0.3.0"

    def setUp(self):
        self.names = sync.packages(self.tag)
        self.hashes = {name: sync.digest(name.encode()) for name in self.names}

    def test_requires_linux_arm64(self):
        self.assertEqual(len(self.names), 8)
        self.names.remove("pollydb-v0.3.0-linux-arm64.tar.gz")
        self.assertIsNone(sync.checksums(self.tag, dict.fromkeys(self.names)))

    def test_rejects_duplicate_and_wrong_checksum(self):
        manifest = "".join(f"{h}  {n}\n" for n, h in self.hashes.items()).encode()
        sync.validate(manifest, self.hashes)
        for bad in (manifest + manifest, b"!" + manifest[1:]):
            with self.assertRaises(ValueError):
                sync.validate(bad, self.hashes)

    @patch.object(sync, "sync_refs")
    @patch.object(sync, "request")
    @patch.object(sync, "upload")
    @patch.object(sync, "download", side_effect=lambda name: name.encode())
    def test_resume_and_conflict(self, download, upload, request, refs):
        release = dict(tag_name=self.tag)
        assets = {n: dict(browser_download_url=n) for n in self.names}
        existing = [dict(name=n, hash_value=h) for n, h in self.hashes.items()]
        target = dict(id="123", assets=existing[:-1], draft=True)
        request.side_effect = [target, dict(assets=existing), {}]
        sync.mirror(release, assets, self.hashes)
        missing = existing[-1]["name"]
        upload.assert_called_once_with(sync.API + "/123", missing, missing.encode())
        self.assertEqual(request.call_args.args[-1], "PATCH")
        request.side_effect = [dict(target, assets=existing, draft=False), dict(assets=existing)]
        sync.mirror(release, assets, self.hashes)
        self.assertEqual(upload.call_count, 1)
        existing[0]["hash_value"] = "conflict"
        request.side_effect = [target]
        with self.assertRaises(ValueError):
            sync.mirror(release, assets, self.hashes)
        self.assertEqual(upload.call_count, 1)

    @patch.object(sync.time, "sleep")
    @patch.object(sync, "request")
    def test_wait_for_triggered_build(self, request, sleep):
        request.side_effect = [dict(success=True, sn="cnb-123"), dict(status="running"),
                               dict(status="success")]
        sync.trigger_mirror(self.tag)
        self.assertEqual(request.call_args_list[0].args[1]["env"]["POLLY_RELEASE_TAG"], self.tag)
        self.assertEqual([call.args[0] for call in request.call_args_list[1:]],
                         [sync.BUILD + "/status/cnb-123"] * 2)

    @patch.object(sync.time, "sleep")
    @patch.object(sync, "request")
    def test_trigger_accepted_but_failed(self, request, sleep):
        request.side_effect = [dict(success=True, sn="cnb-123"), dict(status="failed")]
        with self.assertRaises(RuntimeError):
            sync.trigger_mirror(self.tag)

    @patch.object(sync, "trigger_mirror")
    @patch.object(sync, "request")
    def test_incomplete_release_does_not_trigger(self, request, trigger):
        request.return_value = dict(tag_name=self.tag, draft=False, prerelease=False, assets=[])
        sync.run("publish")
        trigger.assert_not_called()

    @patch.object(sync, "trigger_mirror")
    @patch.object(sync, "request")
    def test_website_updates_only_after_public_verification(self, request, trigger):
        manifest = "".join(f"{h}  {n}\n" for n, h in self.hashes.items()).encode()
        files = {n: n.encode() for n in self.names}
        files["SHA256SUMS"] = manifest
        assets = [dict(name=n, digest="sha256:" + sync.digest(data),
                       browser_download_url="github/" + n) for n, data in files.items()]
        request.return_value = dict(tag_name=self.tag, draft=False, prerelease=False, assets=assets)

        def download(url):
            if url.startswith(sync.CNB):
                trigger.assert_called_with(self.tag)
            return files[url.rsplit("/", 1)[1]]

        with tempfile.TemporaryDirectory() as tmp, patch.object(sync, "VERSION", Path(tmp) / "release.txt"), patch.object(sync, "download", download):
            sync.VERSION.write_text("v0.2.0\n")
            name = next(iter(self.names))
            files[name] = b"corrupt"
            with self.assertRaisesRegex(ValueError, "Public CNB"):
                sync.run("publish")
            self.assertEqual(sync.VERSION.read_text(), "v0.2.0\n")
            files[name] = name.encode()
            sync.run("publish")
            self.assertEqual(sync.VERSION.read_text(), self.tag + "\n")


if __name__ == "__main__":
    unittest.main()
