#!/usr/bin/env python3
"""Self-test of asc.py distribute against a fake App Store Connect.

    python3 scripts/testflight/test_asc.py

Everything stays on 127.0.0.1: no key, no config and nothing sent to Apple.
"""
import contextlib
import http.server
import io
import json
import os
import sys
import threading
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asc  # noqa: E402

GROUP_ADD = "POST /betaGroups/g1/relationships/builds"
REVIEW = "POST /betaAppReviewSubmissions"
BUILDS = "GET /builds"
NO_BUILD = (404, {"errors": [{"code": "NOT_FOUND", "detail": "There is no resource of type 'builds'"}]})
HANG_UP = (0, None)

GOOD = {
    "GET /apps": {"data": [{"id": "app"}]},
    "GET /apps/app/betaGroups": {"data": [{"id": "g1", "attributes": {"name": "Testers", "isInternalGroup": False}}]},
    BUILDS: {"data": [{"id": "b1", "attributes": {"processingState": "VALID"}}]},
}


class FakeASC(http.server.BaseHTTPRequestHandler):
    trouble = {}   # request -> replies (status, body) given before the good one
    seen = []

    def answer(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        request = f"{self.command} {self.path.split('?')[0]}"
        FakeASC.seen.append(request)
        waiting = FakeASC.trouble.get(request)
        status, body = waiting.pop(0) if waiting else (200, GOOD.get(request, {}))
        if status == 0:
            self.close_connection = True
            return
        self.send_response(status)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    do_GET = do_POST = answer

    def log_message(self, *_):
        pass


class Distribute(unittest.TestCase):
    def run_distribute(self, trouble):
        """(exit message or None, printed text)"""
        FakeASC.trouble, FakeASC.seen = trouble, []
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeASC)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        argv = ["asc.py", "distribute", "--platform", "ios", "--version", "1.8.2", "--build", "10", "--groups", "Testers"]
        out = io.StringIO()
        try:
            with mock.patch.object(asc, "BASE", f"http://127.0.0.1:{server.server_port}"), \
                    mock.patch.object(asc, "make_token", lambda _: "fake"), \
                    mock.patch.object(asc, "load_config", lambda: {}), \
                    mock.patch.object(asc.time, "sleep", lambda _: None), \
                    mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out):
                asc.main()
            return None, out.getvalue()
        except SystemExit as e:
            return str(e), out.getvalue()
        finally:
            server.shutdown()
            server.server_close()

    def test_build_not_found_right_after_valid(self):
        failed, out = self.run_distribute({GROUP_ADD: [NO_BUILD, NO_BUILD]})
        self.assertIsNone(failed)
        self.assertIn("Added to Testers", out)
        self.assertIn("Submitted for TestFlight beta review", out)

    def test_server_error_and_dropped_connection(self):
        failed, out = self.run_distribute({BUILDS: [HANG_UP, (503, {})], REVIEW: [(500, {})]})
        self.assertIsNone(failed)
        self.assertIn("Submitted for TestFlight beta review", out)

    def test_lasting_error_fails_and_says_how_to_finish(self):
        for request in (GROUP_ADD, REVIEW):
            failed, _ = self.run_distribute({request: [NO_BUILD] * 99})
            self.assertIn("asc.py distribute --platform ios --version 1.8.2 --build 10 --groups Testers", failed or "")

    def test_refusal_is_not_repeated(self):
        failed, _ = self.run_distribute({GROUP_ADD: [(403, {})] * 99})
        self.assertIn("HTTP 403", failed)
        self.assertEqual(FakeASC.seen.count(GROUP_ADD), 1)

    def test_already_submitted_is_fine(self):
        failed, out = self.run_distribute({REVIEW: [(409, {})]})
        self.assertIsNone(failed)
        self.assertIn("not accepted", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
