#!/usr/bin/env python3
"""Driver of the in-session server switch (run by server_switch.sh, bd 92bz.3).

The app is on the LMS through the proxy (server A = host:APP_SLIM_PORT) with a
saved copy playing. ServerSwitchUITests then saves the LMS's own ports in
Settings and leaves the sheet open: Settings name server B = host:SLIM_PORT,
the socket is still on A. Checked from the app's log, the plan file and LMS:

  while the sheet is open   no plan is accepted (or asked) for B, A's copies
                            stay, a new song gets no copy
  after it closes           the socket moves to B, only then B's plan arrives
                            and A's folder goes; LMS plays on, time advancing
"""
import glob
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402
import outage  # noqa: E402
from smoke import CheckFailed  # noqa: E402

OUT = sys.argv[1]
A = outage.APP_SERVER
B = f"{smoke.LMS_HOST}:{os.environ.get('LYRPLAY_SLIM_PORT', '3490')}"


def step(name):
    open(os.path.join(OUT, "steps", name), "w").close()


def wait_step(name, timeout):
    deadline = time.time() + timeout
    while not os.path.exists(os.path.join(OUT, "steps", name)):
        if time.time() > deadline:
            raise CheckFailed(f"the UI test never reached '{name}' (see {OUT}/test.log)")
        time.sleep(0.5)
    return time.time()


def stamp(line):
    try:
        return time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S")) + float("0" + line[19:23])
    except ValueError:
        return None


def log_lines(pattern, since, until=None):
    """Lines of the live app log (all levels) with `pattern`, by local time."""
    found = []
    with open(os.path.join(OUT, "app.log"), errors="replace") as f:
        for line in f:
            if pattern not in line:
                continue
            at = stamp(line)
            if at is None:
                continue
            if at >= since and (until is None or at <= until):
                found.append(line.rstrip())
    return found


def show(lines, limit=6):
    for line in lines[:limit]:
        print("      " + line[11:23] + " " + line.split("] ", 1)[-1][:150], flush=True)


def plan_state():
    root = outage.lifeboat_root()
    try:
        server = json.load(open(os.path.join(root, "plan.json"))).get("server")
    except (OSError, ValueError):
        server = None
    folders = {os.path.basename(d): len(glob.glob(os.path.join(d, "*audio")))
               for d in sorted(glob.glob(os.path.join(root, "*.server")))}
    return server, folders


def main():
    oracle = smoke.Oracle(smoke.LMS_HOST, smoke.LMS_PORT)
    try:
        wait_step("launched", 300)
        oracle.discover(smoke.PLAYER_NAME, timeout=60)
        album_id = smoke.pick_album(oracle)
        s = outage.on_copy(oracle, album_id, 1, copies_ahead=1)
        print(f"-- on {A}: track {s['index']} plays from its saved copy; plan {plan_state()}", flush=True)

        step("edit")
        edited = wait_step("edited", 120)
        print(f"-- {time.strftime('%H:%M:%S')} Settings now name {B}; the sheet is open, the socket is on {A}", flush=True)
        time.sleep(3)
        # A queue change asks for a plan; a new song with a saved copy asks for a copy.
        tracks = oracle.status()["tracks"]
        oracle.player_rpc(["playlist", "move", tracks - 1, tracks - 2])
        time.sleep(6)
        oracle.player_rpc(["playlist", "index", 2])
        outage.wait_for_index(oracle, 2, 10)
        oracle.wait_until_advancing(timeout=20)
        time.sleep(6)
        window_end = time.time()
        server, folders = plan_state()
        print(f"   plan while open: server {server}, folders {folders}", flush=True)
        if server != A or outage.server_folder_name(B) in folders or not folders.get(outage.server_folder_name(A)):
            raise CheckFailed(f"the plan or the copies changed before the socket moved: {server} {folders}")
        refused = log_lines("No plan asked", edited, window_end)
        plans = log_lines("🛟 Plan:", edited, window_end)
        copies = log_lines("Playing the saved copy", edited, window_end)
        streamed = log_lines("📼 Streaming", edited, window_end)
        print(f"   while open: {len(refused)} plan request(s) refused, {len(plans)} plan(s) applied, "
              f"{len(copies)} cop(ies) chosen", flush=True)
        show(refused)
        show(streamed)
        if plans or copies:
            show(plans + copies)
            raise CheckFailed("a plan was applied or a copy chosen while Settings and the socket disagreed")
        if not refused:
            raise CheckFailed("no plan request was refused while the sheet was open (nothing was exercised)")
        oracle.assert_time_advancing()
        print(f"   LMS still plays on {A}: track {oracle.status()['index']}, time advancing", flush=True)

        step("close")
        closed = wait_step("closed", 60)
        deadline = time.time() + 60
        while plan_state()[0] != B:
            if time.time() > deadline:
                raise CheckFailed(f"no plan for {B} within 60s of closing Settings: {plan_state()}")
            time.sleep(0.5)
        time.sleep(3)
        connects = log_lines("Connection established", closed)
        first_plan = log_lines("🛟 Plan:", closed)
        early = log_lines("🛟 Plan:", edited, closed)
        print(f"-- {time.strftime('%H:%M:%S')} sheet closed; the app reconnected", flush=True)
        show(log_lines("Attempting to connect", closed), 2)
        show(connects, 1)
        show(log_lines("🔀", closed))
        show(first_plan, 1)
        if early or not connects or not first_plan or first_plan[0][:23] < connects[0][:23]:
            raise CheckFailed("the first plan for the new server did not come after its connect")
        server, folders = plan_state()
        print(f"   plan now: server {server}, folders {folders}", flush=True)
        if outage.server_folder_name(A) in folders:
            raise CheckFailed(f"the old server's folder is still there: {folders}")
        oracle.wait_until_advancing(timeout=40)
        oracle.assert_time_advancing()
        s = oracle.status()
        print(f"   LMS on {B}: mode {s['mode']}, track {s['index']} at {s['time']:.1f}s, time advancing", flush=True)
        before_plan = log_lines("Playing the saved copy", closed, stamp(first_plan[0]))
        if before_plan:
            show(before_plan)
            raise CheckFailed("a copy played on the new server before its plan")
        print("PASS  in-session server switch", flush=True)
        return 0
    except CheckFailed as e:
        print(f"FAIL  in-session server switch: {e}", flush=True)
        return 1
    finally:
        step("finish")


if __name__ == "__main__":
    sys.exit(main())
