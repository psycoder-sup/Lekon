#!/usr/bin/env python3
"""Tests of scripts/supabase-backup.sh that need no database: python3 -m unittest discover -s scripts/tests

The encryption check runs on disk images made exactly as docs/SYNC_OPERATIONS.md says (APFS sparse bundle, AES-256, passphrase on
stdin). The dump itself, the hidden partial folder and the retention are tested against the local stack by supabase/tests/restore_check.sh.
"""
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "supabase-backup.sh"


def make_image(path, passphrase=None):
    command = ["hdiutil", "create", "-size", "20m", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", "Lekon Backups Test", "-quiet"]
    if passphrase:
        command += ["-encryption", "AES-256", "-stdinpass"]
    subprocess.run(command + [str(path)], input=(passphrase or "").encode(), check=True)


class EncryptionCheckTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def check(self, image):
        return subprocess.run(["bash", str(SCRIPT), "--check-image", str(image)], capture_output=True, text=True)

    def test_an_encrypted_sparse_bundle_made_as_the_runbook_says_passes(self):
        image = Path(self.dir.name) / "lekon-sync.sparsebundle"
        make_image(image, passphrase="test passphrase 42")
        result = self.check(image)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_an_unencrypted_image_is_refused(self):
        image = Path(self.dir.name) / "plain.sparsebundle"
        make_image(image)
        result = self.check(image)
        self.assertEqual(result.returncode, 1)
        self.assertIn("not encrypted", result.stderr)

    def test_a_missing_image_is_refused(self):
        self.assertEqual(self.check(Path(self.dir.name) / "missing.sparsebundle").returncode, 1)


if __name__ == "__main__":
    unittest.main()
