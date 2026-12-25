#!/usr/bin/env python3
"""Two LMS servers with the same track ids: saved copies and the saved
position stay with their server.

bd LMS_StreamTest-92bz.3 (parts 3 and 4 of 4). The rig has two servers on one host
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
| R | paused mid-song on lms-test (track 2) and on lms-test2 (track 0), the app pointed at one, then the other, then back; on lms-test: background and foreground with the connection alive, then frozen 40 s (SIGSTOP: LMS drops the player) and opened, then Play | each server stays paused at ITS place through every launch and recovery (the other's saved position is logged as not used and kept); after the freeze the launch's jump goes to lms-test's own track and second, and no jump anywhere else; Play continues there; back on lms-test2 its place is its own |
| B | primary lms-test paused at track 2, backup lms-test2 (another LMS) paused at track 0; primary cut → failover; frozen 40 s, Play on the backup; fail back; frozen 40 s, Play on the primary | the backup plays ITS track 0 from its own second, never the primary's track 2; back on the primary Play continues the primary's track 2 where it was paused: the resume point survived the failover and back |
| X | one address (a local forwarder on this Mac) that leads to lms-test, then to lms-test2, then to lms-test again: the same address, another uuid | on lms-test2 behind lms-test's address nothing is jumped to lms-test's place (app log: the address answers as another server), lms-test2 stays where it was; lms-test behind the address again is still paused at its place |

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


RECOVERY_KEYS = ["lyrplay_recovery_index", "lyrplay_recovery_position", "lyrplay_recovery_timestamp",
                 "lyrplay_recovery_index_bumped_at", "lyrplay_recovery_sets",
                 # written by earlier builds of this branch:
                 "lyrplay_recovery_owner", "lyrplay_recovery_parked"]


def forget_positions():
    """No saved position for any server (the app must not be running). The
    copies scenarios start playback right after a launch: a position saved
    for that server by a scenario before would be restored, paused, over it."""
    plist = os.path.join(container(), "Library", "Preferences", BUNDLE)
    for key in RECOVERY_KEYS:
        run(["xcrun", "simctl", "spawn", SIM, "defaults", "delete", plist, key])


def configure(primary, backup=None, host=None):
    """The app's servers (web port, SlimProto port), the primary active."""
    seed("ServerHost", "-string", host or HOST)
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


# MARK: the saved position (part 4)

def park(server, index, seconds):
    """Pause `server` on track `index` near `seconds`: the app saves that place for it."""
    o = server.oracle
    load(server)
    o.player_rpc(["playlist", "index", index])
    o.wait_until_advancing(timeout=25)
    o.player_rpc(["time", seconds])
    time.sleep(4)
    # The lock-screen Pause: the app saves track, second and when (a pause
    # LMS sends saves no "when", and nothing is resumed without it).
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.pause"], check=True)
    time.sleep(5)
    s = o.status()
    note(f"{server.name} paused at track {s['index']} {s['time']:.1f}s")
    if s["mode"] != "pause" or s["index"] != index:
        raise CheckFailed(f"{server.name} is {s['mode']} at track {s['index']}, expected paused at track {index}")
    return s


def still_at(server, place, what, tolerance=4.0, mode="pause"):
    """`server` is where `place` says (its own paused spot), not anywhere else."""
    s = server.oracle.status()
    note(f"{what}: {server.name} {s['mode']} at track {s['index']} {s['time']:.1f}s (its place: track {place['index']} {place['time']:.1f}s)")
    if s["mode"] != mode or s["index"] != place["index"] or abs(s["time"] - place["time"]) > tolerance:
        raise CheckFailed(f"{what}: {server.name} is {s['mode']} at track {s['index']} {s['time']:.1f}s, "
                          f"expected {mode} at track {place['index']} {place['time']:.1f}s")
    return s


def plays_from(server, place, what, pressed):
    """Play continued `server`'s own paused song: its track, and no further on than the time since the press."""
    server.oracle.wait_until_advancing(timeout=30)
    s = server.oracle.status()
    since = time.time() - pressed
    note(f"{what}: {server.name} {s['mode']} at track {s['index']} {s['time']:.1f}s, {since:.0f}s after Play "
         f"(paused at track {place['index']} {place['time']:.1f}s)")
    if s["index"] != place["index"] or not (place["time"] - 4 <= s["time"] <= place["time"] + since + 4):
        raise CheckFailed(f"{what}: Play did not continue {server.name}'s own song from where it was paused")
    server.oracle.assert_time_advancing()


def jumps_logged(since):
    """(track, seconds) of every jump the app logged since `since`: the
    recovery's, and the two a reconnect sends by itself (the correction
    after LMS forgot the player, and the next track when LMS never heard
    that one ended)."""
    found = []
    for line in log_lines(since, " track "):   # one read of the log for all three
        if "Performing playlist recovery: jump to track" in line:
            words = line.split("jump to track", 1)[1].split()
            found.append((int(words[0]), float(words[2])))
        elif "jumping to where the audio stopped: track" in line:
            words = line.split("audio stopped: track", 1)[1].split()
            found.append((int(words[0]), float(words[2])))
        elif "(still in play, time not moving) - starting track" in line:
            found.append((int(line.rsplit("starting track", 1)[1].split()[0]), 0.0))
    return found


def no_jump_to(place, since, what):
    """No recovery jump since `since` went to `place` (another server's saved spot)."""
    wrong = [j for j in jumps_logged(since) if j[0] == place["index"] and abs(j[1] - place["time"]) < 3]
    if wrong:
        raise CheckFailed(f"{what}: the app jumped to the other server's saved place: {wrong}")


def jumped_to_own(server, place, since, what):
    """A recovery jump since `since` went to `server`'s own saved place."""
    jumps = jumps_logged(since)
    note(f"{what}: recovery jumps {jumps}")
    if not any(j[0] == place["index"] and abs(j[1] - place["time"]) < 4 for j in jumps):
        raise CheckFailed(f"{what}: the app did not jump to {server.name}'s own saved place: {jumps}")


def no_jumps(since, what):
    """No recovery jump at all since `since`: nothing needed restoring."""
    jumps = jumps_logged(since)
    note(f"{what}: recovery jumps {jumps}")
    if jumps:
        raise CheckFailed(f"{what}: the app jumped though nothing needed restoring: {jumps}")


NO_RECOVERY_NEEDED = "paused stream still on the server - no recovery needed"


def only_own_jumps(server, place, since, what):
    """What the app did about its saved place since `since`, and that it did
    something: either it jumped, once, to `server`'s own place, or it found
    LMS still holding its paused stream (a reconnect keeps LMS's session)
    and said so. No jump and no such decision is a failure: the check would
    otherwise pass on an app that never looked."""
    jumps = jumps_logged(since)
    note(f"{what}: recovery jumps {jumps}")
    if any(j[0] != place["index"] or abs(j[1] - place["time"]) > 4 for j in jumps):
        raise CheckFailed(f"{what}: a jump went somewhere else than {server.name}'s own place: {jumps}")
    if len(jumps) > 1:
        raise CheckFailed(f"{what}: more than one recovery jump: {jumps}")
    if not jumps:
        decided = log_lines(since, NO_RECOVERY_NEEDED)
        if not decided:
            raise CheckFailed(f"{what}: no recovery jump, and the app never decided that none was needed")
        note(f"{what}: no jump needed ({len(decided)}x '{NO_RECOVERY_NEEDED}')")


def freeze_and_open(server, seconds=40):
    """The app suspended long enough for LMS to drop the player (15 s), then opened: reconnect and jump recovery."""
    import outage
    run(["xcrun", "simctl", "launch", SIM, "com.apple.Preferences"])
    time.sleep(2)
    outage.app_signal("STOP")
    note(f"app in the background and frozen {seconds}s")
    try:
        time.sleep(seconds)
    finally:
        outage.app_signal("CONT")
    opened = time.time()
    run(["xcrun", "simctl", "launch", SIM, BUNDLE])
    wait_connected(server, timeout=60)
    time.sleep(10)
    return opened


def press_play():
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.play"], check=True)
    return time.time()


def r_position_stays_with_its_server(a, b):
    terminate()
    configure(a.proxied())
    launch(a)
    place_a = park(a, 2, 12)
    terminate()
    configure(b.proxied())
    since = time.time()
    launch(b)
    kept = wait_log(since, "not used here, kept for that server", timeout=30)
    note(kept[-1][-140:])
    time.sleep(8)
    no_jump_to(place_a, since, f"first launch on {b.name}")
    place_b = park(b, 0, 5)

    # Back on lms-test: its own place, through the launch's recovery.
    terminate()
    configure(a.proxied())
    since = time.time()
    launch(a)
    back = wait_log(since, "its saved position is the one in use", timeout=30)
    note(back[-1][-100:])
    time.sleep(10)
    no_jump_to(place_b, since, f"launch back on {a.name}")
    jumped_to_own(a, place_a, since, f"launch back on {a.name}")
    still_at(a, place_a, "after the launch")

    # Rule 9, the live path: background and foreground with the connection
    # alive. Nothing needs restoring, so nothing may jump.
    live = time.time()
    run(["xcrun", "simctl", "launch", SIM, "com.apple.Preferences"])
    time.sleep(8)
    run(["xcrun", "simctl", "launch", SIM, BUNDLE])
    time.sleep(8)
    no_jumps(live, "after background and foreground (connection alive)")
    still_at(a, place_a, "after background and foreground (connection alive)")

    # Rule 9, the other path: suspended until LMS dropped us, then opened.
    opened = freeze_and_open(a)
    only_own_jumps(a, place_a, opened - 1, "after the freeze")
    still_at(a, place_a, "after the freeze and reopen")
    pressed = press_play()
    plays_from(a, place_a, "Play", pressed)
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.pause"], check=True)
    time.sleep(5)
    place_a2 = a.oracle.status()

    # And lms-test2's place is still its own.
    terminate()
    configure(b.proxied())
    since = time.time()
    launch(b)
    time.sleep(10)
    no_jump_to(place_a2, since, f"launch back on {b.name}")
    jumped_to_own(b, place_b, since, f"launch back on {b.name}")
    still_at(b, place_b, f"back on {b.name}")
    opened = freeze_and_open(b)
    only_own_jumps(b, place_b, opened - 1, f"{b.name} after a freeze")
    still_at(b, place_b, f"{b.name} after a freeze")
    terminate()


def b_failover_and_back_keeps_resume(a, b):
    terminate()
    configure(b.proxied())
    launch(b)
    place_b = park(b, 0, 5)
    terminate()
    configure(a.proxied(), backup=b.proxied())
    launch(a)
    place_a = park(a, 2, 12)

    since = time.time()
    a.fault("/kill")
    a.fault("/outage?secs=600&after=drop")
    note(f"{a.name} (primary) cut while paused; waiting for the failover to {b.name}")
    b.oracle.player_id = smoke.PLAYER_ID
    wait_connected(b, timeout=120)
    kept = wait_log(since, "not used here, kept for that server", timeout=30)
    note(kept[-1][-140:])
    time.sleep(6)
    opened = freeze_and_open(b)
    pressed = press_play()
    plays_from(b, place_b, "Play on the backup", pressed)
    no_jump_to(place_a, since, "on the backup")
    time.sleep(6)
    run(["xcrun", "simctl", "spawn", SIM, "notifyutil", "-p", "com.lmsstream.debug.remote.pause"], check=True)
    time.sleep(5)
    place_b2 = b.oracle.status()

    # Fail back: the primary returns, the backup goes.
    a.fault("/end")
    back = time.time()
    b.fault("/kill")
    b.fault("/outage?secs=180&after=drop")
    wait_connected(a, timeout=120)
    time.sleep(8)
    still_at(a, place_a, "back on the primary")
    opened = freeze_and_open(a)
    no_jump_to(place_b2, back, "back on the primary")
    still_at(a, place_a, "back on the primary, after a freeze")
    pressed = press_play()
    plays_from(a, place_a, "Play back on the primary", pressed)
    no_jump_to(place_b2, back, "Play back on the primary")
    b.fault("/end")
    a.oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    terminate()


class Forwarder:
    """One local address (127.0.0.1, a web and a SlimProto port) that leads
    to whichever server it is pointed at: the same address, another LMS.
    Runs `forward.py` (written next to the rig's logs) as a child."""

    CODE = r"""
import socket, sys, threading
target = {}
refuse = [False]
REFUSAL = b"HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"LMS\"\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
def first_request(client):
    # The whole first request of a JSON-RPC connection (the app sends one per connection).
    data = b""
    client.settimeout(5)
    try:
        while b"\r\n\r\n" not in data:
            chunk = client.recv(65536)
            if not chunk: return data
            data += chunk
            if not data.startswith(b"POST /jsonrpc.js"): return data
        head, _, body = data.partition(b"\r\n\r\n")
        length = 0
        for line in head.split(b"\r\n"):
            if line.lower().startswith(b"content-length:"): length = int(line.split(b":")[1])
        while len(body) < length:
            chunk = client.recv(65536)
            if not chunk: break
            body += chunk; data += chunk
    except OSError:
        pass
    finally:
        client.settimeout(None)
    return data
def pipe(a, b):
    try:
        while True:
            data = a.recv(65536)
            if not data: break
            b.sendall(data)
    except OSError:
        pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        s.close()
def serve(kind, port):
    listener = socket.socket(); listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port)); listener.listen(64)
    while True:
        client, _ = listener.accept()
        threading.Thread(target=handle, args=(kind, client), daemon=True).start()
def handle(kind, client):
    first = b""
    if kind == "web" and refuse[0]:
        # The server asks for a login when asked which LMS it is; all else passes.
        first = first_request(client)
        if first.startswith(b"POST /jsonrpc.js") and b"serverstatus" in first:
            try: client.sendall(REFUSAL)
            except OSError: pass
            client.close(); return
        # One request per connection while refusing: a kept-alive connection
        # would carry a later `serverstatus` past the check above.
        head, sep, rest = first.partition(b"\r\n\r\n")
        if sep:
            lines = [l for l in head.split(b"\r\n") if not l.lower().startswith(b"connection:")]
            first = b"\r\n".join(lines + [b"Connection: close"]) + sep + rest
    try:
        upstream = socket.create_connection(target[kind], timeout=10); upstream.settimeout(None)
        if first: upstream.sendall(first)
    except (OSError, KeyError):
        client.close(); return
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()
web, slim = int(sys.argv[1]), int(sys.argv[2])
for kind, port in (("web", web), ("slim", slim)):
    threading.Thread(target=serve, args=(kind, port), daemon=True).start()
print("ready", flush=True)
for line in sys.stdin:   # "host webport slimport", or "refuse 1" / "refuse 0"
    words = line.split()
    if words[0] == "refuse":
        refuse[0] = words[1] == "1"
    else:
        host, w, s = words
        target["web"], target["slim"] = (host, int(w)), (host, int(s))
    print("ok", flush=True)
"""

    def __init__(self, web=19031, slim=13531):
        import subprocess
        import tempfile
        self.web, self.slim = web, slim
        path = os.path.join(tempfile.mkdtemp(prefix="lyrplay-forward-"), "forward.py")
        with open(path, "w") as f:
            f.write(self.CODE)
        self.child = subprocess.Popen([sys.executable, path, str(web), str(slim)], stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, text=True)
        if self.child.stdout.readline().strip() != "ready":
            raise CheckFailed("the local forwarder did not start")

    def point_at(self, server):
        self.child.stdin.write(f"{HOST} {server.web} {server.slim}\n")
        self.child.stdin.flush()
        if self.child.stdout.readline().strip() != "ok":
            raise CheckFailed("the local forwarder did not take its target")

    def refuse_identity(self, on):
        """`serverstatus` is answered with a 401 (the server asks for a login); everything else passes."""
        self.child.stdin.write(f"refuse {1 if on else 0}\n")
        self.child.stdin.flush()
        if self.child.stdout.readline().strip() != "ok":
            raise CheckFailed("the local forwarder did not take the order")

    def ports(self):
        return (self.web, self.slim)

    def stop(self):
        self.child.kill()


def x_same_address_another_lms(a, b):
    forwarder = Forwarder()
    try:
        terminate()
        configure(b.direct())
        launch(b)
        place_b = park(b, 0, 5)
        terminate()
        forwarder.point_at(a)
        configure(forwarder.ports(), host="127.0.0.1")
        launch(a)
        place_a = park(a, 2, 12)
        note(f"127.0.0.1:{forwarder.web} is {a.name} ({short(a.uuid)}); its place saved")

        # The same address is another LMS now.
        terminate()
        forwarder.point_at(b)
        since = time.time()
        launch(b)
        conflict = wait_log(since, "not the one recorded for it", timeout=30)
        note(conflict[-1][-150:])
        time.sleep(10)
        no_jump_to(place_a, since, f"{b.name} behind {a.name}'s address")
        still_at(b, place_b, f"{b.name} behind {a.name}'s address")
        opened = freeze_and_open(b)
        no_jump_to(place_a, opened - 1, f"{b.name} behind {a.name}'s address, after a freeze")
        still_at(b, place_b, f"{b.name} behind {a.name}'s address, after a freeze")

        # And the first LMS again.
        terminate()
        forwarder.point_at(a)
        since = time.time()
        launch(a)
        time.sleep(10)
        no_jump_to(place_b, since, f"{a.name} behind the address again")
        jumped_to_own(a, place_a, since, f"{a.name} behind the address again")
        still_at(a, place_a, f"{a.name} behind the address again")
        opened = freeze_and_open(a)
        only_own_jumps(a, place_a, opened - 1, f"{a.name} behind the address again, after a freeze")
        still_at(a, place_a, f"{a.name} behind the address again, after a freeze")
        terminate()
    finally:
        forwarder.stop()


def u_unrecorded_address_refuses_then_answers(a, b):
    """Review round 1, finding 1: the LMS a position was saved for, reached
    at an address the app has no record of, refusing to say which LMS it is.
    No blind jump there, and the resume is not lost: the app keeps asking,
    and restores the position when the server answers."""
    forwarder = Forwarder(web=19032, slim=13532)   # not scenario X's address
    try:
        terminate()
        # Nothing is recorded for the forwarder's address: an earlier run of U left it recorded as lms-test.
        plist = os.path.join(container(), "Library", "Preferences", BUNDLE)
        run(["xcrun", "simctl", "spawn", SIM, "defaults", "delete", plist, "lyrplay_server_identity_book"])
        configure(a.proxied())
        launch(a)
        place_a = park(a, 2, 12)
        terminate()

        forwarder.point_at(a)
        forwarder.refuse_identity(True)
        configure(forwarder.ports(), host="127.0.0.1")
        since = time.time()
        launch(a)
        waiting = wait_log(since, "may be this server's, which has not said which LMS it is", timeout=60)
        note(waiting[-1][-150:])
        time.sleep(12)
        no_jumps(since, f"{a.name} at an unrecorded address, refusing to say which LMS it is")
        # LMS has the relaunched player stopped on its track (nothing restored it yet): not playing, not moved.
        s = a.oracle.status()
        note(f"while the server refuses: {a.name} {s['mode']} at track {s['index']} {s['time']:.1f}s")
        if s["mode"] == "play" or s["index"] != place_a["index"]:
            raise CheckFailed(f"while the server refuses: {a.name} is {s['mode']} at track {s['index']}, "
                              f"expected not playing on track {place_a['index']}")

        answered = time.time()
        forwarder.refuse_identity(False)
        restored = wait_log(answered, "the saved position is its own - restoring it now", timeout=90)
        note(restored[-1][-150:])
        time.sleep(12)
        jumps = jumps_logged(answered)
        if len(jumps) != 1:
            raise CheckFailed(f"expected exactly one recovery jump once the server answered: {jumps}")
        jumped_to_own(a, place_a, answered, "once the server said which LMS it is")
        still_at(a, place_a, "after the position was restored")   # paused there: the silent recovery's pause landed

        # And it is used up: opening the app again restores nothing twice.
        again = time.time()
        run(["xcrun", "simctl", "launch", SIM, "com.apple.Preferences"])
        time.sleep(6)
        run(["xcrun", "simctl", "launch", SIM, BUNDLE])
        time.sleep(8)
        no_jumps(again, "opening the app again")
        still_at(a, place_a, "after opening the app again")
        terminate()
    finally:
        forwarder.stop()


SCENARIOS = [
    ("H", "one LMS at two addresses shares the copies", h_one_lms_two_addresses),
    ("D", "another server never plays the first one's copies", d_switch_servers),
    ("F", "failover to a backup that is another LMS", f_failover_to_another_lms),
    ("L", "copies of the build before are deleted, not adopted", l_legacy_copies_deleted),
    ("P", "a failover that reaches no server keeps the session's copies", p_paused_failover_reaches_nothing),
    ("R", "the saved position stays with its server", r_position_stays_with_its_server),
    ("B", "failover to another LMS and back keeps the primary's resume point", b_failover_and_back_keeps_resume),
    ("X", "the same address, another LMS: no jump to the first one's place", x_same_address_another_lms),
    ("U", "an unrecorded address that refuses to say which LMS it is: no blind jump, resume when it answers",
     u_unrecorded_address_refuses_then_answers),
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
                    terminate()
                    forget_positions()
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
