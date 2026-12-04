#!/usr/bin/env python3
"""Tests of scripts/supabase-body-limit-check.sh against a stand-in server: python3 -m unittest discover -s scripts/tests"""
import http.server
import subprocess
import threading
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "supabase-body-limit-check.sh"


def serve(limit_bytes, postgrest_header=True):
    """A server that answers like the gateway (413, no PostgREST header) above `limit_bytes`, and like PostgREST below it."""
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            if length > limit_bytes:
                self.send_response(413)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return
            remaining = length
            while remaining:
                remaining -= len(self.rfile.read(min(remaining, 1 << 20)))
            body = b'{"code":"42501","message":"permission denied for function sync_push"}'
            self.send_response(401)
            if postgrest_header:
                self.send_header("Proxy-Status", "PostgREST; error=42501")
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class BodyLimitCheckTests(unittest.TestCase):
    def run_check(self, server):
        self.addCleanup(server.shutdown)
        return subprocess.run(["bash", str(SCRIPT), f"http://127.0.0.1:{server.server_address[1]}", "test-key"], capture_output=True, text=True)

    def test_a_gateway_that_lets_4_mb_through_passes(self):
        result = self.run_check(serve(8 * 1024 * 1024))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("64 MB: HTTP 413", result.stdout)
        self.assertIn("The gateway stops very large bodies", result.stdout)

    def test_a_gateway_413_below_4_5_mb_is_a_problem(self):
        result = self.run_check(serve(4 * 1024 * 1024))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("4.5 MB: HTTP 413", result.stdout)

    def test_an_answer_without_the_postgrest_header_is_inconclusive_not_the_gateway(self):
        result = self.run_check(serve(1 << 40, postgrest_header=False))
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertNotIn("stopped by the gateway", result.stdout)

    def test_no_answer_is_inconclusive(self):
        result = subprocess.run(["bash", str(SCRIPT), "http://127.0.0.1:9", "test-key"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertNotIn("stopped by the gateway", result.stdout)


if __name__ == "__main__":
    unittest.main()
