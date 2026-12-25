#!/usr/bin/env python3
"""Two LMS servers with the same track ids: saved copies stay with their server.

bd LMS_StreamTest-92bz.3 (part 3 of 4). The rig has two servers on one host
whose track ids overlap with different songs:

    lms-test   web 9010  SlimProto 3490   fault proxy 9011 / 3491, control 9099
    lms-test2  web 9020  SlimProto 3500   fault proxy 9021 / 3501, control 9098
               (40 tracks, titles start "S2"; start the second proxy with
                faultproxy.py --web 9021:9020 --slim 3501:3500 --ctl 9098)

The app is pointed at one or the other by its preferences (and a relaunch),
or moves between them by its own failover. The servers are the oracle; the
proxies' request logs say what the app streamed and downloaded; the app's
persisted log says which server's copies it exposed and what it played.

| ID | Scenario | Pass |
|---|---|---|
| H | lms-test direct, copies saved; then the same LMS through its proxy (another address) | one folder, the same files (not fetched again), a song plays from its copy at the new address |
| D | copies saved on lms-test; Settings changed to lms-test2; the same track ids played there; 40 s cut | lms-test's folder deleted at the switch; lms-test2 streams ITS song (title "S2…", its duration) and no copy plays at the start; after the cut lms-test2 is where its own queue would be |
| F | primary lms-test, backup lms-test2 (another LMS); copies saved on the primary; primary cut while stopped → failover; same ids on the backup; cut; fail back | on the backup its own song streams, no copy at the start, the primary's folder is kept and never exposed; back on the primary its copies play |
| A | LYRPLAY_BASE_APP (a build before per-server folders) saves copies; this build installed over it | the copies are adopted once (same files, flat layout gone), play on lms-test, and are not used on lms-test2 |

    LYRPLAY_BASE_APP=<base .app> LYRPLAY_APP_PATH=<this build's .app> \\
        python3 scripts/smoke/two_servers.py [H D F A]

Leaves the app on lms-test direct (9010 / 3490), backup off.
"""
import glob
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402
from smoke import CheckFailed, run  # noqa: E402

HOST = smoke.LMS_HOST
SIM = smoke.SIM_NAME
BUNDLE = smoke.BUNDLE_ID


class Server:
    def __init__(self, name, web, slim, proxy_web, proxy_slim, ctl):
        self.name, self.web, self.slim = name, web, slim
        self.proxy_web, self.proxy_slim = proxy_web, proxy_slim
        self.ctl = f"http://{HOST}:{ctl}"
        self.oracle = smoke.Oracle(HOST, web)
        self.uuid = str(self.oracle.rpc(["serverstatus", 0, 0])["uuid"])

    def fault(self, path):
        r = run(["curl", "-s", "-m", "5", f"{self.ctl}{path}"], timeout=10)
        if r.returncode != 0:
            raise CheckFailed(f"fault proxy for {self.name} at {self.ctl} not reachable")
        return r.stdout

    def requests(self, since, prefix):
        """Request lines the app sent through this server's proxy since `since` (local epoch)."""
        offset = json.loads(self.fault("/requests?since=9e12"))["now"] - time.time()
        reply = json.loads(self.fault(f"/requests?since={since + offset}"))
        return [r["request"] for r in reply["requests"] if r["request"].startswith(prefix)]

    def song(self, track_id):
        info = {}
        for item in self.oracle.rpc(["songinfo", 0, 50, f"track_id:{track_id}", "tags:d"])["songinfo_loop"]:
            info.update(item)
        return str(info.get("title", "")), float(info.get("duration", 0))

    def direct(self):
        return (self.web, self.slim)

    def proxied(self):
        return (self.proxy_web, self.proxy_slim)


IDS = [int(x) for x in os.environ.get("LYRPLAY_TWO_SERVER_IDS", "1,2,3").split(",")]


def container():
    return run(["xcrun", "simctl", "get_app_container", SIM, BUNDLE, "data"], check=True).stdout.strip()


def cache_root():
    return os.path.join(container(), "Library", "Caches", "Lifeboat")


def seed(key, kind, value):
    plist = os.path.join(container(), "Library", "Preferences", BUNDLE)
    run(["xcrun", "simctl", "spawn", SIM, "defaults", "write", plist, key, kind, str(value)], check=True)


def terminate():
    run(["xcrun", "simctl", "terminate", SIM, BUNDLE], timeout=30)
    time.sleep(1.5)


def configure(primary, backup=None):
    """The app's servers (web port, SlimProto port), the primary active."""
    seed("ServerHost", "-string", HOST)
    seed("ServerWebPort", "-int", primary[0])
    seed("ServerSlimProtoPort", "-int", primary[1])
    seed("CurrentActiveServer", "-int", 0)
    seed("AutomaticFailoverEnabled", "-bool", "YES")
    seed("IsBackupServerEnabled", "-bool", "YES" if backup else "NO")
    seed("BackupServerHost", "-string", HOST if backup else "")
    seed("BackupServerWebPort", "-int", backup[0] if backup else 9000)
    seed("BackupServerSlimProtoPort", "-int", backup[1] if backup else 3483)
    seed("IsConfigured", "-bool", "YES")


def launch(server, timeout=60):
    smoke.launch_app()
    server.oracle.player_id = smoke.PLAYER_ID
    server.oracle.discover(smoke.PLAYER_NAME, timeout=timeout)
    wait_connected(server, timeout)
    time.sleep(3)


def wait_connected(server, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if server.oracle.player_id and smoke.player_connected(server.oracle):
                return
            if not server.oracle.player_id:
                server.oracle.discover(smoke.PLAYER_NAME, timeout=5)
        except (OSError, CheckFailed):
            pass
        time.sleep(1)
    raise CheckFailed(f"the app did not connect to {server.name} within {timeout}s")


def install(app):
    run(["xcrun", "simctl", "install", SIM, app], check=True, timeout=180)


def wipe_cache():
    root = cache_root()
    if os.path.isdir(root):
        run(["rm", "-rf", root], check=True)


def load(server, ids=None, play=True):
    ids = ids or IDS
    o = server.oracle
    o.player_rpc(["playlist", "shuffle", 0])
    o.player_rpc(["playlist", "repeat", 0])
    o.player_rpc(["playlist", "clear"])
    o.player_rpc(["playlistcontrol", "cmd:" + ("load" if play else "add"), "track_id:" + ",".join(map(str, ids))])


def copies(folder, ids=None):
    """{track id: path} of the complete copies in a cache folder."""
    found = {}
    for track in ids or IDS:
        hits = glob.glob(os.path.join(folder, f"{track}.audio")) + glob.glob(os.path.join(folder, f"{track}.*.audio"))
        if hits:
            found[track] = hits[0]
    return found


def wait_copies(folder, ids=None, timeout=120):
    ids = ids or IDS
    deadline = time.time() + timeout
    while time.time() < deadline:
        found = copies(folder, ids)
        if len(found) == len(ids):
            return found
        time.sleep(1)
    raise CheckFailed(f"copies of {ids} not all in {folder} after {timeout}s: have {sorted(copies(folder, ids))}")


def fingerprint(paths):
    return {track: (os.stat(p).st_ino, os.stat(p).st_size, os.path.basename(p)) for track, p in paths.items()}


def log_lines(since, pattern):
    """The app's persisted log lines (.default and up) since `since` that hold `pattern`."""
    start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))
    r = run(["xcrun", "simctl", "spawn", SIM, "log", "show", "--start", start, "--info",
             "--predicate", 'subsystem == "com.lmsstream"'], timeout=120)
    return [line for line in r.stdout.splitlines() if pattern in line]


def wait_log(since, pattern, timeout=30):
    deadline = time.time() + timeout
    while time.time() < deadline:
        lines = log_lines(since, pattern)
        if lines:
            return lines
        time.sleep(2)
    raise CheckFailed(f"no app log line with {pattern!r} within {timeout}s")


def folders():
    root = cache_root()
    names = sorted(os.listdir(root)) if os.path.isdir(root) else []
    return [n for n in names if n != "staging"]


def note(text):
    print(f"   … {text}", flush=True)


def plays_its_own_song(server, other, track_id, since, switched):
    """`server` plays ITS track `track_id`: its title and duration, and the
    audio came from it: a stream through its proxy, or a copy the app
    downloaded through its proxy since it switched to this server."""
    o = server.oracle
    o.wait_until_advancing(timeout=20)
    status = o.rpc(["status", "-", 1, "tags:d"], o.player_id)
    current = status["playlist_loop"][0]
    title, duration = server.song(track_id)
    other_title, other_duration = other.song(track_id)
    got_title, got_duration = str(current.get("title", "")), float(current.get("duration", 0))
    note(f"{server.name} plays id {current.get('id')} {got_title!r} {got_duration:.1f}s "
         f"({other.name}'s id {track_id} is {other_title!r} {other_duration:.1f}s)")
    if str(current.get("id")) != str(track_id) or got_title != title or abs(got_duration - duration) > 0.5:
        raise CheckFailed(f"{server.name} is not on its track {track_id} ({title!r} {duration:.1f}s)")
    if title == other_title or abs(duration - other_duration) < 1:
        raise CheckFailed("the two servers' tracks are not different enough to tell apart")
    streams = server.requests(since, "GET /stream")
    played = log_lines(since, "Playing the saved copy")
    own = server.requests(switched, f"GET /music/{track_id}/download")
    note(f"stream requests through {server.name}'s proxy: {len(streams)}; 'Playing the saved copy' lines: {len(played)}; "
         f"its own download of id {track_id} since the switch: {len(own)}")
    if played and not own:
        raise CheckFailed(f"a saved copy played on {server.name} that was not downloaded from it: {played[0][-120:]}")
    if not streams and not played:
        raise CheckFailed(f"neither a stream through {server.name}'s proxy nor a copy: where did the song come from?")
    o.assert_time_advancing()


def cut_and_land(server, seconds=40):
    """Cut `server`'s link while it plays; afterwards it is where its own queue would be."""
    o = server.oracle
    durations = o.playlist_durations()
    s0 = o.status()
    w0 = time.time()
    server.fault("/kill")
    server.fault(f"/outage?secs={seconds}&after=drop")
    note(f"{server.name} cut for {seconds}s at track {s0['index']} {s0['time']:.1f}s")
    time.sleep(seconds + 2)
    wait_connected(server, timeout=60)
    time.sleep(10)
    s = o.status()
    elapsed = time.time() - w0
    index, at = s0["index"], s0["time"] + elapsed
    while index < len(durations) and at > durations[index]:
        at -= durations[index]
        index += 1
    note(f"{server.name} back: {s['mode']} track {s['index']} {s['time']:.1f}s; continuous would be track {index} {at:.1f}s")
    if index >= len(durations):
        return   # the queue ended during the cut
    if s["mode"] != "play" or s["index"] != index or abs(s["time"] - at) > 10:
        raise CheckFailed(f"{server.name} is not where its own queue would be after the cut")


def play_from_copy(server, since_note=""):
    """Track 0 of the ids starts from its saved copy: the log line, and no stream request."""
    time.sleep(8)   # the plan knows the queue
    since = time.time()
    server.oracle.player_rpc(["playlist", "index", 0])
    lines = wait_log(since - 1, "Playing the saved copy of track 0", timeout=25)
    server.oracle.wait_until_advancing(timeout=20)
    server.oracle.assert_time_advancing()
    streams = server.requests(since, "GET /stream")
    note(f"track 0 from its copy{since_note}: {lines[-1][-90:]}; stream requests: {len(streams)}")
    if streams:
        raise CheckFailed("a stream was opened for a song that has a complete copy")


# MARK: scenarios

def h_one_lms_two_addresses(a, b):
    terminate()
    configure(a.direct())
    wipe_cache()
    launch(a)
    load(a)
    folder = os.path.join(cache_root(), a.uuid)
    before = fingerprint(wait_copies(folder))
    note(f"copies saved at {HOST}:{a.web}: {sorted(v[2] for v in before.values())} in {a.uuid}")
    a.oracle.player_rpc(["stop"])
    terminate()
    configure(a.proxied())
    since = time.time()
    launch(a)
    wait_log(since, f"Server identity {a.uuid}", timeout=30)
    load(a)
    time.sleep(6)
    after = fingerprint(copies(folder))
    downloads = a.requests(since, "GET /music/")
    note(f"at {HOST}:{a.proxy_web}: folders {folders()}, downloads through the proxy {[d.split()[1] for d in downloads]}")
    if folders() != [a.uuid]:
        raise CheckFailed(f"expected one folder {a.uuid}, found {folders()}")
    if after != before:
        raise CheckFailed(f"the copies changed at the second address: {before} -> {after}")
    if any(f"/music/{i}/download" in d for d in downloads for i in IDS):
        raise CheckFailed("a song saved at the first address was downloaded again at the second")
    play_from_copy(a, " at the second address")


def d_switch_servers(a, b):
    terminate()
    configure(a.proxied())
    wipe_cache()
    launch(a)
    load(a)
    wait_copies(os.path.join(cache_root(), a.uuid))
    note(f"copies of ids {IDS} saved on {a.name} ({a.uuid})")
    a.oracle.player_rpc(["stop"])
    try:   # nothing queued on the other server: its first song there has no copy yet
        b.oracle.rpc(["playlist", "clear"], a.oracle.player_id)
    except OSError:
        pass
    terminate()
    configure(b.proxied())
    since = time.time()
    launch(b)
    wait_log(since, f"Deleting the saved copies of server {a.uuid}", timeout=30)
    if a.uuid in folders():
        raise CheckFailed(f"{a.name}'s folder is still there after the switch: {folders()}")
    note(f"after the switch to {b.name}: folders {folders()}")
    started = time.time()
    load(b)
    plays_its_own_song(b, a, IDS[0], started, since)
    if not b.requests(started, "GET /stream"):
        raise CheckFailed(f"{b.name} has no copies yet: its first song must be a stream")
    cut_and_land(b)
    exposed = log_lines(since, f"Saved copies: now {a.uuid}")
    if exposed or a.uuid in folders():
        raise CheckFailed(f"{a.name}'s copies were exposed or are back on {b.name}: {exposed[:1]} {folders()}")
    b.oracle.player_rpc(["stop"])


def f_failover_to_another_lms(a, b):
    terminate()
    configure(a.proxied(), backup=b.proxied())
    wipe_cache()
    launch(a)
    load(a)
    folder = os.path.join(cache_root(), a.uuid)
    before = fingerprint(wait_copies(folder))
    a.oracle.player_rpc(["stop"])
    try:   # nothing queued on the backup: its first song there has no copy yet
        b.oracle.rpc(["playlist", "clear"], a.oracle.player_id)
    except OSError:
        pass
    time.sleep(3)
    since = time.time()
    a.fault("/kill")
    a.fault("/outage?secs=600&after=drop")   # the primary is gone until we end it
    note(f"{a.name} (primary) cut while stopped; waiting for the failover to {b.name}")
    b.oracle.player_id = smoke.PLAYER_ID
    wait_connected(b, timeout=90)
    wait_log(since, f"Saved copies: now {b.uuid}", timeout=30)
    time.sleep(3)
    if fingerprint(copies(folder)) != before:
        raise CheckFailed(f"the primary's copies were touched by the failover: {folders()}")
    note(f"on the backup: folders {folders()} (the primary's kept)")
    started = time.time()
    load(b)
    plays_its_own_song(b, a, IDS[0], started, since)
    cut_and_land(b)
    exposed = log_lines(since, f"Saved copies: now {a.uuid}")
    if exposed:
        raise CheckFailed(f"the primary's copies were exposed while on the backup: {exposed[0][-120:]}")
    if fingerprint(copies(folder)) != before:
        raise CheckFailed("the primary's copies changed while on the backup")
    # Fail back: the primary returns, the backup goes while stopped.
    b.oracle.player_rpc(["stop"])
    time.sleep(3)
    a.fault("/end")
    back = time.time()
    b.fault("/kill")
    b.fault("/outage?secs=120&after=drop")
    wait_connected(a, timeout=90)
    wait_log(back, f"Saved copies: now {a.uuid}", timeout=30)
    b.fault("/end")
    if fingerprint(copies(folder)) != before:
        raise CheckFailed("the primary's copies did not survive the failover and back")
    load(a)
    play_from_copy(a, " back on the primary")
    a.oracle.player_rpc(["stop"])


def a_adoption(a, b):
    base, mine = os.environ.get("LYRPLAY_BASE_APP"), os.environ.get("LYRPLAY_APP_PATH")
    if not base or not mine:
        raise CheckFailed("A needs LYRPLAY_BASE_APP (the build before) and LYRPLAY_APP_PATH (this build)")
    terminate()
    install(base)
    configure(a.proxied())
    wipe_cache()
    launch(a)
    load(a)
    root = cache_root()
    # The base build saves originals on a guess and replaces them once the
    # first stream has said what FLAC becomes: wait until its copies stand.
    before = fingerprint(wait_copies(root))
    for _ in range(12):
        time.sleep(8)
        now = fingerprint(wait_copies(root))
        if now == before and len(glob.glob(os.path.join(root, "*.audio"))) == len(IDS):
            break
        before = now
    else:
        raise CheckFailed("the base build's copies never settled")
    note(f"the base build saved {sorted(v[2] for v in before.values())} flat in Lifeboat/")
    a.oracle.player_rpc(["stop"])
    terminate()
    install(mine)
    since = time.time()
    launch(a)
    adopted = wait_log(since, "Adopted", timeout=30)
    note(adopted[-1][-110:])
    root = cache_root()   # installing over the app may move its data container
    folder = os.path.join(root, a.uuid)
    after = fingerprint(copies(folder))
    flat = [n for n in folders() if n != a.uuid]
    if after != before or flat:
        raise CheckFailed(f"not adopted as they were: {before} -> {after}, left in the root: {flat}")
    load(a)
    time.sleep(6)
    downloads = [d for d in a.requests(since, "GET /music/") if any(f"/music/{i}/download" in d for i in IDS)]
    if downloads:
        raise CheckFailed(f"adopted songs were downloaded again: {downloads}")
    play_from_copy(a, " after the update")
    a.oracle.player_rpc(["stop"])
    # A second launch adopts nothing more.
    terminate()
    again = time.time()
    launch(a)
    time.sleep(5)
    if log_lines(again, "Adopted"):
        raise CheckFailed("adopted a second time")
    if fingerprint(copies(folder)) != before:
        raise CheckFailed("the adopted copies changed at the next launch")
    # And they are not lms-test2's.
    terminate()
    configure(b.proxied())
    since = time.time()
    launch(b)
    started = time.time()
    load(b)
    plays_its_own_song(b, a, IDS[0], started, since)
    if a.uuid in folders():
        raise CheckFailed(f"{a.name}'s adopted copies are still there on {b.name}: {folders()}")
    b.oracle.player_rpc(["stop"])


SCENARIOS = [
    ("H", "one LMS at two addresses shares the copies", h_one_lms_two_addresses),
    ("D", "another server never plays the first one's copies", d_switch_servers),
    ("F", "failover to a backup that is another LMS", f_failover_to_another_lms),
    ("A", "copies of the build before are adopted once", a_adoption),
]


def main():
    wanted = [x.upper() for x in sys.argv[1:]] or [s[0] for s in SCENARIOS]
    a = Server("lms-test", 9010, 3490, 9011, 3491, 9099)
    b = Server("lms-test2", 9020, 3500, 9021, 3501, 9098)
    print(f"== two servers: {a.name} {a.uuid}, {b.name} {b.uuid}; ids {IDS} ==", flush=True)
    for track in IDS:
        print(f"   id {track}: {a.name} {a.song(track)}  |  {b.name} {b.song(track)}", flush=True)
    results = []
    try:
        for key, title, scenario in SCENARIOS:
            if key not in wanted:
                continue
            print(f"\n-- {key}: {title}", flush=True)
            try:
                with smoke.scenario_limit(int(os.environ.get("LYRPLAY_SCENARIO_TIMEOUT", "900"))):
                    scenario(a, b)
                results.append((key, "PASS", ""))
                print(f"   PASS {key}", flush=True)
            except (CheckFailed, OSError, KeyError, IndexError, ValueError) as e:
                results.append((key, "FAIL", str(e)))
                print(f"   FAIL {key}: {e}", flush=True)
            finally:
                for server in (a, b):
                    try:
                        server.fault("/end")
                        server.fault("/shape?kbps=0")
                    except CheckFailed:
                        pass
    finally:
        # Back to lms-test direct, backup off, this build.
        terminate()
        if os.environ.get("LYRPLAY_APP_PATH"):
            install(os.environ["LYRPLAY_APP_PATH"])
        configure(a.direct())
        smoke.launch_app()
    print("\n== results ==")
    for key, verdict, why in results:
        print(f"{key}  {verdict}  {why}")
    return 0 if results and all(v == "PASS" for _, v, _ in results) else 1


if __name__ == "__main__":
    sys.exit(main())
