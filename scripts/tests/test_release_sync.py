#!/usr/bin/env python3
"""Tests of scripts/release_sync.py: python3 -m unittest discover -s scripts/tests

Every secret-shaped value here is made up at run time from pieces, so nothing in the repository looks like a key to a scanner.
"""
import base64
import io
import json
import os
import zipfile
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import release_sync  # noqa: E402


def jwt(role):
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()
    return f"{part({'alg': 'HS256', 'typ': 'JWT'})}.{part({'iss': 'supabase-demo', 'role': role, 'exp': 1983812996})}.{'s' * 43}"


PUBLISHABLE = "sb_" + "publishable_" + "A1b2C3d4E5f6G7h8I9j0"
SECRET = "sb_" + "secret_" + "Z9y8X7w6V5u4T3s2"
TURNSTILE_SECRET = "0x4" + "A" * 7 + "B" * 10 + "c" * 15
TURNSTILE_SITE = "0x4" + "A" * 7 + "B" * 14


class ConfigTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def config(self, text):
        path = Path(self.dir.name) / "release.conf"
        path.write_text(text)
        return path

    def test_reads_the_url_and_the_publishable_key(self):
        path = self.config(f"# Lekon release\nLEKON_SUPABASE_URL=https://abcdefgh.supabase.co/\n\nLEKON_SUPABASE_PUBLISHABLE_KEY={PUBLISHABLE}\n")
        self.assertEqual(release_sync.read_config(path), ("https://abcdefgh.supabase.co", PUBLISHABLE))

    def test_a_legacy_anon_jwt_is_accepted(self):
        path = self.config(f"LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\nLEKON_SUPABASE_PUBLISHABLE_KEY={jwt('anon')}\n")
        self.assertEqual(release_sync.read_config(path)[1], jwt("anon"))

    def test_secret_keys_are_refused(self):
        for key in (SECRET, jwt("service_role"), jwt("supabase_admin"), "not a key", "plainword"):
            with self.subTest(key=key[:16]):
                path = self.config(f"LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\nLEKON_SUPABASE_PUBLISHABLE_KEY={key}\n")
                with self.assertRaises(release_sync.Refused):
                    release_sync.read_config(path)

    def test_only_an_https_project_address(self):
        for url in ("http://abcdefgh.supabase.co", "https://abcdefgh.supabase.co/rest/v1", "https://u:p@abcdefgh.supabase.co", "abcdefgh.supabase.co",
                    "https://abcdefgh.supabase.co?x=1"):
            with self.subTest(url=url):
                path = self.config(f"LEKON_SUPABASE_URL={url}\nLEKON_SUPABASE_PUBLISHABLE_KEY={PUBLISHABLE}\n")
                with self.assertRaises(release_sync.Refused):
                    release_sync.read_config(path)

    def test_nothing_else_belongs_in_the_file(self):
        for extra in ("SUPABASE_SERVICE_ROLE_KEY=x", "LEKON_DB_PASSWORD=x", "export LEKON_SUPABASE_URL=https://x.supabase.co", "garbage"):
            with self.subTest(extra=extra):
                path = self.config(f"LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\nLEKON_SUPABASE_PUBLISHABLE_KEY={PUBLISHABLE}\n{extra}\n")
                with self.assertRaises(release_sync.Refused):
                    release_sync.read_config(path)

    def test_both_values_are_needed(self):
        with self.assertRaises(release_sync.Refused):
            release_sync.read_config(self.config("LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\n"))
        with self.assertRaises(release_sync.Refused):
            release_sync.read_config(Path(self.dir.name) / "missing.conf")

    def test_a_file_inside_the_repository_is_refused(self):
        inside = release_sync.REPO / "build" / f"release-test-{os.getpid()}.conf"
        inside.parent.mkdir(exist_ok=True)
        inside.write_text(f"LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\nLEKON_SUPABASE_PUBLISHABLE_KEY={PUBLISHABLE}\n")
        self.addCleanup(inside.unlink)
        with self.assertRaises(release_sync.Refused):
            release_sync.read_config(inside)

    def test_apply_and_clear_write_the_info_plist(self):
        plist = Path(self.dir.name) / "Info.plist"
        with plist.open("wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "app.lekon.mac"}, handle)
        path = self.config(f"LEKON_SUPABASE_URL=https://abcdefgh.supabase.co\nLEKON_SUPABASE_PUBLISHABLE_KEY={PUBLISHABLE}\n")
        self.assertEqual(release_sync.main(["", "apply", str(path), str(plist)]), 0)
        data = plistlib.loads(plist.read_bytes())
        self.assertEqual((data["LekonSupabaseURL"], data["LekonSupabasePublishableKey"], data["CFBundleIdentifier"]),
                         ("https://abcdefgh.supabase.co", PUBLISHABLE, "app.lekon.mac"))
        self.assertEqual(release_sync.main(["", "clear", str(plist)]), 0)
        self.assertEqual(plistlib.loads(plist.read_bytes()), {"CFBundleIdentifier": "app.lekon.mac"})


class ScanTests(unittest.TestCase):
    def bundle(self, files):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name) / "Lekon.app"
        for name, data in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data if isinstance(data, bytes) else data.encode())
        return root

    def test_a_clean_local_only_bundle_passes(self):
        root = self.bundle({"Contents/MacOS/LekonApp": b"\x00\xcfLekonSupabaseURL\x00Sync is available in official Lekon releases.\x00",
                            "Contents/Info.plist": "<dict><key>CFBundleIdentifier</key><string>app.lekon.mac</string></dict>"})
        self.assertEqual(release_sync.scan(root, local_only=True), [])

    def test_a_configured_bundle_may_carry_the_url_and_publishable_key_only(self):
        plist = f"<key>LekonSupabaseURL</key><string>https://abcdefgh.supabase.co</string><key>LekonSupabasePublishableKey</key><string>{PUBLISHABLE}</string>"
        root = self.bundle({"Contents/Info.plist": plist, "Contents/MacOS/LekonApp": jwt("anon")})
        self.assertEqual(release_sync.scan(root), [])
        whats = {what for _, what in release_sync.scan(root, local_only=True)}
        self.assertEqual(whats, {"a publishable key in a local-only build", "a Supabase project address in a local-only build",
                                 "the sync configuration keys in a local-only build", "an anon key in a local-only build"})

    def test_every_kind_of_secret_is_found_in_any_file(self):
        cases = {
            "service role JWT": jwt("service_role"),
            "secret key": SECRET,
            "database URL": "postgresql://postgres." + "abcdefgh:" + "hunter2hunter2@aws-0-ap-northeast-2.pooler.supabase.com:5432/postgres",
            "password setting": "SUPABASE_DB_" + "PASSWORD=" + "hunter2hunter2",
            "Turnstile secret": TURNSTILE_SECRET,
            "Turnstile test secret": "1x" + "0" * 31 + "AA",
            "private key": "-----BEGIN " + "PRIVATE KEY-----",
        }
        for name, value in cases.items():
            with self.subTest(name):
                root = self.bundle({"Contents/Resources/deep/inside.bin": b"\x00\x01" + value.encode() + b"\xff"})
                self.assertTrue(release_sync.scan(root), name)

    def test_a_secret_inside_a_deflated_archive_is_found(self):
        inner = io.BytesIO()
        with zipfile.ZipFile(inner, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("server/config.json", json.dumps({"key": jwt("service_role"), "pad": "x" * 4000}))
        outer = io.BytesIO()
        with zipfile.ZipFile(outer, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("manifest.json", "{}")
            archive.writestr("nested.zip", inner.getvalue())
        self.assertNotIn(b"eyJ", outer.getvalue(), "deflated, the raw bytes hide the key")
        root = self.bundle({"Contents/Resources/Lekon.mcpb": outer.getvalue()})
        self.assertIn(("Contents/Resources/Lekon.mcpb!nested.zip!server/config.json", "a JWT with role 'service_role'"), release_sync.scan(root))

    def test_a_secret_stored_as_utf16_is_found_in_either_byte_order_and_alignment(self):
        for encoding in ("utf-16-le", "utf-16-be"):
            for prefix in (b"", b"\x00\x07\x01"):
                with self.subTest(encoding=encoding, odd=bool(len(prefix) % 2)):
                    data = prefix + jwt("service_role").encode(encoding) + b"\x00\x00" + SECRET.encode(encoding)
                    self.assertNotIn(b"eyJ", data)
                    root = self.bundle({"Contents/Resources/strings.bin": data})
                    whats = {what for _, what in release_sync.scan(root)}
                    self.assertIn("a JWT with role 'service_role'", whats)
                    self.assertIn("a Supabase secret key", whats)

    def test_a_clean_archive_and_utf16_text_pass(self):
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as handle:
            handle.writestr("manifest.json", json.dumps({"name": "Lekon"}))
        root = self.bundle({"Contents/Resources/Lekon.mcpb": archive.getvalue(),
                            "Contents/Resources/text.bin": "Sync is available in official Lekon releases.".encode("utf-16-le")})
        self.assertEqual(release_sync.scan(root, local_only=True), [])

    def test_a_turnstile_site_key_is_no_secret(self):
        root = self.bundle({"Contents/Resources/page.html": TURNSTILE_SITE})
        self.assertEqual(release_sync.scan(root), [])

    def test_the_exact_keychain_secret_is_found(self):
        password = "correct" + "-horse-" + "battery"
        root = self.bundle({"Contents/MacOS/LekonApp": b"\x00" + password.encode() + b"\x00"})
        self.assertEqual(release_sync.scan(root, exact=[password.encode()]), [("Contents/MacOS/LekonApp", "the exact value of a secret from the login keychain")])
        self.assertEqual(release_sync.scan(root, exact=[b"something else"]), [])


if __name__ == "__main__":
    unittest.main()
