#!/usr/bin/env python3
"""Tests of scripts/supabase-deleted-ledger.sh that need no database: python3 -m unittest discover -s scripts/tests

A file without the provenance line, or with a line that is not `user id,time`, is refused before any connection is opened (the URL
here goes nowhere). supabase/tests/ledger_check.sh tests the deletion itself against the local stack.
"""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "supabase-deleted-ledger.sh"
HEADER = "# lekon deleted-accounts ledger v1; source=export; from=db.example.test; written=2026-12-04T00:00:00Z"
ROW = "6f1b6a7e-0000-4000-8000-000000000001,2026-12-01 10:00:00+00"


class ApplyRefusesTests(unittest.TestCase):
    def apply(self, text):
        with tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False) as handle:
            handle.write(text)
        self.addCleanup(os.unlink, handle.name)
        return subprocess.run(["bash", str(SCRIPT), "apply", "--db-url", "postgresql://nobody@127.0.0.1:1/postgres", handle.name],
                              capture_output=True, text=True, env={**os.environ, "PGPASSWORD": "x", "PGCONNECT_TIMEOUT": "2"})

    def test_a_csv_without_the_provenance_line_is_refused(self):
        result = self.apply(ROW + "\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("provenance line", result.stderr)
        self.assertIn("Nothing was deleted", result.stderr)

    def test_a_ledger_with_a_line_that_is_not_an_id_and_a_time_is_refused(self):
        result = self.apply(HEADER + "\n" + ROW + "\nnot-an-id,2026-12-01\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not 'user id,deletion time'", result.stderr)

    def test_a_proper_ledger_gets_as_far_as_the_database(self):
        result = self.apply(HEADER + "\n" + ROW + "\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Ledger: lekon deleted-accounts ledger v1; source=export", result.stdout)
        self.assertNotIn("provenance line", result.stderr)


if __name__ == "__main__":
    unittest.main()
