#!/usr/bin/env python3
"""Self-test of the rig's own plumbing: no simulator, no LMS, a few seconds.

    python3 scripts/smoke/test_rig.py

A local fake JSON-RPC server answers the way lms-test did on 2026-12-24
(gzip bodies nobody asked for), commands that never end are cut off, and the
build folder differs per checkout.
"""
import gzip
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import appinfo  # noqa: E402
import smoke  # noqa: E402

GOOD = {"id": 1, "result": {"players_loop": [{"name": "p", "playerid": "aa", "connected": 1}], "title": "Ünïcödé"}}


class FakeLMS(http.server.BaseHTTPRequestHandler):
    replies = []      # one (body bytes, headers dict) per request, then GOOD
    seen = []         # Accept-Encoding of every request

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        FakeLMS.seen.append(self.headers.get("Accept-Encoding"))
        body, headers = FakeLMS.replies.pop(0) if FakeLMS.replies else (json.dumps(GOOD).encode(), {})
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class JSONRPC(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeLMS)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def oracle(self, curl):
        o = smoke.Oracle("127.0.0.1", self.server.server_address[1])
        o.use_curl = curl
        return o

    def both(self, replies):
        for curl in (False, True):
            FakeLMS.replies = list(replies)
            FakeLMS.seen = []
            with self.subTest(curl=curl):
                yield self.oracle(curl)

    def test_plain(self):
        for o in self.both([]):
            self.assertEqual(o.rpc(["serverstatus", 0, 99]), GOOD["result"])
            self.assertEqual(FakeLMS.seen, ["identity"])   # identity is what the rig asks for

    def test_gzip_labelled(self):
        z = gzip.compress(json.dumps(GOOD).encode())
        for o in self.both([(z, {"Content-Encoding": "gzip"})]):
            self.assertEqual(o.rpc(["status"]), GOOD["result"])
            self.assertEqual(len(FakeLMS.seen), 1)   # read at once, not on the retry

    def test_gzip_unlabelled(self):
        z = gzip.compress(json.dumps(GOOD).encode())
        self.assertEqual(z[1], 0x8b)   # the byte of the 2026-12-24 UnicodeDecodeError
        for o in self.both([(z, {})]):
            self.assertEqual(o.rpc(["status"]), GOOD["result"])
            self.assertEqual(len(FakeLMS.seen), 1)

    def test_garbage_is_asked_again(self):
        for bad in (b"\x1f\x8bnot gzip at all", b"\xff\xfe\x00junk", b"[1, 2]", b"", gzip.compress(b"{broken")):
            for o in self.both([(bad, {})]):
                self.assertEqual(o.rpc(["status"]), GOOD["result"])
                self.assertEqual(len(FakeLMS.seen), 2)

    def test_garbage_twice_is_a_failed_request_not_a_crash(self):
        for o in self.both([(b"\x1f\x8bxx", {}), (b"\x1f\x8bxx", {})]):
            with self.assertRaises(OSError):
                o.rpc(["status"])


class Waits(unittest.TestCase):
    def test_run_ends_a_command_and_its_children(self):
        marker = f"86400.{os.getpid()}"   # a sleep nobody else runs
        t0 = time.time()
        with self.assertRaises(smoke.CheckFailed):
            # like `simctl spawn … log stream`: a child that never ends, pipes held open
            smoke.run(["sh", "-c", f"sleep {marker} & wait"], timeout=1)
        self.assertLess(time.time() - t0, 5)
        time.sleep(0.3)
        left = subprocess.run(["pgrep", "-f", f"sleep {marker}"], capture_output=True, text=True).stdout.split()
        self.assertEqual(left, [], "the command's child outlived the deadline")

    def test_run_check(self):
        self.assertEqual(smoke.run(["sh", "-c", "echo hi"]).stdout, "hi\n")
        with self.assertRaises(smoke.CheckFailed):
            smoke.run(["sh", "-c", "echo no >&2; exit 3"], check=True)

    def test_run_has_no_stdin(self):
        self.assertEqual(smoke.run(["cat"], timeout=5).stdout, "")   # would block on a terminal

    def test_scenario_limit(self):
        t0 = time.time()
        with self.assertRaises(smoke.CheckFailed):
            with smoke.scenario_limit(1):
                time.sleep(30)
        self.assertLess(time.time() - t0, 5)
        with smoke.scenario_limit(1):
            pass
        time.sleep(1.2)   # the alarm was cancelled

    def test_app_log_is_stopped(self):
        with tempfile.NamedTemporaryFile() as f:
            real, smoke.SIM_NAME = smoke.SIM_NAME, "no-such-simulator"
            try:
                smoke.start_app_log(f.name, limit=2)
                pid = smoke._app_log.pid
                smoke.stop_app_log()
            finally:
                smoke.SIM_NAME = real
            self.assertIsNone(smoke._app_log)
            with self.assertRaises(OSError):
                os.kill(pid, 0)


class Runner(unittest.TestCase):
    known = ["O1", "O6", "O32", "P1", "C4"]

    def test_order_and_repeats(self):
        order, fresh, log = smoke.parse_args(["p1", "O32", "P1", "O6"], self.known, {"O1"})
        self.assertEqual((order, fresh, log), (["P1", "O32", "P1", "O6"], set(), None))

    def test_default(self):
        self.assertEqual(smoke.parse_args([], self.known, {"O1", "O6"})[0], ["O1", "O6"])

    def test_fresh(self):
        self.assertEqual(smoke.parse_args(["--fresh", "O6", "C4"], self.known, set())[1], {"O6", "C4"})
        self.assertEqual(smoke.parse_args(["--fresh=c4", "O6", "C4"], self.known, set())[1], {"C4"})
        self.assertEqual(smoke.parse_args(["--app-log", "/tmp/x", "O6"], self.known, set())[2], "/tmp/x")

    def test_unknown(self):
        for bad in (["O99"], ["--fresh=O99", "O1"], ["--what"], ["--app-log"]):
            with self.assertRaises(SystemExit):
                smoke.parse_args(bad, self.known, set())


class Build(unittest.TestCase):
    def test_one_build_folder_per_checkout(self):
        a, b = appinfo.default_dd("/w/one/LMS_StreamTest"), appinfo.default_dd("/w/two/LMS_StreamTest")
        self.assertNotEqual(a, b)
        self.assertEqual(a, appinfo.default_dd("/w/one/LMS_StreamTest"))
        self.assertFalse(os.path.commonpath([a, appinfo.ROOT]) == appinfo.ROOT)   # outside the repo

    def test_fingerprint_follows_the_binary(self):
        with tempfile.TemporaryDirectory() as d:
            app = os.path.join(d, "LMS_StreamTest.app")
            os.mkdir(app)
            self.assertIsNone(appinfo.fingerprint(app))
            for name, data in (("LMS_StreamTest", b"stub"), ("LMS_StreamTest.debug.dylib", b"code 1")):
                with open(os.path.join(app, name), "wb") as f:
                    f.write(data)
            one = appinfo.fingerprint(app)
            with open(os.path.join(app, "Info.plist"), "w") as f:
                f.write("not code")
            self.assertEqual(one, appinfo.fingerprint(app))
            with open(os.path.join(app, "LMS_StreamTest.debug.dylib"), "wb") as f:
                f.write(b"code 2")
            self.assertNotEqual(one, appinfo.fingerprint(app))

    def test_source_state_ignores_the_rig(self):
        with tempfile.TemporaryDirectory() as d:
            def git(*a):
                subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", *a],
                               check=True, capture_output=True)
            git("init", "-q")
            os.makedirs(os.path.join(d, "scripts"))
            os.makedirs(os.path.join(d, "App"))
            for path, text in (("App/a.swift", "1"), ("scripts/rig.py", "1"), ("README.md", "1")):
                with open(os.path.join(d, path), "w") as f:
                    f.write(text)
            git("add", "-A")
            git("commit", "-qm", "one")
            base = appinfo.source_state(d)
            self.assertFalse(base["dirty"])
            for path in ("scripts/rig.py", "README.md"):
                with open(os.path.join(d, path), "w") as f:
                    f.write("2")
            git("commit", "-qam", "rig only")
            self.assertEqual(appinfo.source_state(d)["src"], base["src"])   # another commit, the same app
            with open(os.path.join(d, "App/a.swift"), "w") as f:
                f.write("2")
            changed = appinfo.source_state(d)
            self.assertTrue(changed["dirty"])
            self.assertNotEqual(changed["src"], base["src"])
            with open(os.path.join(d, "App/new.swift"), "w") as f:
                f.write("x")
            self.assertNotEqual(appinfo.source_state(d)["src"], changed["src"])   # untracked source counts


if __name__ == "__main__":
    unittest.main(verbosity=2)
