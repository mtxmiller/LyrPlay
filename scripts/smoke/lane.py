#!/usr/bin/env python3
"""Rig lanes: two workers run rig scenarios at the same time, one lane each.

A lane is everything a rig run must have to itself: a simulator, a lock file,
a build folder, a player on LMS (a name of its own; the app makes up its MAC
per install, so a simulator of its own means a MAC of its own), a fault proxy
on ports of its own (an outage in one lane must not cut the other), a fake
sync player, a folder for screenshots and a live app log.

    LYRPLAY_LANE=1   (default) exactly the rig as it was before lanes
    LYRPLAY_LANE=2   the second lane

Both lanes use the same LMS (lms-test), so a scenario only reads and drives
its own player. What looks at or changes the whole server is listed in
README.md ("Two lanes") and must not run while the other lane does.

An explicit LYRPLAY_* variable still wins over the lane's value, except that
a lane never takes another lane's simulator, player name or proxy ports.

    lane.py            this lane's values
    lane.py sh         the same as shell assignments (run.sh evals them)
    lane.py lock       the lock file:  lockf -k "$(python3 scripts/smoke/lane.py lock)" scripts/smoke/run.sh
    lane.py udid       the simulator's UDID (newest runtime that has the name)
    lane.py app-log    where to keep this lane's live app log (--app-log)
    lane.py proxy      the command that starts this lane's fault proxy on the LMS host
    lane.py setup      create the lane's simulator when it does not exist yet
"""
import json
import os
import re
import shlex
import subprocess
import sys

LMS_PORT, SLIM_PORT = 9010, 3490   # lms-test on ser5: both lanes

LANES = {
    1: dict(sim="iPhone 17", player="SmokeTest Player",
            proxy_web=9011, proxy_slim=3491, proxy_ctl=9099,
            lock="/tmp/lyrplay-xcodebuild.lock", dd="smoke",
            fake_mac="02:00:00:00:99:98", fake_name="SmokeTest Fake",
            fake_script="/tmp/fakeplayer.py", proxy_script="/tmp/faultproxy.py",
            shots="/tmp", app_log="/tmp/app.log"),
    2: dict(sim="LyrPlay Rig 2", player="SmokeTest Player 2",
            proxy_web=9012, proxy_slim=3492, proxy_ctl=9097,
            lock="/tmp/lyrplay-rig-lane2.lock", dd="smoke-lane2",
            fake_mac="02:00:00:00:99:97", fake_name="SmokeTest Fake 2",
            fake_script="/tmp/fakeplayer-lane2.py", proxy_script="/tmp/faultproxy-lane2.py",
            shots="/tmp/lyrplay-lane2", app_log="/tmp/lyrplay-lane2-app.log"),
}
# The device type a lane's simulator is created from (`lane.py setup`).
SIM_DEVICE_TYPE = "iPhone 17"
# Ports that belong to something else on the LMS host and are never a lane's:
# the proxy in front of the second test server (lms-test2) and production.
RESERVED_PORTS = {9021: "lms-test2's proxy", 3501: "lms-test2's proxy", 9098: "lms-test2's proxy",
                  9000: "the production LMS", 3483: "the production LMS"}
UDID = re.compile(r"^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$")


class LaneError(SystemExit):
    pass


def number(env=None):
    raw = (os.environ if env is None else env).get("LYRPLAY_LANE", "1").strip() or "1"
    if raw not in {str(n) for n in LANES}:
        raise LaneError(f"LYRPLAY_LANE={raw!r}: the rig has lanes {', '.join(map(str, sorted(LANES)))}")
    return int(raw)


def resolve(env=None):
    """This lane's values, explicit LYRPLAY_* variables applied. Raises
    LaneError when a variable points this lane at what is another lane's."""
    env = os.environ if env is None else env
    n = number(env)
    own = LANES[n]
    v = dict(own, lane=n,
             lms_host=env.get("LYRPLAY_LMS_HOST") or "192.168.1.8",
             lms_port=int(env.get("LYRPLAY_LMS_PORT") or LMS_PORT),
             slim_port=int(env.get("LYRPLAY_SLIM_PORT") or SLIM_PORT))
    v["sim"] = env.get("LYRPLAY_SIM_NAME") or own["sim"]
    v["player"] = env.get("LYRPLAY_PLAYER_NAME") or own["player"]
    v["fake_mac"] = env.get("LYRPLAY_FAKE_PLAYER") or own["fake_mac"]
    v["shots"] = env.get("LYRPLAY_SHOT_DIR") or own["shots"]
    # LYRPLAY_PROXY=1: the app goes through THIS lane's proxy. The ports can
    # still be named one by one, as before lanes.
    through = env.get("LYRPLAY_PROXY", "") not in ("", "0")
    v["app_web_port"] = int(env.get("LYRPLAY_APP_WEB_PORT") or (own["proxy_web"] if through else v["lms_port"]))
    v["app_slim_port"] = int(env.get("LYRPLAY_APP_SLIM_PORT") or (own["proxy_slim"] if through else v["slim_port"]))
    v["fault_ctl"] = env.get("LYRPLAY_FAULT_CTL") or f"http://{v['lms_host']}:{own['proxy_ctl']}"

    ctl_port = v["fault_ctl"].rstrip("/").rsplit(":", 1)[-1]
    for other, theirs in LANES.items():
        if other == n:
            continue
        for what, mine, taken in (("simulator", v["sim"], theirs["sim"]),
                                  ("player name", v["player"], theirs["player"]),
                                  ("fake player", v["fake_mac"].lower(), theirs["fake_mac"])):
            if mine == taken:
                raise LaneError(f"lane {n}: {what} {mine!r} is lane {other}'s. "
                                f"Unset the LYRPLAY_* override or run with LYRPLAY_LANE={other}.")
        for what, port in (("LYRPLAY_APP_WEB_PORT", v["app_web_port"]), ("LYRPLAY_APP_SLIM_PORT", v["app_slim_port"]),
                           ("LYRPLAY_FAULT_CTL", int(ctl_port) if ctl_port.isdigit() else 0)):
            if port in (theirs["proxy_web"], theirs["proxy_slim"], theirs["proxy_ctl"]):
                raise LaneError(f"lane {n}: {what} port {port} is lane {other}'s fault proxy: an outage there "
                                f"would cut this lane and this lane's outages would cut that one. "
                                f"Lane {n}'s proxy is web {own['proxy_web']} / SlimProto {own['proxy_slim']} / "
                                f"control {own['proxy_ctl']} (LYRPLAY_PROXY=1).")
    if n != 1:   # lane 1 is the rig as it was; the reserved ports were never its defaults
        for what, port in (("LYRPLAY_APP_WEB_PORT", v["app_web_port"]), ("LYRPLAY_APP_SLIM_PORT", v["app_slim_port"]),
                           ("LYRPLAY_LMS_PORT", v["lms_port"]), ("LYRPLAY_SLIM_PORT", v["slim_port"])):
            if port in RESERVED_PORTS:
                raise LaneError(f"lane {n}: {what} port {port} is {RESERVED_PORTS[port]}, not this lane's.")
    return v


def other_locks(n=None):
    """The lock files of the other lanes: a check that looks at the whole
    server takes them for as long as it runs (smoke.whole_server)."""
    n = number() if n is None else n
    return {other: lane["lock"] for other, lane in LANES.items() if other != n}


def simctl(*args, timeout=60):
    return subprocess.run(["xcrun", "simctl", *args], capture_output=True, text=True, timeout=timeout)


def devices():
    r = simctl("list", "-j", "devices", "available")
    if r.returncode != 0:
        raise OSError(f"simctl list failed: {r.stderr.strip()[:200]}")
    return json.loads(r.stdout)["devices"]


def pick_udid(name, by_runtime):
    """The UDID for a simulator name: the device on the NEWEST runtime that
    has the name (as run.sh and xcodebuild's OS:latest); a UDID is itself."""
    if UDID.match(name):
        return name
    matches = [(runtime, dev["udid"]) for runtime, devs in by_runtime.items()
               for dev in devs if dev["name"] == name]
    return max(matches)[1] if matches else None


def udid(name=None):
    """Never "booted": with two lanes two simulators are booted. Falls back to
    the name (simctl takes one) when the list cannot be read."""
    name = name or resolve()["sim"]
    try:
        return pick_udid(name, devices()) or name
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return name


def proxy_command(v):
    """What starts this lane's fault proxy, on the LMS host (ser5)."""
    lane = LANES[v["lane"]]
    return (f"nohup python3 {lane['proxy_script']} --web {lane['proxy_web']}:{v['lms_port']} "
            f"--slim {lane['proxy_slim']}:{v['slim_port']} --ctl {lane['proxy_ctl']} "
            f"> {os.path.splitext(lane['proxy_script'])[0]}.log 2>&1 < /dev/null &")


def setup(v):
    """Create the lane's simulator if there is none of that name: the device
    type on the newest installed iOS runtime."""
    by_runtime = devices()
    found = pick_udid(v["sim"], by_runtime)
    if found:
        print(f"lane {v['lane']}: simulator {v['sim']!r} exists ({found})")
        return 0
    r = simctl("list", "-j", "runtimes", "available")
    runtimes = [rt for rt in json.loads(r.stdout)["runtimes"] if rt.get("platform") == "iOS" or "iOS" in rt["identifier"]]
    if not runtimes:
        raise LaneError("no iOS simulator runtime installed")
    newest = max(runtimes, key=lambda rt: tuple(int(x) for x in re.findall(r"\d+", rt["version"])))
    r = simctl("create", v["sim"], SIM_DEVICE_TYPE, newest["identifier"])
    if r.returncode != 0:
        raise LaneError(f"simctl create failed: {r.stderr.strip()[:300]}")
    print(f"lane {v['lane']}: created simulator {v['sim']!r} ({r.stdout.strip()}, {SIM_DEVICE_TYPE}, {newest['name']})")
    return 0


def main(argv):
    v = resolve()
    what = argv[0] if argv else "show"
    if what == "show":
        for key in ("lane", "sim", "player", "lock", "lms_host", "lms_port", "slim_port", "app_web_port",
                    "app_slim_port", "fault_ctl", "proxy_web", "proxy_slim", "proxy_ctl", "dd", "fake_mac",
                    "shots", "app_log"):
            print(f"{key:<14} {v[key]}")
    elif what == "sh":
        for name, key in (("LANE", "lane"), ("LMS_HOST", "lms_host"), ("LMS_PORT", "lms_port"),
                          ("SLIM_PORT", "slim_port"), ("APP_WEB_PORT", "app_web_port"),
                          ("APP_SLIM_PORT", "app_slim_port"), ("SIM_NAME", "sim"), ("PLAYER_NAME", "player"),
                          ("LANE_LOCK", "lock"), ("LANE_DD", "dd"), ("FAULT_CTL", "fault_ctl")):
            print(f"{name}={shlex.quote(str(v[key]))}")
    elif what == "lock":
        print(v["lock"])
    elif what == "udid":
        print(udid(v["sim"]))
    elif what == "app-log":
        print(v["app_log"])
    elif what == "proxy":
        print(proxy_command(v))
    elif what == "setup":
        return setup(v)
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
