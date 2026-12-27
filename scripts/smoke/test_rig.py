#!/usr/bin/env python3
"""Self-test of the rig's own plumbing: no simulator, no LMS, a few seconds.

    python3 scripts/smoke/test_rig.py

A local fake JSON-RPC server answers the way lms-test did on 2026-12-24
(gzip bodies nobody asked for), commands that never end are cut off, the
build folder differs per checkout, and the two rig lanes share nothing but
the LMS.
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
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import appinfo  # noqa: E402
import lane  # noqa: E402
import outage  # noqa: E402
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


class PlaylistEndedOffline(unittest.TestCase):
    """O13, O14 and O21 against a made-up LMS on a made-up clock: three tracks
    of 200s, the last one heard to its end during the outage."""

    def play(self, scenario, after):
        """Runs `scenario`; `after(t)`: LMS's (mode, index, time) t seconds after the outage."""
        clock = [0.0]
        back = [None]

        class LMS:
            def player_rpc(self, _):
                return {}

            def wait_until_advancing(self, timeout=0):
                clock[0] += 1

            def status(self):
                mode, index, t = after(clock[0] - back[0])
                return {"mode": mode, "index": index, "time": t}

        def outage_over(*_):
            back[0] = clock[0]

        with mock.patch.multiple(outage, fault=lambda _: None, outage=outage_over, connected=lambda _: True,
                                 start_last_track=lambda *_: ({}, [200.0] * 3)), \
                mock.patch.object(outage.time, "time", lambda: clock[0]), \
                mock.patch.object(outage.time, "sleep", lambda s: clock.__setitem__(0, clock[0] + s)):
            scenario(LMS(), 1)

    def replay(self, then):
        # from LMS's frozen time, 31s before the end
        return lambda t: ("play", 2, 169 + t) if t < 31 else then(t - 31)

    def test_replay_of_the_heard_end_fails(self):
        for scenario in (outage.o13_end_of_playlist_offline, outage.o21_copies_ran_out_forgotten):
            with self.assertRaisesRegex(smoke.CheckFailed, "already heard"):
                self.play(scenario, self.replay(lambda t: ("stop", 2, 0)))
        with self.assertRaisesRegex(smoke.CheckFailed, "already heard"):
            self.play(outage.o14_repeat_all_offline, self.replay(lambda t: ("play", 0, t)))

    def test_short_replay_that_starts_late_fails(self):
        for scenario in (outage.o13_end_of_playlist_offline, outage.o21_copies_ran_out_forgotten):
            with self.assertRaisesRegex(smoke.CheckFailed, "already heard"):
                self.play(scenario, lambda t: ("play", 2, 170 + t) if 18 < t < 30 else ("stop", 2, 0))

    def test_frozen_time_then_the_end_passes(self):
        def lms(then):   # LMS shows its frozen time, jumps to the end, then moves on
            return lambda t: ("play", 2, 169) if t < 3 else ("play", 2, 195 + t) if t < 5 else then(t - 5)
        self.play(outage.o13_end_of_playlist_offline, lms(lambda t: ("stop", 2, 0)))
        self.play(outage.o21_copies_ran_out_forgotten, lms(lambda t: ("stop", 2, 0)))
        self.play(outage.o14_repeat_all_offline, lms(lambda t: ("play", 0, t)))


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


class Lanes(unittest.TestCase):
    def test_lane_1_is_the_rig_as_it_was(self):
        for env in ({}, {"LYRPLAY_LANE": "1"}, {"LYRPLAY_LANE": ""}):
            v = lane.resolve(env)
            self.assertEqual((v["lane"], v["sim"], v["player"], v["lock"], v["dd"]),
                             (1, "iPhone 17", "SmokeTest Player", "/tmp/lyrplay-xcodebuild.lock", "smoke"))
            self.assertEqual((v["lms_host"], v["lms_port"], v["slim_port"]), ("192.168.1.8", 9010, 3490))
            self.assertEqual((v["app_web_port"], v["app_slim_port"]), (9010, 3490))   # direct, unless asked
            self.assertEqual(v["fault_ctl"], "http://192.168.1.8:9099")
            self.assertEqual((v["fake_mac"], v["fake_script"], v["shots"]),
                             ("02:00:00:00:99:98", "/tmp/fakeplayer.py", "/tmp"))

    def test_lane_1_overrides_as_before(self):
        v = lane.resolve({"LYRPLAY_APP_WEB_PORT": "9011", "LYRPLAY_APP_SLIM_PORT": "3491",
                          "LYRPLAY_SIM_NAME": "38C99B57-4AC2-4944-878A-57E4C5627FB9",
                          "LYRPLAY_PLAYER_NAME": "Mine", "LYRPLAY_LMS_HOST": "10.0.0.1",
                          "LYRPLAY_FAULT_CTL": "http://10.0.0.1:9098", "LYRPLAY_LMS_PORT": "9020"})
        self.assertEqual((v["app_web_port"], v["app_slim_port"], v["player"], v["lms_port"]), (9011, 3491, "Mine", 9020))
        self.assertEqual(v["sim"], "38C99B57-4AC2-4944-878A-57E4C5627FB9")
        self.assertEqual(v["fault_ctl"], "http://10.0.0.1:9098")
        self.assertEqual(lane.resolve({"LYRPLAY_PROXY": "1"})["app_web_port"], 9011)

    def test_lane_2_shares_nothing_but_the_lms(self):
        one, two = lane.resolve({}), lane.resolve({"LYRPLAY_LANE": "2"})
        for key in ("sim", "player", "lock", "dd", "proxy_web", "proxy_slim", "proxy_ctl", "fault_ctl",
                    "fake_mac", "fake_name", "fake_script", "proxy_script", "shots", "app_log"):
            self.assertNotEqual(one[key], two[key], key)
        for key in ("lms_host", "lms_port", "slim_port"):
            self.assertEqual(one[key], two[key], key)
        through = lane.resolve({"LYRPLAY_LANE": "2", "LYRPLAY_PROXY": "1"})
        self.assertEqual((through["app_web_port"], through["app_slim_port"], through["fault_ctl"]),
                         (9012, 3492, "http://192.168.1.8:9097"))
        # one lane's fake-player script name is not the start of the other's kill pattern
        self.assertFalse((two["fake_script"] + " ").startswith(one["fake_script"] + " "))
        # no lane on the ports of lms-test2's proxy or of production
        ports = {l[k] for l in lane.LANES.values() for k in ("proxy_web", "proxy_slim", "proxy_ctl")}
        self.assertEqual(len(ports), 3 * len(lane.LANES))
        self.assertFalse(ports & set(lane.RESERVED_PORTS))

    def test_a_lane_never_takes_what_is_anothers(self):
        for bad in ({"LYRPLAY_LANE": "2", "LYRPLAY_APP_WEB_PORT": "9011"},      # lane 1's proxy (the README's old export)
                    {"LYRPLAY_LANE": "2", "LYRPLAY_APP_SLIM_PORT": "3491"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_FAULT_CTL": "http://192.168.1.8:9099"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_SIM_NAME": "iPhone 17"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_PLAYER_NAME": "SmokeTest Player"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_FAKE_PLAYER": "02:00:00:00:99:98"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_LMS_PORT": "9000"},          # production
                    {"LYRPLAY_LANE": "2", "LYRPLAY_APP_SLIM_PORT": "3483"},
                    {"LYRPLAY_LANE": "2", "LYRPLAY_APP_WEB_PORT": "9021"},      # lms-test2's proxy
                    {"LYRPLAY_LANE": "1", "LYRPLAY_APP_WEB_PORT": "9012"},      # lane 2's proxy
                    {"LYRPLAY_LANE": "1", "LYRPLAY_FAULT_CTL": "http://192.168.1.8:9097"},
                    {"LYRPLAY_LANE": "1", "LYRPLAY_SIM_NAME": "LyrPlay Rig 2"},
                    {"LYRPLAY_LANE": "3"}, {"LYRPLAY_LANE": "two"}):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                lane.resolve(bad)

    def test_other_locks(self):
        self.assertEqual(lane.other_locks(1), {2: "/tmp/lyrplay-rig-lane2.lock"})
        self.assertEqual(lane.other_locks(2), {1: "/tmp/lyrplay-xcodebuild.lock"})

    def test_udid_is_the_newest_runtime_with_the_name(self):
        a, b, c = ("AAAAAAAA-0000-0000-0000-000000000001", "BBBBBBBB-0000-0000-0000-000000000002",
                   "CCCCCCCC-0000-0000-0000-000000000003")
        listed = {"com.apple.CoreSimulator.SimRuntime.iOS-18-6": [{"name": "iPhone 17", "udid": a}],
                  "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{"name": "iPhone 17", "udid": b},
                                                                  {"name": "LyrPlay Rig 2", "udid": c}]}
        self.assertEqual(lane.pick_udid("iPhone 17", listed), b)
        self.assertEqual(lane.pick_udid("LyrPlay Rig 2", listed), c)
        self.assertEqual(lane.pick_udid(a, listed), a)        # a UDID is itself
        self.assertEqual(lane.pick_udid(a, {}), a)
        self.assertIsNone(lane.pick_udid("booted", listed))   # not a device

    def test_shell_and_build_folder(self):
        here = os.path.dirname(os.path.abspath(__file__))

        def out(script, *args, **env):
            clean = {k: v for k, v in os.environ.items() if not k.startswith("LYRPLAY_")}
            return subprocess.run([sys.executable, os.path.join(here, script), *args], env=dict(clean, **env),
                                  capture_output=True, text=True, timeout=30)
        sh = out("lane.py", "sh", LYRPLAY_LANE="2", LYRPLAY_PROXY="1").stdout
        for line in ("LANE=2", "SIM_NAME='LyrPlay Rig 2'", "PLAYER_NAME='SmokeTest Player 2'", "APP_WEB_PORT=9012",
                     "APP_SLIM_PORT=3492", "LMS_PORT=9010", "LANE_LOCK=/tmp/lyrplay-rig-lane2.lock"):
            self.assertIn(line + "\n", sh)
        self.assertIn("SIM_NAME='iPhone 17'\n", out("lane.py", "sh").stdout)
        self.assertEqual(out("lane.py", "lock").stdout.strip(), "/tmp/lyrplay-xcodebuild.lock")
        refused = out("lane.py", "sh", LYRPLAY_LANE="2", LYRPLAY_APP_WEB_PORT="9011")
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(refused.stdout, "")   # nothing for run.sh to eval
        one, two = out("appinfo.py", "dd").stdout.strip(), out("appinfo.py", "dd", LYRPLAY_LANE="2").stdout.strip()
        self.assertEqual(one, appinfo.default_dd())   # lane 1 builds where the rig always did
        self.assertNotEqual(one, two)
        self.assertIn("--web 9012:9010 --slim 3492:3490 --ctl 9097", out("lane.py", "proxy", LYRPLAY_LANE="2").stdout)

    def test_whole_server_needs_the_other_lane_idle(self):
        with tempfile.NamedTemporaryFile() as lock:
            real = lane.LANES[2]["lock"]
            lane.LANES[2]["lock"] = lock.name
            try:
                with smoke.whole_server("check"):   # idle: taken, and given back
                    pass
                # held the way a rig run holds it
                holder = subprocess.Popen(["lockf", "-k", lock.name, "sleep", "30"], start_new_session=True)
                try:
                    deadline = time.time() + 5
                    while time.time() < deadline:
                        try:
                            with smoke.whole_server("check"):
                                pass
                        except smoke.CheckFailed as e:
                            self.assertIn("lane 2 is running", str(e))
                            break
                        time.sleep(0.1)
                    else:
                        self.fail("whole_server took a lock that lockf -k holds")
                finally:
                    os.killpg(holder.pid, 9)   # lockf and its sleep
                    holder.wait()
                # and a run waiting for its lane gets it only when the check is over
                with smoke.whole_server("check"):
                    self.assertNotEqual(subprocess.run(["lockf", "-k", "-s", "-t", "0", lock.name, "true"]).returncode, 0)
                self.assertEqual(subprocess.run(["lockf", "-k", "-s", "-t", "0", lock.name, "true"]).returncode, 0)
            finally:
                lane.LANES[2]["lock"] = real


if __name__ == "__main__":
    unittest.main(verbosity=2)
