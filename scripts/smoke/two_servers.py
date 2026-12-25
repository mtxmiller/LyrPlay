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
| D | copies saved on lms-test; Settings changed to lms-test2; the same track ids played there; 40 s cut | lms-test's folder deleted at the switch; lms-test2 plays ITS song (title "S2…", its duration) from a stream or from a copy that is proven its own (see `prove_copy_is_servers`); after the cut lms-test2 is where its own queue would be |
| F | primary lms-test, backup lms-test2 (another LMS); copies saved on the primary; primary cut while stopped → failover; same ids on the backup; cut; fail back | on the backup its own song plays (stream, or a copy proven its own), the primary's folder is kept and never exposed; back on the primary its copies play |
| L | LYRPLAY_BASE_APP (a build before per-server folders) saves copies; this build installed over it and first launched with no network | the old files are deleted (none moved into a server's folder), nothing of them plays, and the queue is downloaded again from the verified server |

    LYRPLAY_BASE_APP=<base .app> LYRPLAY_APP_PATH=<this build's .app> \\
        python3 scripts/smoke/two_servers.py [H D F L]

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
    return [n for n in names if n not in ("staging", "addresses.json")]


def short(uuid):
    """A server as the app's log names it: the first group of its uuid."""
    return uuid[:8]


def audio_seconds(path):
    r = run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path], timeout=60)
    try:
        return float(r.stdout.strip())
    except ValueError:
        raise CheckFailed(f"ffprobe could not read {path}: {r.stderr.strip()[:120]}")


def log_time(line):
    """Local epoch of an app log line ("2026-12-25 03:17:02.123456-0500 …")."""
    return time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S")) + float("0" + line[19:26])


def prove_copy_is_servers(server, other, track_id, switched, played_line):
    """The copy that played is `server`'s own: the only file for the id is in
    ITS folder, it was written after the app switched to this server and
    before the copy started playing, the app asked `server`'s proxy for it
    in that time, and its audio has the length of `server`'s song, not of
    the other server's song with the same id."""
    root = cache_root()
    mine = copies(os.path.join(root, server.uuid), [track_id])
    if track_id not in mine:
        raise CheckFailed(f"a copy of id {track_id} played on {server.name}, but its folder has none: {folders()}")
    path = mine[track_id]
    played_at = log_time(played_line)
    written = os.stat(path).st_mtime
    requested = server.requests(switched, f"GET /music/{track_id}/download")
    _, duration = server.song(track_id)
    _, other_duration = other.song(track_id)
    seconds = audio_seconds(path)
    note(f"the copy that played: {os.path.basename(path)} in {short(server.uuid)}/, {os.path.getsize(path)} bytes, "
         f"{seconds:.1f}s of audio ({server.name}'s song {duration:.1f}s, {other.name}'s {other_duration:.1f}s), "
         f"written {written - switched:.1f}s after the switch, {played_at - written:.1f}s before it played")
    if not requested:
        raise CheckFailed(f"{server.name}'s proxy saw no download of id {track_id} since the switch")
    if not (switched - 1 <= written <= played_at + 1):
        raise CheckFailed(f"the copy was not written between the switch and its playback")
    if abs(seconds - duration) > 2 or abs(seconds - other_duration) < 2:
        raise CheckFailed(f"the copy's audio is {seconds:.1f}s long: not {server.name}'s song ({duration:.1f}s)")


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
    if played:
        prove_copy_is_servers(server, other, track_id, switched, played[0])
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
    wait_log(since, f"Server identity {short(a.uuid)}", timeout=30)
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
    wait_log(since, f"Deleting the saved copies of server {short(a.uuid)}", timeout=30)
    if a.uuid in folders():
        raise CheckFailed(f"{a.name}'s folder is still there after the switch: {folders()}")
    note(f"after the switch to {b.name}: folders {folders()}")
    started = time.time()
    load(b)
    plays_its_own_song(b, a, IDS[0], started, since)   # a stream, or a copy fetched from it just now
    cut_and_land(b)
    exposed = log_lines(since, f"Saved copies: now {short(a.uuid)}")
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
    wait_log(since, f"Saved copies: now {short(b.uuid)}", timeout=30)
    time.sleep(3)
    if fingerprint(copies(folder)) != before:
        raise CheckFailed(f"the primary's copies were touched by the failover: {folders()}")
    note(f"on the backup: folders {folders()} (the primary's kept)")
    started = time.time()
    load(b)
    plays_its_own_song(b, a, IDS[0], started, since)
    cut_and_land(b)
    exposed = log_lines(since, f"Saved copies: now {short(a.uuid)}")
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
    wait_log(back, f"Saved copies: now {short(a.uuid)}", timeout=30)
    b.fault("/end")
    if fingerprint(copies(folder)) != before:
        raise CheckFailed("the primary's copies did not survive the failover and back")
    load(a)
    play_from_copy(a, " back on the primary")
    a.oracle.player_rpc(["stop"])


def l_legacy_copies_deleted(a, b):
    base, mine = os.environ.get("LYRPLAY_BASE_APP"), os.environ.get("LYRPLAY_APP_PATH")
    if not base or not mine:
        raise CheckFailed("L needs LYRPLAY_BASE_APP (the build before) and LYRPLAY_APP_PATH (this build)")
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
    # This build's first launch has no network: the old files must neither
    # play nor stay.
    a.fault("/kill")
    a.fault("/outage?secs=600&after=drop")
    try:
        install(mine)
        since = time.time()
        smoke.launch_app()
        deleted = wait_log(since, "saved by an earlier version deleted", timeout=40)
        note(deleted[-1][-100:])
        root = cache_root()   # installing over the app may move its data container
        left = [n for n in (os.listdir(root) if os.path.isdir(root) else []) if n != "staging"]
        audio = glob.glob(os.path.join(root, "**", "*.audio"), recursive=True)
        if audio or [n for n in left if n != "addresses.json"]:
            raise CheckFailed(f"files of the build before are still in the cache: {left} {audio}")
        time.sleep(12)
        played = log_lines(since, "Playing the saved copy") + log_lines(since, "downloaded copy of track")
        if played:
            raise CheckFailed(f"a copy played with nothing saved: {played[0][-120:]}")
        note(f"first launch offline: cache holds {left or 'nothing'}, no copy played")
    finally:
        a.fault("/end")
    back = time.time()
    wait_connected(a, timeout=120)
    load(a)
    folder = os.path.join(cache_root(), a.uuid)
    after = fingerprint(wait_copies(folder))
    downloads = a.requests(back, "GET /music/")
    missing = [i for i in IDS if not any(f"/music/{i}/download" in d for d in downloads)]
    if missing:
        raise CheckFailed(f"ids {missing} are in {short(a.uuid)}/ without a download since the update: {downloads}")
    if any(after[t][0] == before[t][0] for t in IDS):
        raise CheckFailed(f"a file of the build before is in the server's folder: {before} -> {after}")
    note(f"downloaded again from {a.name}: {sorted(v[2] for v in after.values())} in {short(a.uuid)}/")
    play_from_copy(a, " (downloaded after the update)")
    a.oracle.player_rpc(["stop"])


def p_paused_failover_reaches_nothing(a, b):
    """Paused, then both servers are gone: automatic failover moves Settings
    to the backup, but no attempt connects. Play still finds the copies of
    the server the session was on (review 2, finding 5)."""
    terminate()
    configure(a.proxied(), backup=b.proxied())
    wipe_cache()
    launch(a)
    load(a)
    wait_copies(os.path.join(cache_root(), a.uuid))
    time.sleep(8)
    a.oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    paused = a.oracle.status()
    since = time.time()
    for server in (a, b):
        server.fault("/kill")
        server.fault("/outage?secs=600&after=drop")
    note(f"paused at track {paused['index']} {paused['time']:.1f}s; both servers cut")
    wait_log(since, "switching to backup", timeout=90)   # .info: still in the log's memory this soon
    time.sleep(8)   # the attempt on the backup fails too
    changed = log_lines(since, "Saved copies: now ")
    if changed:
        raise CheckFailed(f"a failover that reached no server changed whose copies are exposed: {changed[0][-120:]}")
    pressed = time.time()
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.play"], check=True)
    note("pressed Play with both servers unreachable")
    deadline = time.time() + 45
    played = []
    while time.time() < deadline and not played:
        time.sleep(3)
        played = log_lines(pressed - 1, "Offline: playing saved music") + log_lines(pressed - 1, "playing the saved copies")
    if not played:
        raise CheckFailed("Play with both servers unreachable did not play the session's saved copies")
    note(f"offline: {played[-1][-110:]}")
    changed = log_lines(since, "Saved copies: now ")
    if changed:
        raise CheckFailed(f"the copies exposed changed during the outage: {changed[0][-120:]}")

    # The same from a cold launch (review 3): nothing has connected this
    # launch when failover moves Settings to the backup, the offline player
    # offers the primary's music, and playing it must start the copy.
    terminate()
    cold = time.time()
    smoke.launch_app()
    # Failover alternates every few seconds while nothing connects: press
    # while Settings are on the backup (right after a switch to it).
    deadline, pressed = time.time() + 120, None
    while time.time() < deadline and pressed is None:
        moves = log_lines(cold, "attempts - ")   # "switching to backup" / "falling back to primary"
        # (not the first seconds: the app offers saved music once the server has been unreachable for 8 s)
        if (time.time() - cold > 15 and moves and "switching to backup" in moves[-1]
                and time.time() - log_time(moves[-1]) < 2.5):
            pressed = time.time()
        else:
            time.sleep(0.5)
    if pressed is None:
        raise CheckFailed("no moment right after a failover to the backup was caught")
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.playsaved"], check=True)
    time.sleep(1)
    if "switching to backup" not in log_lines(cold, "attempts - ")[-1]:
        raise CheckFailed("Settings moved back to the primary before the press: not the case under test")
    note("cold launch, both servers unreachable, failover tried: pressed Play saved music")
    wait_log(pressed - 1, "Offline: playing saved music", timeout=30)
    # The decoder opened a file in the primary's folder and playback began
    # (.info lines: still in the log's memory this soon).
    opened = [l for l in wait_log(pressed - 1, "Starting decoder for", timeout=30) if f"Lifeboat/{a.uuid}/" in l]
    if not opened:
        raise CheckFailed("what started is not a copy from the primary's folder")
    wait_log(pressed - 1, "Push stream playback started", timeout=20)
    refused = log_lines(pressed - 1, "could not be started")
    if refused:
        raise CheckFailed(f"the offered copy did not start: {refused[0][-120:]}")
    changed = log_lines(pressed - 1, "Saved copies: now none")
    if changed:
        raise CheckFailed(f"starting the copy hid the copies: {changed[0][-120:]}")
    note(f"cold launch: the copy plays: {opened[-1][-70:]}")
    terminate()


SCENARIOS = [
    ("H", "one LMS at two addresses shares the copies", h_one_lms_two_addresses),
    ("D", "another server never plays the first one's copies", d_switch_servers),
    ("F", "failover to a backup that is another LMS", f_failover_to_another_lms),
    ("L", "copies of the build before are deleted, not adopted", l_legacy_copies_deleted),
    ("P", "a failover that reaches no server keeps the session's copies", p_paused_failover_reaches_nothing),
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
