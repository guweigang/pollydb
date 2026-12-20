import unittest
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


if __name__ == "__main__":
    unittest.main()
