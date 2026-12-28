#!/usr/bin/env python3
"""Outage scenarios: LyrPlay rides out a network drop (ride-out phase 1).

The app talks to LMS through faultproxy.py (scripts/smoke/faultproxy.py, on
the host next to the LMS); this script cuts the proxy's traffic and checks
LMS directly — the oracle never goes through the proxy, so it keeps working
while the player's "network" is down.

    LYRPLAY_APP_WEB_PORT=9011 LYRPLAY_APP_SLIM_PORT=3491 scripts/smoke/run.sh S1
    python3 scripts/smoke/outage.py            # the default set (O1-O4)
    python3 scripts/smoke/outage.py O1 O3      # a subset, in the order named
    python3 scripts/smoke/outage.py P1 O32 P1  # repeats allowed: order checks
    python3 scripts/smoke/outage.py --fresh O6 C4      # relaunch the app before each scenario
    python3 scripts/smoke/outage.py --fresh=C4 O7 C4   # ... before C4 only
    python3 scripts/smoke/outage.py --app-log /tmp/app.log O6   # live app log (.info too)

Every scenario sets up what it depends on (queue, position, saved copies, the
app's plan) and the runner resets the rest before each one (outage ended, cap
off, player connected, repeat/shuffle/sync off), so a result does not depend
on what ran before. Every wait has a time limit, and so has each scenario
(LYRPLAY_SCENARIO_TIMEOUT, 1200s).

Env: the smoke.py knobs (LYRPLAY_LMS_HOST/PORT, LYRPLAY_PLAYER_NAME/ID), plus
    LYRPLAY_FAULT_CTL   fault proxy control URL (http://<LMS host>:9099; lane 2: 9097)
    LYRPLAY_LANE        1 (default) or 2: the rig lane (lane.py). Lane 2's app goes
                        through its own proxy (9012/3492): LYRPLAY_PROXY=1 for run.sh.
    LYRPLAY_LIFEBOAT=1  the app runs with -Lifeboat 2 (O4 then expects continuous playback)

| ID | Outage | Pass criteria |
|----|--------|---------------|
| O1 | 25s, playing, connections survive (after=resume) | same track; LMS time = start + wall clock (±3s) once back: the audio never stopped and LMS never restarted it |
| O2 | 25s, playing, connections reset at the end (after=drop: Wi-Fi → cellular) | same track; time = start + wall clock (±4s) after recovery, never backwards |
| O3 | 40s, paused, connections reset | still paused at the paused time (±1s); Play resumes there |
| O4 | 90s, playing, download killed at the start (the buffer runs dry) | same track; resumes where the audio stopped: past LMS's frozen time, behind the wall clock |
| O5 | 320s, as O4 (LMS forgets the player after 300s) — slow, run only when named | as O4 |
| O6 | phase 2 (`-Lifeboat 2`): the copies saved first (uncapped), then a seek under a cap (400 kbit/s, or 1.25× the song's bitrate when that is more: a mobile link that still carries the stream) starts a stream that is cut 20s later, 90s offline | a stream was open at the cut; LMS lands where continuous playback would be (±6s): the downloaded copy took over mid-track |
| O7 | phase 2: 420s, download killed (crosses track boundaries and LMS's forget time) | as O6, on the right later track |
| O8 | phase 2: 240s offline, lock-screen Next, Pause, Play (Debug-build button hook) | LMS on the next track at the time played there (±6s) |
| O9 | phase 2: 90s offline, Pause after 20s | LMS paused afterwards, time not moving |
| O11 | no outage: paused, app frozen 40s (like iOS suspending it), lock-screen Play as it wakes | LMS playing again (the button reached LMS, not just the phone's old buffer) |
| O12 | phase 2: 120s offline, Next; then the web side is back while SlimProto still refuses (20s) | LMS on the next track at the time played there (±6s): a save during the refusals must not put back LMS's old track |
| O10 | phase 2: paused, app quit, relaunched with the server unreachable (150s), "Play Saved Music" | LMS lands where the saved music got to (±8s), playing |
| O13 | phase 2: last track of the playlist, 150s offline, its copy ends (repeat off) | the last track never plays again; 25s later LMS stopped, not wrapped to track 0 |
| O14 | phase 2: as O13 with repeat all | LMS playing: the wrap (track 0) or the end of the last track, never replaying what was heard |
| O15 | phase 2: shuffle on, 240s offline across a boundary | LMS on the track (by id) and time continuous playback in SHUFFLED order would give (±6s) |
| O42 | shuffle on, 330s offline (LMS forgets the player and loads the queue again in a new shuffle order) — slow, run only when named | LMS on the song the copies reached (by id, wherever it is in the new order) at the continuous time (±6s), then on in the new order |
| O43 | one-way SlimProto link (`/uplink`) from ~35s before a song ends: the STMd is lost, LMS closes the player, it reconnects before the buffer drains | LMS playing the next track afterwards (not "play" on the ended one with its time frozen) |
| O16 | phase 2: seek +60s, download killed 1s later, 90s offline | LMS at the seeked position + wall clock (±8s): the copy took over at the right place |
| O17 | phase 2: as O16, killed 6s after the seek (the 3s time poll has caught up) | as O16 |
| O18 | phase 2: 120s offline, back for 2s, 25s offline again (during the reconnect jump) | as O6 (±8s) |
| O19 | phase 2: 240s offline; meanwhile another controller inserts an album after the current track | LMS on the song played offline (found by id), at the time played there (±8s) |
| O20 | phase 2: offline Pause, 330s outage (LMS forgets the player) | LMS stopped, on the paused song (by id); then lock-screen Play goes on from the time where Pause was pressed (±5s) |
| O44 | O20 in about a minute: LMS is told to forget the player (what its 300s timer does) once it counts as disconnected, then the outage ends | as O20 |
| O45 | O44, and the connection drops twice more for 2s right after the outage | as O20 |
| O46 | O44 with a slow link when it is back, and Next (JSON-RPC) while LMS's own restart is still loading | LMS playing the next song, time advancing: the paused place is not put back over it |
| O47 | O44, but Play is pressed in another controller (JSON-RPC `play`, as Material does) | as O20 |
| O48 | live radio (two stations queued, `LYRPLAY_RADIO_URLS`; needs internet) paused, app suspended and forgotten by LMS, then opened; twice, with Play from the lock screen and from another controller | LMS stays stopped on the station for 25s and the app opens no stream; Play starts that station, time advancing |
| O49 | no outage: paused, app frozen 40s, SlimProto refused as it wakes, lock-screen Play, SlimProto back 1.5s later (the first reconnect attempt fails, the second works) | audio (LMS time moving) within 12s of the press, at the paused place, one jump in the next 20s |
| O50 | O49, and LMS has forgotten the player meanwhile | as O49 |
| O51 | O49, but Pause is pressed once the app has decided to jump, while its last question to LMS is out (the answer is lost) | in the next 40s LMS is never in play, no jump, no audio start in the app log |
| O21 | phase 2: as O13 with a 330s outage (LMS forgets the player) | as O13 |
| O22 | phase 2: the next track's copy deleted (failed download), outage across that boundary | offline playback stops there; LMS back at the end of that track or the start of the next, never replaying what was heard |
| O23 | phase 2: 150s offline; LyrPlay backgrounded (Settings app in front) 30s and foregrounded meanwhile | as O6 (±8s); screenshot of the offline player saved |
| O24 | phase 2: an (unreachable) backup server configured, 150s offline with copies; relaunches the app with the pref and reverts it | as O6 (±8s); screenshots every 20s show whether the offline UI flickers as the reconnect alternates servers |
| O25 | phase 2: a mixed FLAC/MP3 queue (`LYRPLAY_MIXED_TRACKS`), 240s offline across a FLAC → MP3 boundary (Opus copy, then the MP3 original at another rate) | as O6 (±8s) |
| O26 | phase 2: seek +20s into a 400 kbit/s stream, the cut track's copy holds the wrong audio (another copy written over it), 60s offline | the splice can't match, so the copy restarts near the cut instead of being skipped: LMS back on the same track at the wall-clock position (±10s), "Restarting the copy" in the app log |
| O27 | phase 2: 60s offline with a Next at 20s (the copy of the next track); then web requests held 32s while SlimProto is back and delivered when the hold ends (the reconnect jump times out, its retry goes out, the first jump lands late) | LMS on the continuous position (±8s), "Handback" in the app log, no stream after the outage, time never steps back |
| O28 | all connections cut (SlimProto reconnects at once) with Material's next cometd request stranded by the proxy (`/strand`): alive, never answered, like a request orphaned by a cellular → Wi-Fi handover | the app restarts Material's link ("Material link restarted" in the app log) and Material reports it back within 25s of the cut; no further loss; time never steps back |
| O29 | phase 2 (bd kpu0): paused online (LMS knows), then 150s with every connection reset and new ones accepted but silent (a weak cellular link: iOS still reports a network); lock-screen Play 20s in | LMS playing where the saved music got to, counted from when the copies started (they wait 6-12s for the server first); the output volume is not 0 while they play (app log, debug build) |
| O30 | as O29, new connections refused (no route) | as O29 |
| O31 | as O29, but LyrPlay is backgrounded and opened on the weak link before Play (app-open recovery runs) | as O29; screenshot of what the user sees |
| O34 | phase 2 (car 2026-11-17): paused online, app in the background, web side dead 120s (held, sockets reset) while SlimProto stays up, lock-screen Play | the saved copies take over (app log) within 25s; LMS playing where they got to once the web side is back (-18/+4s) |
| O35 | as O34, app in front | as O34 |
| O36 | as O34, the phone's saved position cleared (Debug hook `forgetposition`) | as O34: the copies start from LMS's track stored with the download plan |
| O37 | as O34, the stream socket frozen instead of reset | as O34 |
| O38 | web side dead 30s (SlimProto up), Play 3s in | LMS playing within 60s of the link coming back: the Play is not lost |
| O39 | web side held 40s and delivered late (after=resume) with the answers dropped 30s (`/oneway`): the press's jump lands at LMS while the copies play | the copy plays on ("the saved copy plays on" in the app log); LMS where the copies got to (-18/+4s) |
| O40 | as O39, the answers come back with the late delivery | the jump's strm hands back to the copy; LMS where the copies got to (-18/+4s) |
| O41 | web dead 40s, Play 3s in, up 4s, dead 60s more | no "out of retries"; LMS where the copies got to (-18/+4s) |
| P1 | saved copies online: once the app's plan holds this queue, seek track 0 to 25s before its end | track 1 plays from its copy (app log), no stream request for it (proxy /requests), the boundary on time (-4/+10s) |
| P2 | a song playing from its copy, 150s offline | LMS on the continuous position (±6s), no stream opened |
| P3 | a song playing from its copy, signal off/on every 3-5s for 2 min (resume and drop alternate) | LMS on the continuous position (±10s), no stream request and no streaming decision |
| P4 | a copy plays 50s before its end, 120s offline (the next song's copy follows) | LMS on the continuous position (±6s), "Handback" in the app log, no stream after the outage; still continuous 10s before that song ends (after the next song's strm) |
| P5 | seek in a song playing from its copy | the seek streams; the next song plays from its copy |
| P6 | repeat one; repeat all at the last song; shuffle | the same song / track 0 / the next in LMS's play order, each from its copy, no stream |
| P7 | Next twice mid-song (`playlist index +1`, what Material sends) | the right song from 0, from its copy, no stream |
| P8 | a sync group with a fake second player (`fakeplayer.py` on the LMS host), a jump and Next | both stream although copies exist ("in a sync group") |
| P9 | ten songs from copies (jumps) | no stream; LMS's idle transcoder for each song is closed at the next strm (at most one pipeline at once, none after stop) |
| C1 | slow link (bd tes3): the stream capped at half the song's bitrate from the start, 75s | the output runs dry and the app reports it (STMo in the app log), LMS pauses to rebuffer and resumes at least once; LMS still in play, time advancing once the cap is lifted |
| C2 | slow link (bd jbbf): a song loaded at an eighth of its bitrate, lock-screen Pause right away (LMS still BUFFERING, where it drops a Pause) | LMS paused within 60s, time not moving; the app paused on the phone at the press (app log) and LMS confirmed; Play resumes |
| C3 | slow link (bd jbbf): the 2026-10-24 car log — a starved stream, lock-screen Pause mid-rebuffering | the phone pauses at once (app log), LMS paused within 45s, time not moving; Play resumes |
| C5 | app started again, then a jump with a fade-in (LMS starts it with an unpause) on a slow link, lock-screen Pause while it buffers, then the album loaded over JSON-RPC | LMS in play and time advancing within 15s |
| C4 | slow link (bd xrvg), `-Lifeboat 2`, saved copies cleared first (app quit, files deleted, app started again): three times the song's bitrate until a copy download starts (held until the queue is 25s ahead), then half of it for 40s, then uncapped | the app holds the downloads once the queue drains (app log), no new download starts meanwhile; released within 30s of the cap lifting and the suspended copy completes within 60s |
"""
import glob
import json
import re
import shutil
import shlex
import os
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402
from smoke import CheckFailed, run  # noqa: E402  (run: subprocess with a deadline)

FAULT_CTL = smoke.LANE["fault_ctl"]   # this lane's proxy, never another lane's (lane.resolve)


def fault(path):
    r = run(["curl", "-s", "-m", "5", f"{FAULT_CTL}{path}"], timeout=10)
    if r.returncode != 0:
        raise CheckFailed(f"fault proxy at {FAULT_CTL} not reachable (curl exit {r.returncode})")
    return r.stdout


connected = smoke.player_connected


def fresh_start(oracle, album_id, settle=8):
    """Album loaded from track 1, playing at 1x, a few seconds in."""
    smoke.load_album(oracle, album_id)
    oracle.wait_until_advancing(timeout=15)
    time.sleep(settle)
    return oracle.status()


def outage(secs, after):
    print(f"   … outage {secs}s (after={after})", flush=True)
    fault(f"/outage?secs={secs}&after={after}")
    time.sleep(secs)


def wait_back(oracle, timeout=30):
    """Player connected again and LMS time moving."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if connected(oracle):
            try:
                oracle.wait_until_advancing(timeout=max(2.0, deadline - time.time()))
                return
            except CheckFailed:
                pass
        time.sleep(1)
    raise CheckFailed(f"player not back and playing {timeout}s after the outage: {oracle.status()}")


def watch_monotonic(oracle, seconds=8):
    """LMS time never goes back once playback is back (a second restart or a
    restart at LMS's frozen time shows up as a step back)."""
    prev = oracle.status()
    for _ in range(int(seconds)):
        time.sleep(1)
        cur = oracle.status()
        if cur["index"] == prev["index"] and cur["time"] < prev["time"] - 0.5:
            raise CheckFailed(f"time went back {prev['time']:.1f}s → {cur['time']:.1f}s after the outage")
        prev = cur
    return prev


def o1_resume(oracle, album_id):
    s0, w0 = fresh_start(oracle, album_id), time.time()
    outage(25, "resume")
    wait_back(oracle)
    s = watch_monotonic(oracle)
    expected = s0["time"] + (time.time() - w0)
    if s["index"] != s0["index"]:
        raise CheckFailed(f"track changed {s0['index']} → {s['index']}")
    if abs(s["time"] - expected) > 3:
        raise CheckFailed(f"time {s['time']:.1f}s, expected {expected:.1f}±3s (start {s0['time']:.1f}s): "
                          "LMS restarted or the audio stopped")


def o2_cut(oracle, album_id):
    s0, w0 = fresh_start(oracle, album_id), time.time()
    outage(25, "drop")
    wait_back(oracle)
    s = watch_monotonic(oracle)
    expected = s0["time"] + (time.time() - w0)
    if s["index"] != s0["index"]:
        raise CheckFailed(f"track changed {s0['index']} → {s['index']}")
    if abs(s["time"] - expected) > 4:
        raise CheckFailed(f"time {s['time']:.1f}s, expected {expected:.1f}±4s (start {s0['time']:.1f}s)")


def o3_paused(oracle, album_id):
    fresh_start(oracle, album_id)
    oracle.player_rpc(["pause", "1"])
    time.sleep(2)
    p0 = oracle.status()
    if p0["mode"] != "pause":
        raise CheckFailed(f"did not pause: {p0}")
    outage(40, "drop")
    deadline = time.time() + 30
    while time.time() < deadline and not connected(oracle):
        time.sleep(1)
    time.sleep(4)  # let any reconnect handling run
    s = oracle.status()
    if s["mode"] != "pause" or abs(s["time"] - p0["time"]) > 1:
        raise CheckFailed(f"after the outage: mode {s['mode']}, time {s['time']:.1f}s; "
                          f"expected pause at {p0['time']:.1f}s")
    oracle.player_rpc(["pause", "0"])
    oracle.wait_until_advancing(timeout=15)
    s = oracle.status()
    if s["index"] != p0["index"] or not (p0["time"] - 1 <= s["time"] <= p0["time"] + 8):
        raise CheckFailed(f"Play resumed at {s['time']:.1f}s (track {s['index']}), "
                          f"expected about {p0['time']:.1f}s on track {p0['index']}")


LIFEBOAT = os.environ.get("LYRPLAY_LIFEBOAT") == "1"   # app launched with -Lifeboat 2


def o4_dry(oracle, album_id):
    if LIFEBOAT:
        # With downloaded copies the buffer never runs dry: playback is continuous.
        return lifeboat_continuous(oracle, album_id, 90)
    # Kill the download first: only LyrPlay's own buffer (~35s) is left, so the
    # audio stops well inside the outage. (Socket buffers alone can hold
    # minutes of compressed audio: 190s in the simulator rig.)
    s0, w0 = fresh_start(oracle, album_id), time.time()
    fault("/kill?scope=http")
    outage(90, "drop")
    wait_back(oracle, timeout=40)
    s = watch_monotonic(oracle)
    wall = s0["time"] + (time.time() - w0)
    if s["index"] != s0["index"]:
        raise CheckFailed(f"track changed {s0['index']} → {s['index']}")
    if s["time"] <= s0["time"] + 15:
        raise CheckFailed(f"time {s['time']:.1f}s: restarted near LMS's frozen {s0['time']:.1f}s, "
                          "not where the audio stopped")
    if s["time"] > wall - 20:
        raise CheckFailed(f"time {s['time']:.1f}s, wall clock {wall:.1f}s: skipped ahead past audio "
                          "that never played")
    print(f"   … resumed at {s['time']:.1f}s (start {s0['time']:.1f}s, wall clock {wall:.1f}s)")


def o5_forgotten(oracle, album_id):
    # Past LMS's 300s forget time: LMS ignores the reconnect bit and restarts
    # at its saved position; we must still land where the audio stopped.
    if LIFEBOAT:
        # With downloaded copies the audio never stops: on to the next track.
        return lifeboat_continuous(oracle, album_id, 320)
    s0, w0 = fresh_start(oracle, album_id), time.time()
    fault("/kill?scope=http")
    outage(320, "drop")
    wait_back(oracle, timeout=40)
    s = watch_monotonic(oracle)
    wall = s0["time"] + (time.time() - w0)
    if s["index"] != s0["index"]:
        raise CheckFailed(f"track changed {s0['index']} → {s['index']}")
    if s["time"] <= s0["time"] + 15 or s["time"] > wall - 20:
        raise CheckFailed(f"time {s['time']:.1f}s (start {s0['time']:.1f}s, wall {wall:.1f}s): "
                          "not where the audio stopped")
    print(f"   … resumed at {s['time']:.1f}s (start {s0['time']:.1f}s, wall clock {wall:.1f}s)")


def expected_position(durations, index, time_in, elapsed):
    """Track and time after `elapsed` seconds of continuous playback."""
    t = time_in + elapsed
    while index < len(durations) and t >= durations[index]:
        t -= durations[index]
        index += 1
    return index, t


def lifeboat_continuous(oracle, album_id, secs, kbps=0):
    # Needs the app launched with -Lifeboat 2. The copies the outage will play
    # are saved FIRST, on the open link: under the cap a FLAC stream takes the
    # whole link and the downloads wait for it (bd xrvg), so a copy an earlier
    # scenario dropped (the ones behind the playing song are) was never saved
    # again before the cut and the result depended on what ran before.
    s0 = fresh_start(oracle, album_id, settle=8 if kbps else 25)
    durations = oracle.playlist_durations()
    last, _ = expected_position(durations, s0["index"], s0["time"], secs + 120)
    wait_for_copies(oracle, list(range(s0["index"], min(last, len(durations) - 1) + 1)), timeout=180)
    if kbps:
        # A stream that is still coming in at the cut: the cap keeps it from
        # landing in the socket buffers at once (on the LAN the whole track
        # does, and nothing is left to cut). A song whose copy is complete
        # only streams after a seek (from its start it plays from the copy,
        # bd 5syr), so seek, under the cap. The cap stays above the song's
        # own bitrate: a starved stream rebuffers and is another scenario (C1).
        cap = max(kbps, song_kbps(oracle) * 5 // 4)
        fault(f"/shape?kbps={cap}")
        try:
            target = oracle.status()["time"] + 10
            t_seek = time.time()
            oracle.player_rpc(["time", f"{target:.1f}"])
            oracle.assert_position(target, tolerance=3.0, timeout=15)
            oracle.wait_until_advancing(timeout=30)
            time.sleep(20)   # the seek's time poll and the stream have settled
            streams = stream_requests(t_seek - 1)
            s0, w0 = oracle.status(), time.time()
            fault("/kill?scope=http")
        finally:
            fault("/shape?kbps=0")
        print(f"   … copies saved, then a stream capped at {cap} kbit/s from the seek to {target:.0f}s "
              f"(stream requests: {len(streams)}); cut at track {s0['index']} {s0['time']:.1f}s", flush=True)
        if not streams:
            raise CheckFailed("the seek opened no stream: nothing to cut (the scenario's setup, not the takeover, failed)")
    else:
        s0, w0 = oracle.status(), time.time()
        fault("/kill?scope=http")
    outage(secs, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)  # a forgotten player's restart, then our correction jump
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 6:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±6s "
                          "(playback did not continue through the outage)")


def o25_mixed_formats(oracle, album_id):
    # A queue mixing FLAC and MP3 files (LYRPLAY_MIXED_TRACKS, track ids in
    # play order, FLAC first): FLAC files get the stream's transcode as
    # copies, MP3 files their originals, so the outage crosses a copy with
    # another format and rate. LMS must land where continuous playback would.
    ids = os.environ.get("LYRPLAY_MIXED_TRACKS", "")
    if not ids:
        raise CheckFailed("set LYRPLAY_MIXED_TRACKS (e.g. 11,130,12,131: FLAC, MP3, ...)")
    oracle.player_rpc(["playlistcontrol", "cmd:load", f"track_id:{ids}"])
    oracle.wait_until_advancing(timeout=15)
    time.sleep(25)  # the copies download
    s0 = oracle.status()
    w0 = time.time()
    durations = oracle.playlist_durations()
    fault("/kill?scope=http")
    outage(240, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s")


SIM_NAME = smoke.SIM_NAME   # main() makes it the UDID (pin_simulator)
BUNDLE_ID = smoke.BUNDLE_ID


def pin_simulator():
    global SIM_NAME
    SIM_NAME = smoke.pin_simulator()
    return SIM_NAME


def shot_dir():
    """Screenshots have fixed names: a folder per lane."""
    os.makedirs(smoke.LANE["shots"], exist_ok=True)
    return smoke.LANE["shots"]


def press(button):
    """Press a lock-screen button in the simulator app (Debug builds: Darwin
    notification com.lmsstream.debug.remote.<button>)."""
    run(["xcrun", "simctl", "spawn", SIM_NAME, "notifyutil", "-p",
         f"com.lmsstream.debug.remote.{button}"], check=True)
    print(f"   … pressed {button}", flush=True)


def o8_offline_buttons(oracle, album_id):
    # Offline: Next, Pause, Play, then back online. LMS must land on the next
    # track at the time actually played there.
    s0 = fresh_start(oracle, album_id, settle=25)
    fault("/kill?scope=http")
    fault("/outage?secs=240&after=drop")
    print("   … outage 240s (after=drop)", flush=True)
    t0 = time.time()
    time.sleep(40); press("next"); t_next = time.time()
    time.sleep(20); press("pause"); t_pause = time.time()
    time.sleep(90); press("play"); t_play = time.time()
    time.sleep(max(0, 240 - (time.time() - t0)))
    wait_back(oracle, timeout=45)
    time.sleep(4)
    s = watch_monotonic(oracle)
    played = (t_pause - t_next) + (time.time() - t_play)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; expected track {s0['index'] + 1} ~{played:.1f}s")
    if s["index"] != s0["index"] + 1 or abs(s["time"] - played) > 6:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {s0['index'] + 1} {played:.1f}±6s")


def o9_paused_offline(oracle, album_id):
    # Offline: Pause. Back online (< 300s): LMS paused at the time we paused.
    fresh_start(oracle, album_id, settle=25)
    fault("/kill?scope=http")
    fault("/outage?secs=90&after=drop")
    print("   … outage 90s (after=drop)", flush=True)
    t0 = time.time()
    time.sleep(20); press("pause")
    time.sleep(max(0, 90 - (time.time() - t0)))
    deadline = time.time() + 40
    while time.time() < deadline and not connected(oracle):
        time.sleep(1)
    time.sleep(8)
    s = oracle.status()
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s")
    if s["mode"] != "pause":
        raise CheckFailed(f"LMS mode {s['mode']} after a pause made offline, expected pause")
    t = s["time"]
    time.sleep(3)
    if abs(oracle.status()["time"] - t) > 0.5:
        raise CheckFailed("time moving while LMS says paused")


def relaunch_app():
    # Settings were seeded into the app's preferences by run.sh: a plain launch keeps them.
    # (No wait for LMS here: O10 relaunches into an outage. smoke.fresh_app waits.)
    run(["xcrun", "simctl", "terminate", SIM_NAME, BUNDLE_ID])
    smoke.launch_app()
    print("   … app relaunched", flush=True)


def o10_saved_music_launch(oracle, album_id):
    # Quit while playing, relaunch in a "dead spot", play the saved copies,
    # then the network comes back: LMS must move to where the saved music got to.
    # Paused, then quit (the usual way to end up here): the saved position is exact.
    fresh_start(oracle, album_id, settle=25)
    durations = oracle.playlist_durations()
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    s_quit = oracle.status()
    fault("/outage?secs=150&after=drop&new=refuse")
    print(f"   … paused at {s_quit['time']:.1f}s; outage 150s (new connections refused)", flush=True)
    t0 = time.time()
    relaunch_app()
    # After the app's 8 reconnect attempts gave up (~17s): pressing Play must
    # start them again, or LMS is never moved (2026-10-19).
    time.sleep(25)
    press("playsaved"); t_play = time.time()
    time.sleep(max(0, 150 - (time.time() - t0)))
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s_quit["index"], s_quit["time"], time.time() - t_play)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; saved music would be at track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s")


def app_signal(sig):
    # The app in THIS simulator only: pgrep by name also finds the copy another
    # worker's unit tests run in another simulator, and would freeze that one too.
    r = run(["xcrun", "simctl", "spawn", SIM_NAME, "launchctl", "list"])
    pids = [line.split()[0] for line in r.stdout.splitlines()
            if f"UIKitApplication:{BUNDLE_ID}[" in line and line.split()[0].isdigit()]
    if not pids:
        raise CheckFailed(f"app process not found in simulator {SIM_NAME!r}")
    run(["kill", f"-{sig}"] + pids, check=True)


def o11_suspended_play(oracle, album_id):
    # The network is fine; the app's connection died because iOS suspended it.
    # A lock-screen Play then must go to LMS (device log 2026-10-19).
    fresh_start(oracle, album_id, settle=10)
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    app_signal("STOP")
    print("   … app frozen 40s", flush=True)
    try:
        time.sleep(40)
    finally:
        app_signal("CONT")
    press("play")
    wait_back(oracle, timeout=30)
    s = oracle.status()
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s")
    if s["mode"] != "play":
        raise CheckFailed(f"LMS {s['mode']} after lock-screen Play, expected play")


class LiveLog:
    """The app's log from now on, .info lines too (`log show` does not have
    them, and older builds log most of the recovery at .info)."""

    def __enter__(self):
        self.path = tempfile.mktemp(prefix="lyrplay-live-", suffix=".log")
        out = open(self.path, "w")
        self.proc = subprocess.Popen(   # the alarm ends it if this script is killed
            ["perl", "-e", "alarm shift; exec @ARGV or die", "600",
             "xcrun", "simctl", "spawn", SIM_NAME, "log", "stream", "--level", "info", "--style", "compact",
             "--predicate", 'subsystem == "com.lmsstream"'],
            stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
        out.close()
        deadline = time.time() + 15
        while not self.lines("") and time.time() < deadline:   # the app logs every second while it plays
            time.sleep(0.2)
        return self

    def __exit__(self, *_):
        self.proc.kill()
        self.proc.wait()
        os.unlink(self.path)

    def lines(self, pattern):
        """(epoch, line) of the lines with `pattern`; the stream can repeat a line."""
        found = {}
        for line in open(self.path, errors="replace").read().splitlines():
            m = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\.(\d+)", line)
            if m and pattern in line:
                found[line] = time.mktime(time.strptime(m[1], "%Y-%m-%d %H:%M:%S")) + float("0." + m[2])
        return sorted((t, line) for line, t in found.items())

    def wait(self, pattern, timeout):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.lines(pattern):
                return self.lines(pattern)[0][0]
            time.sleep(0.05)
        return None


# Logged by every build since 1.8.2 (.info or .default).
TARGETED_JUMP = "audio not flowing (state Paused, download open) - jump to our position"
AUDIO_STARTS = ("Push stream playback started", "Push stream resumed successfully", "CBass playback started")


def play_after_failed_reconnect(oracle, album_id, forget=False, pause=False):
    # Device log 2026-12-28 (bd 00xo): Play in the car on a paused stream. The
    # first reconnect attempt timed out, the second connected, and the app then
    # waited 26s for the paused stream to "refill" before it jumped.
    fresh_start(oracle, album_id, settle=10)
    with LiveLog() as log:
        oracle.player_rpc(["pause", "1"])
        time.sleep(3)
        p0 = oracle.status()
        app_signal("STOP")
        try:
            print("   … app frozen 40s", flush=True)
            time.sleep(40)
            if forget:
                forget_player(oracle)
                print("   … LMS forgot the player", flush=True)
            fault("/outage?secs=60&after=drop&scope=slim&new=refuse")
        finally:
            app_signal("CONT")
        press("play"); t_play = time.time()
        time.sleep(1.5)
        if pause:
            pause_during_the_recovery(oracle, log, t_play)
            return
        fault("/end")
        first = None
        while time.time() - t_play < 60:
            if connected(oracle):
                s = oracle.status()
                if s["mode"] == "play" and first is not None and s["time"] > first + 0.3:
                    break
                first = s["time"] if s["mode"] == "play" else None
            time.sleep(0.2)
        else:
            raise CheckFailed(f"nothing plays 60s after Play: {oracle.status()}")
        waited = time.time() - t_play
        print(f"   … Play to audio {waited:.1f}s", flush=True)
        # This run is the case: the first attempt failed, and the paused
        # stream's download was still open at the reconnect.
        time.sleep(1)
        if not log.lines("trigger networkRestored"):
            raise CheckFailed("not the case: the first reconnect attempt did not fail (app log)")
        if not log.lines(TARGETED_JUMP):
            raise CheckFailed("not the case: no jump over a paused stream with its download open (app log)")
        if waited > 12:
            raise CheckFailed(f"{waited:.1f}s from Play to audio, expected at most 12s")
        s = watch_monotonic(oracle, seconds=20)   # and no second jump
        jumps = [t for t, _ in log.lines("Performing playlist recovery") if t >= t_play - 1]
        print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s (paused at {p0['time']:.1f}s), "
              f"{len(jumps)} jump(s) in {time.time() - t_play:.0f}s")
        if s["index"] != p0["index"] or not p0["time"] - 2 <= s["time"] <= p0["time"] + (time.time() - t_play) + 2:
            raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected on from track {p0['index']} {p0['time']:.1f}s")
        if len(jumps) != 1:
            raise CheckFailed(f"{len(jumps)} recovery jumps, expected 1")


def pause_during_the_recovery(oracle, log, t_play):
    """Pause once the recovery has decided to jump, while its last question to
    LMS is out. Its answer is lost (/oneway), so the Pause always lands there."""
    fault("/oneway?secs=8")
    fault("/end")
    t_jump = log.wait(TARGETED_JUMP, timeout=12)
    if t_jump is None:
        raise CheckFailed("no recovery of the paused stream within 12s of the reconnect: nothing for Pause to stop")
    press("pause")
    t_pause = log.wait("Lock Screen command: pause", timeout=5)
    if t_pause is None:
        raise CheckFailed("the app did not get the Pause (app log)")
    t_end = time.time() + 40   # past the lost answer (10s), the retries (5s) and the watchdog (30s)
    while time.time() < t_end:
        s = oracle.status()
        if s["mode"] == "play":
            raise CheckFailed(f"LMS plays {time.time() - t_pause:.1f}s after Pause")
        time.sleep(0.3)
    audio = [line for pattern in AUDIO_STARTS for t, line in log.lines(pattern) if t >= t_play - 1]
    jumps = [line for t, line in log.lines("Performing playlist recovery") if t >= t_play - 1]
    print(f"   … Pause {t_pause - t_jump:.2f}s after the recovery decided to jump; "
          f"then LMS never in play for 40s, {len(jumps)} jump(s), {len(audio)} audio start(s)")
    if jumps:
        raise CheckFailed(f"the recovery jumped over the Pause: {jumps[0]}")
    if audio:
        raise CheckFailed(f"audio started after Play although Pause came first: {audio[0]}")
    assert_frozen(oracle, oracle.status())


def o49_play_after_failed_reconnect(oracle, album_id):
    play_after_failed_reconnect(oracle, album_id)


def o50_play_after_failed_reconnect_forgotten(oracle, album_id):
    play_after_failed_reconnect(oracle, album_id, forget=True)


def o51_pause_after_failed_reconnect(oracle, album_id):
    play_after_failed_reconnect(oracle, album_id, pause=True)


def o12_skip_then_slow_reconnect(oracle, album_id):
    # Device log 2026-10-19: offline skip A → B; when the network came back the
    # first SlimProto connect timed out, and the save on that disconnect asked
    # LMS (reachable again) for its track: A. The reconnect jumped to A.
    s0 = fresh_start(oracle, album_id, settle=25)
    fault("/kill?scope=http")
    fault("/outage?secs=120&after=drop")
    print("   … outage 120s (after=drop)", flush=True)
    t0 = time.time()
    time.sleep(40); press("next"); t_next = time.time()
    time.sleep(max(0, 120 - (time.time() - t0)))
    fault("/end")
    fault("/outage?secs=20&after=drop&scope=slim&new=refuse")
    print("   … web back, SlimProto refused 20s", flush=True)
    time.sleep(20)
    wait_back(oracle, timeout=45)
    time.sleep(4)
    s = watch_monotonic(oracle)
    played = time.time() - t_next
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; expected track {s0['index'] + 1} ~{played:.1f}s")
    if s["index"] != s0["index"] + 1 or abs(s["time"] - played) > 6:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {s0['index'] + 1} {played:.1f}±6s")


def o6_lifeboat_midtrack(oracle, album_id):
    lifeboat_continuous(oracle, album_id, 90, kbps=400)


def o7_lifeboat_tracks(oracle, album_id):
    lifeboat_continuous(oracle, album_id, 420)


# -- edge cases (review 2026-10-19) -------------------------------------------

def current_track_id(oracle):
    loop = oracle.player_rpc(["status", "-", 1, "tags:"]).get("playlist_loop", [])
    return str(loop[0]["id"]) if loop else None


def play_order_ids(oracle):
    return [str(t["id"]) for t in oracle.player_rpc(["status", 0, 99, "tags:"]).get("playlist_loop", [])]


def start_last_track(oracle, album_id, seconds_left, settle=12):
    """Album loaded, playing the LAST track with `seconds_left` to go (the
    copies' plan then holds only that track)."""
    smoke.load_album(oracle, album_id)
    oracle.wait_until_advancing(timeout=15)
    durations = oracle.playlist_durations()
    last = len(durations) - 1
    oracle.player_rpc(["playlist", "index", last])
    time.sleep(2)
    oracle.player_rpc(["time", str(max(1, durations[last] - seconds_left))])
    oracle.wait_until_advancing(timeout=15)
    time.sleep(settle)   # the plan (3s after the strm) and its download
    s0 = oracle.status()
    if s0["index"] != last:
        raise CheckFailed(f"not on the last track: {s0}")
    return s0, durations


def o13_end_of_playlist_offline(oracle, album_id):
    # The last copy ends during the outage (nothing follows). Afterwards LMS
    # must not be behind where the user stopped hearing it, and never on
    # another track than the last one (repeat off): end of the playlist.
    oracle.player_rpc(["playlist", "repeat", 0])
    s0, durations = start_last_track(oracle, album_id, 45)
    last = len(durations) - 1
    fault("/kill?scope=http")
    outage(150, "drop")
    deadline = time.time() + 45
    while time.time() < deadline and not connected(oracle):
        time.sleep(1)
    watch_for_replay(oracle, last, 12)
    s = oracle.status()
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s (last track {last}, {durations[last]:.0f}s)")
    if s["mode"] == "play":
        if s["index"] != last:
            raise CheckFailed(f"playing track {s['index']} after the playlist ended offline (expected {last} or stop)")
    elif s["mode"] != "stop":
        raise CheckFailed(f"mode {s['mode']} after the playlist ended offline")
    settle_after_playlist_end(oracle, last)


def watch_for_replay(oracle, last, seconds):
    """The last track was heard to its end offline: LMS may show it for a
    moment, but not play it. Watched all the time, because a replay from LMS's
    frozen time is over in half a minute. A jump forward is not playing."""
    prev, w_prev, played = oracle.status(), time.time(), 0
    deadline = w_prev + seconds
    while time.time() < deadline:
        time.sleep(1)
        s, w = oracle.status(), time.time()
        step = s["time"] - prev["time"]
        if s["mode"] == "play" and s["index"] == prev["index"] == last and 0 < step < w - w_prev + 1:
            played += step
        if played > 5:
            raise CheckFailed(f"replaying the last track, now at {s['time']:.1f}s: already heard to its end")
        prev, w_prev = s, w


def settle_after_playlist_end(oracle, last):
    """25s later LMS must have stopped (repeat off): a jump to the end of the
    last track is a "next track" to LMS, which wraps to track 0 and plays."""
    watch_for_replay(oracle, last, 25)
    s = oracle.status()
    print(f"   … 25s later: LMS {s['mode']} at track {s['index']} {s['time']:.1f}s")
    if s["mode"] == "play" and s["index"] != last:
        raise CheckFailed(f"LMS wrapped to track {s['index']} and is playing: the playlist had ended (repeat off)")
    if s["mode"] == "play":
        t = s["time"]
        time.sleep(3)
        if oracle.status()["time"] > t + 1:
            raise CheckFailed(f"LMS replaying the last track from {t:.1f}s after the playlist ended offline")
        # A jump to the END of the last track gets an STMd but never an STMu
        # (nothing plays), so LMS sits in "play" at the end for good.
        raise CheckFailed(f"LMS stuck in play at {t:.1f}s (end of the last track) instead of stop")


def o14_repeat_all_offline(oracle, album_id):
    # Repeat all: LMS would wrap to track 0, but no copy of it is ahead in
    # the plan. Once back, LMS must be playing from the start of the wrap
    # (track 0), not replaying the heard end of the last track.
    oracle.player_rpc(["playlist", "repeat", 2])
    try:
        s0, durations = start_last_track(oracle, album_id, 45)
        last = len(durations) - 1
        fault("/kill?scope=http")
        outage(150, "drop")
        wait_back(oracle, timeout=45)
        watch_for_replay(oracle, last, 8)
        s = watch_monotonic(oracle, 6)
        print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s (last track {last})")
        if s["mode"] != "play":
            raise CheckFailed(f"mode {s['mode']}, expected play (repeat all)")
        if s["index"] not in (0, last):
            raise CheckFailed(f"on track {s['index']}, expected the wrap (0) or the end of {last}")
    finally:
        oracle.player_rpc(["playlist", "repeat", 0])


def o15_shuffle_offline(oracle, album_id):
    # Shuffled queue: offline Next-track must follow LMS's play order (the
    # plan uses `playlist index`), and the reconnect must land on that track.
    oracle.player_rpc(["playlist", "shuffle", 1])
    try:
        s0 = fresh_start(oracle, album_id, settle=25)
        ids = play_order_ids(oracle)
        durations = oracle.playlist_durations()
        w0 = time.time()
        fault("/kill?scope=http")
        outage(240, "drop")
        wait_back(oracle, timeout=45)
        time.sleep(6)
        s = watch_monotonic(oracle)
        idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
        got = current_track_id(oracle)
        print(f"   … LMS at track {s['index']} (id {got}) {s['time']:.1f}s; continuous: track {idx} (id {ids[idx]}) {t:.1f}s")
        if s["index"] != idx or got != ids[idx] or abs(s["time"] - t) > 6:
            raise CheckFailed(f"LMS at track {s['index']} id {got} {s['time']:.1f}s, expected track {idx} id {ids[idx]} {t:.1f}±6s")
    finally:
        oracle.player_rpc(["playlist", "shuffle", 0])


def o42_shuffle_forgotten(oracle, album_id):
    # Shuffle on and more than 300s offline: LMS forgets the player and loads
    # its queue again in a NEW shuffle order (the song it last played goes to
    # index 0). The index we played offline is another song there, so the
    # reconnect must find our song by id (device log 2026-12-06, bd 2bmd).
    # From there LMS plays on in its new order.
    oracle.player_rpc(["playlist", "shuffle", 1])
    try:
        s0 = fresh_start(oracle, album_id, settle=25)
        ids = play_order_ids(oracle)
        durations = oracle.playlist_durations()
        w0 = time.time()
        fault("/kill?scope=http")
        outage(330, "drop")
        # The song the copies play when we are back, in the old order (a song
        # may end while we reconnect).
        wait_back(oracle, timeout=45)
        w_back = time.time()
        idx, t = expected_position(durations, s0["index"], s0["time"], w_back - w0)
        played = ids[idx]
        time.sleep(8)
        s = watch_monotonic(oracle)
        new_ids = play_order_ids(oracle)
        if played not in new_ids:
            raise CheckFailed(f"id {played} is not in LMS's queue after the outage")
        new_idx, new_t = expected_position(oracle.playlist_durations(), new_ids.index(played), t, time.time() - w_back)
        got = current_track_id(oracle)
        print(f"   … offline we reached id {played} (old index {idx}) at {t:.1f}s; LMS has it at index {new_ids.index(played)} "
              f"(queue order changed: {new_ids != ids})")
        print(f"   … LMS at track {s['index']} (id {got}) {s['time']:.1f}s; expected track {new_idx} (id {new_ids[new_idx]}) {new_t:.1f}s")
        if s["index"] != new_idx or got != new_ids[new_idx] or abs(s["time"] - new_t) > 6:
            raise CheckFailed(f"LMS at track {s['index']} id {got} {s['time']:.1f}s, expected track {new_idx} "
                              f"id {new_ids[new_idx]} {new_t:.1f}±6s")
    finally:
        oracle.player_rpc(["playlist", "shuffle", 0])


def o43_track_end_notice_lost(oracle, album_id):
    # A one-way link at the end of a song: LMS's frames still arrive, nothing
    # we write gets there. The STMd (sent ~30s before the track ends, when the
    # decode is done) is lost, and the frames that keep arriving make it look
    # delivered, so it is not sent again. LMS closes the silent player, we
    # reconnect, the buffer drains, and the STMu finds an LMS with no next
    # track: BUFFERING, "play", time frozen. Device log 2026-12-06 20:13:54, bd v4bu.
    oracle.player_rpc(["playlist", "shuffle", 0])
    oracle.player_rpc(["playlist", "repeat", 0])
    s0 = fresh_start(oracle, album_id, settle=25)
    durations = oracle.playlist_durations()
    end = durations[s0["index"]]
    oracle.player_rpc(["time", f"{end - 50:.1f}"])   # a short rest of the song, as after the device's jump
    t_seek = time.time()
    time.sleep(3)
    deadline = time.time() + 45   # 15s of playback, with room for the seek's buffering
    while oracle.status()["time"] < end - 35:
        if time.time() > deadline:
            raise CheckFailed(f"playback did not reach {end - 35:.0f}s within 45s of the seek: {oracle.status()}")
        time.sleep(0.5)
    left = end - oracle.status()["time"]
    print(f"   … SlimProto uplink dead {left:.1f}s before the end of track {s0['index']} ({end:.0f}s)", flush=True)
    fault("/uplink?secs=60")
    time.sleep(left + 14)   # LMS closes us, reconnect, drain, and time for LMS (or us) to move on
    a = oracle.status()
    time.sleep(3)
    b = oracle.status()
    nudged = app_log_count("LMS never heard that track", since=t_seek)
    print(f"   … LMS {b['mode']} at track {b['index']} {a['time']:.1f}s → {b['time']:.1f}s "
          f"(app log 'LMS never heard that track': {nudged})")
    if b["mode"] != "play" or b["index"] != s0["index"] + 1 or b["time"] <= a["time"] + 1:
        raise CheckFailed(f"LMS {b['mode']} at track {b['index']} {a['time']:.1f}s → {b['time']:.1f}s after track "
                          f"{s0['index']} ended: expected track {s0['index'] + 1} playing")


def seek_then_cut(oracle, album_id, gap):
    # A seek `gap` seconds before the download dies: the copy's switch point
    # is an estimate (the app learns the seek from a 3s server-time poll) plus
    # an audio match in an 8s window.
    # Unshaped while the copies download (the cap would slow them too: a copy
    # still downloading at the cut can't take over). The seek starts a new
    # stream, which is what the cap has to keep short.
    s0 = fresh_start(oracle, album_id, settle=25)
    durations = oracle.playlist_durations()
    target = s0["time"] + 60
    if target > durations[s0["index"]] - 60:
        raise CheckFailed(f"opening track too short for a +60s seek ({durations[s0['index']]:.0f}s)")
    fault("/shape?kbps=400")
    try:
        oracle.player_rpc(["time", f"{target:.1f}"])
        w0 = time.time()
        time.sleep(gap)
        fault("/kill?scope=http")
    finally:
        fault("/shape?kbps=0")
    outage(90, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], target, time.time() - w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous from the seek: track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s "
                          "(the copy did not take over at the seeked position)")


def o16_seek_1s_before_cut(oracle, album_id):
    seek_then_cut(oracle, album_id, 1.0)


def o17_seek_6s_before_cut(oracle, album_id):
    seek_then_cut(oracle, album_id, 6.0)


def o18_flap_during_jump(oracle, album_id):
    # The network comes back, and drops again ~2s later, while the reconnect
    # is moving LMS to us. The second return must still land at our place.
    s0 = fresh_start(oracle, album_id, settle=25)
    w0 = time.time()
    durations = oracle.playlist_durations()
    fault("/kill?scope=http")
    outage(120, "drop")
    time.sleep(2.0)
    outage(25, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s")


def o19_queue_edited_offline(oracle, album_id):
    # Another controller inserts songs after the current track during the
    # outage. Offline we play the OLD next track from its copy; back online
    # LMS must be on that same song (found by id) at the time played there.
    s0 = fresh_start(oracle, album_id, settle=25)
    ids = play_order_ids(oracle)
    durations = oracle.playlist_durations()
    w0 = time.time()
    other = next(a for a in [a["id"] for a in oracle.rpc(["albums", 0, 50]).get("albums_loop", [])] if a != album_id)
    fault("/kill?scope=http")
    fault("/outage?secs=240&after=drop")
    print("   … outage 240s (after=drop)", flush=True)
    time.sleep(10)
    oracle.player_rpc(["playlistcontrol", "cmd:insert", f"album_id:{other}"])
    new_ids = play_order_ids(oracle)
    print(f"   … inserted album {other} after the current track ({len(ids)} → {len(new_ids)} tracks)")
    time.sleep(230)
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    want = ids[idx]
    got = current_track_id(oracle)
    print(f"   … LMS on id {got} at track {s['index']} {s['time']:.1f}s; played offline: id {want} "
          f"(now at index {new_ids.index(want) if want in new_ids else '?'}) {t:.1f}s")
    if got != want or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS on id {got} {s['time']:.1f}s, expected id {want} {t:.1f}±8s")


RADIO_URLS = "https://kexp.streamguys1.com/kexp160.aac https://kexp.streamguys1.com/kexp64.aac"


def forget_player(oracle):
    """What LMS's 300s timer does (Slimproto.pm); ignored while it counts as connected."""
    deadline = time.time() + 60
    while connected(oracle):
        if time.time() > deadline:
            raise CheckFailed("LMS still counts the player as connected 60s into the outage")
        time.sleep(1)
    oracle.player_rpc(["client", "forget"])
    if any(p.get("playerid") == oracle.player_id for p in oracle.rpc(["serverstatus", 0, 99]).get("players_loop", [])):
        raise CheckFailed("LMS did not forget the player")


def pause_offline(oracle, album_id):
    """Playing copies in a 330s outage, Pause after 20s. Where that was
    (track, its id, time) and when the outage began."""
    s0, w0 = fresh_start(oracle, album_id, settle=25), time.time()
    durations, ids = oracle.playlist_durations(), play_order_ids(oracle)
    fault("/kill?scope=http")
    fault("/outage?secs=330&after=drop")
    print("   … outage 330s (after=drop)", flush=True)
    t0 = time.time()
    time.sleep(20); press("pause")
    idx, at = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    return idx, ids[idx], at, t0


def wait_connected(oracle, timeout=45):
    deadline = time.time() + timeout
    while not connected(oracle):
        if time.time() > deadline:
            raise CheckFailed(f"player not back {timeout}s after the outage")
        time.sleep(0.2)


def check_paused_place(oracle, idx, track_id, at, play=lambda oracle: press("play")):
    """LMS is silent on the paused song, and Play goes on where Pause was pressed."""
    back = time.time() - 2
    wait_connected(oracle)
    time.sleep(12)
    s, got = oracle.status(), current_track_id(oracle)
    print(f"   … LMS {s['mode']} at track {s['index']} (id {got}); Pause was pressed at track {idx} (id {track_id}) {at:.1f}s")
    if s["mode"] != "stop":   # "pause": another recovery ran on top of the stop
        raise CheckFailed(f"LMS mode {s['mode']} after a pause made offline and LMS forgetting the player, expected stop")
    if got != track_id:
        raise CheckFailed(f"LMS on id {got}, expected the paused song: id {track_id}")
    if not app_log_count("the paused place waits for Play", since=back):
        raise CheckFailed("the app did not keep the paused place (app log)")
    if stream_requests(back):
        raise CheckFailed("the app opened a stream before Play (proxy)")
    pressed = time.time()
    play(oracle)
    oracle.wait_until_advancing(timeout=20)
    s, got, waited = oracle.status(), current_track_id(oracle), time.time() - pressed
    print(f"   … Play: LMS {s['mode']} on id {got} {s['time']:.1f}s after {waited:.1f}s")
    if got != track_id or not at - 5 <= s["time"] <= at + waited + 5:
        raise CheckFailed(f"Play went to id {got} {s['time']:.1f}s, expected id {track_id} at {at:.1f}s (+{waited:.1f}s, ±5s)")
    oracle.assert_time_advancing(window=4.0)


def o20_paused_offline_forgotten(oracle, album_id):
    # Offline Pause, then LMS forgets the player (> 300s). Back: LMS must be
    # silent on the paused song, and Play goes on where Pause was pressed.
    idx, track_id, at, t0 = pause_offline(oracle, album_id)
    time.sleep(max(0, 330 - (time.time() - t0)))
    check_paused_place(oracle, idx, track_id, at)


def o44_paused_offline_forgotten_short(oracle, album_id):
    idx, track_id, at, _ = pause_offline(oracle, album_id)
    forget_player(oracle)
    fault("/end")
    check_paused_place(oracle, idx, track_id, at)


def o47_paused_offline_forgotten_play_elsewhere(oracle, album_id):
    # As O44, but Play comes from another controller: what Material sends.
    idx, track_id, at, _ = pause_offline(oracle, album_id)
    forget_player(oracle)
    fault("/end")
    check_paused_place(oracle, idx, track_id, at, play=lambda o: o.player_rpc(["play"]))


def o45_paused_offline_forgotten_flap(oracle, album_id):
    idx, track_id, at, _ = pause_offline(oracle, album_id)
    forget_player(oracle)
    fault("/end")
    for _ in range(2):
        wait_connected(oracle)
        fault("/outage?secs=2&after=drop")
        print("   … back, and dropped again for 2s", flush=True)
        deadline = time.time() + 45
        while connected(oracle):   # LMS notices the reset
            if time.time() > deadline:
                raise CheckFailed("LMS never noticed the 2s drop")
            time.sleep(0.2)
    check_paused_place(oracle, idx, track_id, at)


def o46_paused_offline_forgotten_next(oracle, album_id):
    idx, track_id, _, _ = pause_offline(oracle, album_id)
    forget_player(oracle)
    fault("/shape?kbps=32")
    try:
        fault("/end")
        wait_connected(oracle)
        time.sleep(0.3)   # LMS's restart (its strm follows the HELO at once) is loading
        oracle.player_rpc(["playlist", "index", "+1"])
        picked = current_track_id(oracle)
        print(f"   … Next while LMS's restart loads: id {picked} (paused on id {track_id})", flush=True)
        time.sleep(1)
    finally:
        fault("/shape?kbps=0")
    oracle.wait_until_advancing(timeout=20)
    time.sleep(10)   # past the restore's 5s wait
    s, got = oracle.status(), current_track_id(oracle)
    print(f"   … LMS {s['mode']} on id {got} {s['time']:.1f}s")
    if s["mode"] != "play" or got != picked:
        raise CheckFailed(f"LMS {s['mode']} on id {got}, expected the picked song (id {picked}) to play")
    oracle.assert_time_advancing(window=4.0)


def o48_paused_radio_on_open(oracle, album_id):
    # Live radio, paused; LMS forgets the suspended app; the app is opened.
    # Until 1.8.3 (6) it loaded the station again, muted and at a time offset
    # that breaks the stream, and LMS went on to the next station, audibly.
    stations = os.environ.get("LYRPLAY_RADIO_URLS", RADIO_URLS).split()
    oracle.player_rpc(["playlist", "clear"])
    for url in stations:
        oracle.player_rpc(["playlist", "add", url])
    oracle.player_rpc(["playlist", "index", 0])
    oracle.wait_until_advancing(timeout=25)
    time.sleep(10)   # the app's status poll sees that it is live

    def open_app():
        oracle.player_rpc(["pause", "1"])
        time.sleep(3)
        run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
        time.sleep(2)
        app_signal("STOP")
        try:
            forget_player(oracle)
        finally:
            app_signal("CONT")
        since = time.time()
        smoke.launch_app()
        wait_connected(oracle)
        while time.time() - since < 25:   # the old failure took 10-20s
            s = oracle.player_rpc(["status", "-", 1])
            if s["mode"] == "play":
                raise CheckFailed(f"LMS plays {time.time() - since:.0f}s after the app was opened on paused radio")
            time.sleep(0.5)
        if s["mode"] != "stop" or int(s.get("playlist_cur_index", -1)) != 0:
            raise CheckFailed(f"LMS {s['mode']} on station {s.get('playlist_cur_index')}, expected stop on station 0")
        if stream_requests(since):
            raise CheckFailed("the app opened a stream before Play (proxy)")

    for name, play in (("lock screen", lambda: press("play")), ("Material", lambda: oracle.player_rpc(["play"]))):
        open_app()
        pressed = time.time()
        play()
        oracle.wait_until_advancing(timeout=20)
        s = oracle.player_rpc(["status", "-", 1, "tags:u"])
        now = s["playlist_loop"][0].get("url")
        print(f"   … silent for 25s; Play ({name}): {now} after {time.time() - pressed:.1f}s")
        if int(s["playlist_cur_index"]) != 0 or now != stations[0]:
            raise CheckFailed(f"Play started station {s['playlist_cur_index']} ({now}), expected 0 ({stations[0]})")
        oracle.assert_time_advancing(window=8.0)
        opened = stream_requests(pressed)
        if len(opened) != 1:
            raise CheckFailed(f"{len(opened)} streams after Play, expected 1: {[r['request'] for r in opened]}")


def o21_copies_ran_out_forgotten(oracle, album_id):
    # The last copy ends offline and LMS forgets us (> 300s): as O13, but LMS
    # restarts a forgotten player at its own saved position.
    oracle.player_rpc(["playlist", "repeat", 0])
    s0, durations = start_last_track(oracle, album_id, 45)
    last = len(durations) - 1
    fault("/kill?scope=http")
    outage(330, "drop")
    deadline = time.time() + 45
    while time.time() < deadline and not connected(oracle):
        time.sleep(1)
    watch_for_replay(oracle, last, 15)
    s = oracle.status()
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s (last track {last}, {durations[last]:.0f}s)")
    if s["mode"] == "play":
        if s["index"] != last:
            raise CheckFailed(f"playing track {s['index']} after the playlist ended offline (expected {last} or stop)")
    elif s["mode"] != "stop":
        raise CheckFailed(f"mode {s['mode']} after the playlist ended offline")
    settle_after_playlist_end(oracle, last)


def o22_missing_copy_in_plan(oracle, album_id):
    # The next track's copy is missing (failed download): offline playback
    # must stop at that boundary, and LMS must not come back behind or on an
    # unrelated track.
    s0 = fresh_start(oracle, album_id, settle=25)
    ids = play_order_ids(oracle)
    durations = oracle.playlist_durations()
    nxt = s0["index"] + 1
    # <id>.audio for an original copy, <id>.<variant>.audio for a transcode
    copies = glob.glob(os.path.join(lifeboat_dir(), f"{ids[nxt]}.*audio"))
    if not copies:
        raise CheckFailed(f"no copy of the next track (id {ids[nxt]}) to remove in {lifeboat_dir()}")
    victim = copies[0]
    os.remove(victim)
    print(f"   … removed the copy of track {nxt} (id {ids[nxt]})", flush=True)
    w0 = time.time()
    fault("/kill?scope=http")
    outage(durations[s0["index"]] - s0["time"] + 60, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(8)
    s = watch_monotonic(oracle, 6)
    got = current_track_id(oracle)
    print(f"   … LMS {s['mode']} at track {s['index']} (id {got}) {s['time']:.1f}s; wall clock would be "
          f"track {expected_position(durations, s0['index'], s0['time'], time.time() - w0)}")
    if s["index"] not in (s0["index"], nxt):
        raise CheckFailed(f"LMS on track {s['index']}, expected the end of {s0['index']} or the start of {nxt}")
    if s["index"] == s0["index"] and s["time"] < durations[s0["index"]] - 20:
        raise CheckFailed(f"replaying track {s0['index']} from {s['time']:.1f}s: already heard")
    if s["index"] == nxt and s["time"] > 60:
        raise CheckFailed(f"track {nxt} at {s['time']:.1f}s: skipped ahead past audio that never played")


def o26_failed_match_restarts_copy(oracle, album_id):
    # The cut track's copy holds the wrong audio (here: another track's copy
    # written over it), so the sample-exact splice can't match. The copy must
    # then restart near the cut, not be skipped: LMS comes back on the SAME
    # track at the wall-clock position (bd vsgg; tester: "it just skipped a track").
    # Unshaped while the copies download (an earlier scenario may have
    # evicted them). A seek then starts a new stream - a song with a complete
    # copy only plays from the copy when it starts from the beginning (bd
    # 5syr) - and the cap keeps that stream short: at LAN speed the rest of
    # the track would land in the socket buffers while the copy is swapped,
    # and there would be nothing left to cut.
    s0 = fresh_start(oracle, album_id, settle=8)
    durations = oracle.playlist_durations()
    cur = s0["index"]
    ids = wait_for_copies(oracle, list(range(cur, min(cur + 4, len(durations)))))
    target = s0["time"] + 20
    if target > durations[cur] - 120:
        raise CheckFailed(f"opening track too short for the seek and the outage ({durations[cur]:.0f}s)")
    mine = glob.glob(os.path.join(lifeboat_dir(), f"{ids[cur]}.*audio"))
    donors = [(durations[i], glob.glob(os.path.join(lifeboat_dir(), f"{ids[i]}.*audio")))
              for i in range(len(ids)) if i != cur]
    donors = [(d, files[0]) for d, files in donors if files]
    if not mine or not donors:
        raise CheckFailed(f"copies missing in {lifeboat_dir()}: own {mine}, donors {donors}")
    donor_len, donor = max(donors)   # the longest other copy: it must outlast the outage
    if donor_len < target + 120:
        raise CheckFailed(f"longest other copy ({donor_len:.0f}s) too short to play through the outage")
    with open(mine[0], "rb") as f:
        original = f.read()
    fault("/shape?kbps=400")
    try:
        oracle.player_rpc(["time", f"{target:.1f}"])
        time.sleep(10)   # the capped stream is under way, most of the song still to come
        shutil.copyfile(donor, mine[0])
        print(f"   … copy of track {cur} (id {ids[cur]}) replaced by {os.path.basename(donor)} ({donor_len:.0f}s)",
              flush=True)
        s1 = oracle.status()
        w0 = time.time()
        fault("/kill?scope=http")
    finally:
        fault("/shape?kbps=0")
    try:
        outage(60, "drop")
        wait_back(oracle, timeout=45)
        time.sleep(6)
        s = watch_monotonic(oracle)
        idx, t = expected_position(durations, cur, s1["time"], time.time() - w0)
        restarts = app_log_count("Restarting the copy of track", since=w0)
        print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s; "
              f"restarts logged: {restarts}")
        if restarts < 1:
            raise CheckFailed("the copy was not restarted after the failed match")
        if s["index"] != idx or abs(s["time"] - t) > 10:
            raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±10s "
                              "(the rest of the track was skipped or replayed)")
    finally:
        # The next scenarios play this copy too, and it has another length.
        with open(mine[0] + ".new", "wb") as f:
            f.write(original)
        os.replace(mine[0] + ".new", mine[0])


def o27_jump_lost_then_lands_late(oracle, album_id):
    # Device log 2026-10-21 15:52 (airplane mode, an offline Next, cellular
    # back): SlimProto reconnected but web requests got no reply for 15s. The
    # reconnect's jump timed out, its retry re-sent the stale target while the
    # copy played on, and the first jump still reached LMS later: the copy was
    # flushed and the song restarted twice. Now the retry targets the copy
    # where it is, and every strm for a jump of ours hands back: no stream,
    # nothing replayed. (A copy that was already playing online needs no jump
    # after a drop — P2 — so the offline Next makes LMS need one.)
    s0 = fresh_start(oracle, album_id, settle=25)
    fault("/kill?scope=http")
    fault("/outage?secs=60&after=drop")
    print("   … outage 60s (after=drop)", flush=True)
    t0 = time.time()
    time.sleep(20); press("next"); t_next = time.time()
    time.sleep(max(0, 60 - (time.time() - t0)))
    fault("/end")
    t_back = time.time()
    # New web connections hang 32s (SlimProto is back at once); what the app
    # sent meanwhile reaches LMS when the hold ends, like TCP resending a
    # request the app has given up on. The lookup and the jump time out (5s
    # each), the retry's probe too, so the retry's jump (re-targeted to the
    # copy) is out before the hold ends: the first jump and the retry's then
    # land together, and each strm must hand back.
    fault("/outage?secs=32&after=resume&scope=http&new=hold")
    print("   … SlimProto back, web requests held 32s and delivered late", flush=True)
    time.sleep(44)
    wait_back(oracle, timeout=30)
    s = watch_monotonic(oracle, seconds=10)
    played = time.time() - t_next
    handbacks = app_log_count("📼 Handback", since=t_back)
    streams = stream_requests(t_back)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; expected track {s0['index'] + 1} ~{played:.1f}s; "
          f"handbacks: {handbacks}, streams after the outage: {len(streams)}")
    if s["index"] != s0["index"] + 1 or abs(s["time"] - played) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {s0['index'] + 1} {played:.1f}±8s "
                          "(a jump restarted the song behind the copy)")
    if handbacks < 1:
        raise CheckFailed("no handback after the reconnect jumps")
    if streams:
        raise CheckFailed(f"a stream was opened after the outage (the copy was flushed): {streams}")


def o28_material_link_stranded(oracle, album_id):
    # Device log 2026-10-21 21:35 (build 17): after airplane mode, SlimProto
    # reconnected on cellular and Wi-Fi took over two seconds later. Material's
    # reconnect went out in between and the handover orphaned it (in flight,
    # never answered), so Material kept its red icon until that request's own
    # 70s timeout while the song had long moved on; Material's own reconnect
    # cannot cut an in-flight request. The proxy strands Material's next cometd
    # request the same way: /kill cuts every connection (SlimProto reconnects
    # at once), Material retries at once into the strand. The app must restart
    # Material's link within seconds of its own reconnect (bd toz7); without
    # that, Material comes back only after 70s.
    fresh_start(oracle, album_id, settle=15)
    if app_log_count("Material: connected", minutes=10) < 1:
        raise CheckFailed("Material never reported its link before the cut (nativeConnectionStatus missing?)")
    fault("/strand?path=/cometd&count=1")
    t_cut = time.time()
    fault("/kill")
    print("   … every connection cut; Material's reconnect request stranded", flush=True)
    wait_back(oracle, timeout=30)
    deadline = t_cut + 25
    while time.time() < deadline and app_log_count("Material: connected", since=t_cut) < 1:
        time.sleep(1)
    took = time.time() - t_cut
    back = app_log_count("Material: connected", since=t_cut)
    lost = app_log_count("Material: lost", since=t_cut)
    restarts = app_log_count("Material link restarted", since=t_cut)
    stranded = fault("/status").count('"stranded": true')
    print(f"   … Material reported lost: {lost}, back: {back} ({took:.0f}s after the cut); "
          f"link restarts: {restarts}; stranded requests at the proxy: {stranded}", flush=True)
    if stranded < 1:
        raise CheckFailed("the proxy stranded nothing: Material's reconnect did not go out as expected")
    if back < 1:
        raise CheckFailed(f"Material did not report its link back within 25s of the cut (restarts: {restarts})")
    if restarts < 1:
        raise CheckFailed("Material came back without the app's link restart (the scenario did not strand its reconnect)")
    t_back = time.time()
    time.sleep(15)
    if app_log_count("Material: lost", since=t_back):
        raise CheckFailed("Material lost its link again after the restart")
    watch_monotonic(oracle, seconds=8)


def output_volume_log():
    """A live log of the push stream's output volume (debug builds): the
    simulator doesn't keep these lines."""
    out = tempfile.NamedTemporaryFile()
    proc = subprocess.Popen(["xcrun", "simctl", "spawn", SIM_NAME, "log", "stream", "--level", "debug", "--style", "compact",
                             "--predicate", 'subsystem == "com.lmsstream" AND category == "AudioStreamDecoder" '
                                            'AND eventMessage CONTAINS "olume"'], stdout=out, stderr=subprocess.DEVNULL)
    return proc, out


def last_output_volume(out):
    with open(out.name, encoding="utf-8", errors="replace") as log:
        found = re.findall(r"(?:Volume set:|volume restored to|volume to new stream:|output volume =) ([\d.]+)", log.read())
    return float(found[-1]) if found else None


def paused_then_weak_link(oracle, album_id, new, reopen=False):
    proc, volumes = output_volume_log()
    try:
        play_after_pause_on_weak_link(oracle, album_id, new, reopen, volumes)
    finally:
        proc.terminate()
        proc.wait()
        volumes.close()


def play_after_pause_on_weak_link(oracle, album_id, new, reopen, volumes):
    # bd kpu0 (forum 2026-10-29): paused while still online (LMS knows the
    # pause), then the Wi-Fi goes and the cellular link is too weak to reach
    # the server, but iOS still reports a network. Play (lock screen /
    # CarPlay) must play the saved copies, and LMS must land there once back.
    s0 = fresh_start(oracle, album_id, settle=10)
    durations = oracle.playlist_durations()
    wait_for_copies(oracle, [s0["index"], s0["index"] + 1])
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    s_p = oracle.status()
    fault(f"/outage?secs=150&after=drop&new={new}")
    fault("/kill")   # the Wi-Fi is gone: its connections with it
    print(f"   … paused at track {s_p['index']} {s_p['time']:.1f}s; outage 150s (new connections {new})", flush=True)
    t0 = time.time()
    if reopen:
        # The user opens LyrPlay first: its app-open recovery runs on the weak
        # link, and the banner should offer the saved music (review finding 4).
        run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
        time.sleep(20)
        run(["xcrun", "simctl", "launch", SIM_NAME, BUNDLE_ID])
        print("   … LyrPlay in the background 20s, then in front", flush=True)
        time.sleep(12)
        shot = os.path.join(shot_dir(), "o31-weak-link-opened.png")
        run(["xcrun", "simctl", "io", SIM_NAME, "screenshot", shot])
        print(f"   … screenshot {shot}", flush=True)
    else:
        time.sleep(20)
    press("play"); t_play = time.time()
    time.sleep(max(0, 140 - (time.time() - t0)))
    volume = last_output_volume(volumes)   # still offline: the server's next volume counts again
    print(f"   … output volume while the saved music plays: {volume}", flush=True)
    time.sleep(max(0, 150 - (time.time() - t0)))
    deadline = time.time() + 60
    while time.time() < deadline and not connected(oracle):
        time.sleep(1)
    time.sleep(10)
    s = oracle.status()
    idx, t = expected_position(durations, s_p["index"], s_p["time"], time.time() - t_play)
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s; saved music would be at track {idx} {t:.1f}s")
    # The copies start 6-12s after the press (the app first waits for the
    # server: a connect that stays silent, or 12s with none), so LMS may be up
    # to that much behind the press-based estimate, never ahead of it.
    if s["mode"] != "play" or s["index"] != idx or not (t - 16 <= s["time"] <= t + 4):
        raise CheckFailed(f"LMS {s['mode']} at track {s['index']} {s['time']:.1f}s, expected play at track {idx} {t - 16:.1f}-{t + 4:.1f}s")
    if not volume:
        raise CheckFailed(f"the saved music played at output volume {volume} (LMS's pause fade left it at 0)")


def o29_paused_then_weak_link(oracle, album_id):
    paused_then_weak_link(oracle, album_id, "hold")


def o30_paused_then_no_route(oracle, album_id):
    paused_then_weak_link(oracle, album_id, "refuse")


def o31_paused_weak_link_app_opened(oracle, album_id):
    paused_then_weak_link(oracle, album_id, "hold", reopen=True)


def o23_background_foreground_offline(oracle, album_id):
    # Playing copies offline, the app goes to the background (another app in
    # front) and comes back: the foreground recovery must not disturb the
    # offline playback, and the reconnect must still land where we are.
    s0 = fresh_start(oracle, album_id, settle=25)
    w0 = time.time()
    durations = oracle.playlist_durations()
    fault("/kill?scope=http")
    fault("/outage?secs=150&after=drop")
    print("   … outage 150s (after=drop)", flush=True)
    time.sleep(40)
    run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
    print("   … Settings app in front (LyrPlay in the background)", flush=True)
    time.sleep(30)
    run(["xcrun", "simctl", "launch", SIM_NAME, BUNDLE_ID])
    print("   … LyrPlay in front again", flush=True)
    time.sleep(5)
    shot = os.path.join(shot_dir(), "o23-offline-player.png")
    run(["xcrun", "simctl", "io", SIM_NAME, "screenshot", shot])
    print(f"   … screenshot {shot}", flush=True)
    time.sleep(max(0, 150 - (time.time() - w0)))
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s")
    if s["index"] != idx or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s")


def data_container():
    return run(["xcrun", "simctl", "get_app_container", SIM_NAME, BUNDLE_ID, "data"], check=True).stdout.strip()


def seed_pref(key, kind, value):
    plist = os.path.join(data_container(), "Library", "Preferences", BUNDLE_ID)
    run(["xcrun", "simctl", "spawn", SIM_NAME, "defaults", "write", plist, key, kind, str(value)], check=True)


def app_log_count(pattern, minutes=5, since=None):
    """Persisted app log lines (.default/.error level: the simulator does not
    keep .info) matching `pattern`, from `since` (epoch) or the last `minutes`."""
    window = (["--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))] if since
              else ["--last", f"{minutes}m"])
    r = run(["xcrun", "simctl", "spawn", SIM_NAME, "log", "show", *window, "--info",
             "--predicate", 'subsystem == "com.lmsstream"'], timeout=120)
    return sum(1 for line in r.stdout.splitlines() if pattern in line)


def o24_backup_server_offline(oracle, album_id):
    # A backup server is configured (unreachable here, like a second LMS at
    # home when the car is in a dead spot). The reconnect attempts alternate
    # primary/backup every 2 failures; the copies belong to the primary.
    # Playback must still land where we are, and the offline UI (banner /
    # player) should not flicker with the active server: screenshots saved.
    seed_pref("BackupServerHost", "-string", "192.168.1.250")
    seed_pref("BackupServerWebPort", "-int", 9000)
    seed_pref("BackupServerSlimProtoPort", "-int", 3483)
    seed_pref("IsBackupServerEnabled", "-bool", "YES")
    try:
        relaunch_app()
        oracle.discover(smoke.PLAYER_NAME, timeout=40)
        s0 = fresh_start(oracle, album_id, settle=25)
        w0 = time.time()
        durations = oracle.playlist_durations()
        fault("/kill?scope=http")
        fault("/outage?secs=150&after=drop")
        print("   … outage 150s (after=drop)", flush=True)
        shots = shot_dir()
        for i, at in enumerate((25, 45, 65, 85, 105, 125)):
            time.sleep(max(0, at - (time.time() - w0)))
            path = os.path.join(shots, f"o24-offline-{i}.png")
            run(["xcrun", "simctl", "io", SIM_NAME, "screenshot", path])
        time.sleep(max(0, 150 - (time.time() - w0)))
        wait_back(oracle, timeout=60)
        time.sleep(6)
        s = watch_monotonic(oracle)
        idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
        switches = app_log_count("switching to backup", 5)
        print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s; "
              f"{switches} switch(es) to the backup during the outage; screenshots in {shots}")
        if s["index"] != idx or abs(s["time"] - t) > 8:
            raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±8s")
    finally:
        seed_pref("IsBackupServerEnabled", "-bool", "NO")
        relaunch_app()


# -- playing saved copies online (bd 5syr) ------------------------------------

def copy_line(index, how):
    """The app's .default line for a song played from its saved copy (how: "next song" / "from the start")."""
    return f"Playing the saved copy of track {index} instead of the stream ({how})"


def stream_requests(since):
    """Audio streams the app opened through the proxy since `since` (local
    epoch); the proxy's clock may differ from ours."""
    offset = json.loads(fault("/requests?since=9e12"))["now"] - time.time()
    reply = json.loads(fault(f"/requests?since={since + offset}"))
    return [r for r in reply["requests"] if r["request"].startswith("GET /stream")]


def download_requests(since):
    """Copy downloads the app started through the proxy since `since`."""
    offset = json.loads(fault("/requests?since=9e12"))["now"] - time.time()
    reply = json.loads(fault(f"/requests?since={since + offset}"))
    return [r for r in reply["requests"] if r["request"].startswith("GET /music/")]


def lifeboat_root():
    return os.path.join(data_container(), "Library", "Caches", "Lifeboat")


_server_uuid = None


def lifeboat_dir():
    """The folder of the LMS under test in the app's cache: one per server,
    named by the server's uuid (bd 92bz.3). Downloads in flight are staged in
    `staging` next to it."""
    global _server_uuid
    if _server_uuid is None:
        _server_uuid = str(smoke.Oracle(smoke.LMS_HOST, smoke.LMS_PORT).rpc(["serverstatus", 0, 0])["uuid"])
    return os.path.join(lifeboat_root(), _server_uuid)


def app_plan():
    """{play-order index: track id} of the app's plan (Lifeboat/<server uuid>/plan.json, saved on every re-plan)."""
    try:
        with open(os.path.join(lifeboat_dir(), "plan.json")) as f:
            return {int(t["index"]): str(t["id"]) for t in json.load(f).get("tracks", [])}
    except (OSError, ValueError, KeyError, TypeError):
        return {}


def wait_for_plan(oracle, indexes, timeout=30):
    """The app's plan holds LMS's queue at these indexes. The app plans again
    ~3s after a stream starts; until then it knows the copies by the queue
    before, and a song it decides in that window is streamed (its copy is
    known by another index, or not at all)."""
    ids = play_order_ids(oracle)
    deadline = time.time() + timeout
    while True:
        plan = app_plan()
        stale = [i for i in indexes if plan.get(i) != ids[i]]
        if not stale:
            return
        if time.time() > deadline:
            raise CheckFailed(f"the app's plan does not hold this queue at track(s) {stale} after {timeout}s "
                              f"(plan {[plan.get(i) for i in stale]}, queue {[ids[i] for i in stale]})")
        time.sleep(1)


def clear_copies(oracle, queue_too=False):
    """No saved copies, in an app that knows it: the app is quit, the files
    are deleted, the app is started again. Deleting them under the running app
    leaves what it holds in memory (the download in flight, the downloads it
    gave up on for this launch, a hold) describing files that are gone, and
    what it holds depends on the scenarios before.
    queue_too: the queue and the app's saved plan go as well, or the new launch
    downloads the queue again at once, before the scenario sets its link."""
    try:
        oracle.player_rpc(["stop"])
        if queue_too:
            oracle.player_rpc(["playlist", "clear"])
    except OSError:
        pass
    run(["xcrun", "simctl", "terminate", SIM_NAME, BUNDLE_ID])
    time.sleep(1)
    removed = 0
    for saved in glob.glob(os.path.join(lifeboat_dir(), "*")):
        if saved.endswith(("audio", ".part")) or (queue_too and saved.endswith("plan.json")):
            os.remove(saved)
            removed += 1
    deadline = time.time() + 10
    while time.time() < deadline and connected(oracle):
        time.sleep(0.5)
    smoke.launch_app()
    oracle.discover(smoke.PLAYER_NAME, timeout=60)
    time.sleep(3)
    print(f"   … app quit, {removed} saved file(s) deleted, app started again", flush=True)


def wait_for_copies(oracle, indexes, timeout=120):
    """The app has complete copies of the songs at these play-order indexes."""
    ids = play_order_ids(oracle)
    deadline = time.time() + timeout
    while True:
        missing = [i for i in indexes if not glob.glob(os.path.join(lifeboat_dir(), f"{ids[i]}.*audio"))]
        if not missing:
            return ids
        if time.time() > deadline:
            raise CheckFailed(f"no saved copy of track(s) {missing} after {timeout}s")
        time.sleep(2)


def wait_for_index(oracle, index, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        s = oracle.status()
        if s["index"] == index:
            return s
        time.sleep(0.5)
    raise CheckFailed(f"LMS not on track {index} within {timeout:.0f}s: {oracle.status()}")


def on_copy(oracle, album_id, index, copies_ahead=1):
    """Album loaded, song `index` playing from its saved copy (started from 0)."""
    smoke.load_album(oracle, album_id)
    oracle.wait_until_advancing(timeout=15)
    wait_for_copies(oracle, list(range(index, index + 1 + copies_ahead)))
    time.sleep(6)   # the app re-plans ~3s after a queue change; a jump before that streams (copies found via the plan)
    w = time.time()
    oracle.player_rpc(["playlist", "index", index])
    wait_for_index(oracle, index, 10)
    oracle.wait_until_advancing(timeout=15)
    time.sleep(2)
    if app_log_count(copy_line(index, "from the start"), since=w - 1) < 1:
        raise CheckFailed(f"track {index} did not start from its saved copy")
    if stream_requests(w):
        raise CheckFailed(f"track {index} opened a stream although it has a saved copy")
    return oracle.status()


def seek_to_end_and_cross(oracle, seconds_left=25):
    """Seek the current song to `seconds_left` before its end (that streams),
    wait for the boundary; returns (status after, seek time, boundary time)."""
    s = oracle.status()
    oracle.player_rpc(["time", str(max(1, s["duration"] - seconds_left))])
    t_seek = time.time()
    oracle.wait_until_advancing(timeout=15)
    after = wait_for_index(oracle, s["index"] + 1 if s["index"] + 1 < s["tracks"] else 0, seconds_left + 20)
    return after, t_seek, time.time()


def p1_next_song_from_file(oracle, album_id):
    # The next song after our STMd plays from its saved copy: LMS gets the
    # usual boundary (index changes on time) and no stream is opened for it.
    smoke.load_album(oracle, album_id)
    oracle.wait_until_advancing(timeout=15)
    wait_for_copies(oracle, [1])
    # The copy alone is not enough: the app finds it through its plan, and
    # the plan follows a queue change ~3s later. After a scenario that left
    # another queue (O32: an album inserted, so index 1 was another song) the
    # copy of track 1 was there at once, the seek went out before the new
    # plan, and the next song was decided against the old one and streamed.
    wait_for_plan(oracle, [0, 1])
    s0 = oracle.status()
    if s0["index"] != 0:
        raise CheckFailed(f"not on track 0 after loading the album: {s0}")
    oracle.player_rpc(["time", str(s0["duration"] - 25)])
    t_seek = time.time()
    oracle.wait_until_advancing(timeout=15)
    expected = t_seek + 25
    s = wait_for_index(oracle, s0["index"] + 1, 45)
    early = expected - time.time()
    time.sleep(10)
    oracle.assert_time_advancing()
    streams = stream_requests(t_seek + 5)
    copies = app_log_count(copy_line(s0["index"] + 1, "next song"), since=t_seek)
    print(f"   … boundary {-early:+.1f}s from the expected time; stream requests after the seek's: {len(streams)}; "
          f"next song from the copy: {copies}")
    if early > 4 or early < -10:
        raise CheckFailed(f"track changed {-early:+.1f}s from the expected boundary (allowed -4/+10)")
    if streams:
        raise CheckFailed(f"the next song opened a stream: {streams}")
    if copies < 1:
        raise CheckFailed("the next song did not play from its saved copy")


def p2_drop_while_file_plays(oracle, album_id):
    # 150s without the server while a saved copy plays: no gap (LMS lands on
    # the continuous position), no jump needed (no other copy was used).
    on_copy(oracle, album_id, 2)
    time.sleep(10)
    s0, w0 = oracle.status(), time.time()
    durations = oracle.playlist_durations()
    outage(150, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    streams = stream_requests(w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s; "
          f"streams opened: {len(streams)}")
    if s["index"] != idx or abs(s["time"] - t) > 6:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±6s")
    if streams:
        raise CheckFailed(f"a stream was opened for the song playing from its copy: {streams}")


def p3_flapping(oracle, album_id):
    # The commute: signal off and on every 3-5s for 2 minutes while a saved
    # copy plays. Only control traffic suffers: no stream for the playing
    # song, no skipped song, LMS on the continuous position (±10s).
    import random
    rnd = random.Random(5)
    on_copy(oracle, album_id, 2)
    s0, w0 = oracle.status(), time.time()
    durations = oracle.playlist_durations()
    flaps = 0
    while time.time() - w0 < 120:
        off = rnd.uniform(3, 5)
        after = "drop" if flaps % 2 else "resume"
        fault(f"/outage?secs={off:.1f}&after={after}")
        time.sleep(off)
        flaps += 1
        time.sleep(rnd.uniform(3, 5))
    print(f"   … {flaps} flaps over {time.time() - w0:.0f}s", flush=True)
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    streams = stream_requests(w0)
    streamed = app_log_count("📼 Streaming", since=w0)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s; "
          f"streams opened: {len(streams)}, streaming decisions: {streamed}")
    if s["index"] != idx or abs(s["time"] - t) > 10:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±10s")
    if streams or streamed:
        raise CheckFailed(f"a stream was started during the flapping: {streams}, {streamed} decision(s)")


def p4_handback(oracle, album_id):
    # A long outage that crosses into the next song's copy: back online, our
    # jump's strm finds that copy playing where we asked and hands back
    # (STMc + STMs): one strm, no flush, no stream.
    s0 = on_copy(oracle, album_id, 1, copies_ahead=2)
    durations = oracle.playlist_durations()
    time.sleep(max(0, durations[1] - 50 - s0["time"]))
    s0, w0 = oracle.status(), time.time()
    outage(120, "drop")
    t_back = time.time()
    wait_back(oracle, timeout=45)
    time.sleep(8)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    handbacks = app_log_count("📼 Handback", since=w0)
    streams = stream_requests(t_back)
    print(f"   … LMS at track {s['index']} {s['time']:.1f}s; continuous playback would be track {idx} {t:.1f}s; "
          f"handbacks: {handbacks}, streams after the outage: {len(streams)}")
    if s["index"] != idx or abs(s["time"] - t) > 6:
        raise CheckFailed(f"LMS at track {s['index']} {s['time']:.1f}s, expected track {idx} {t:.1f}±6s")
    if handbacks < 1:
        raise CheckFailed("no handback after the reconnect jump")
    if streams:
        raise CheckFailed(f"a stream was opened after the outage: {streams}")
    # Near the end of the handed-back song the next song's strm has come:
    # LMS's time must still be the song's (STAT elapsed stays relative).
    time.sleep(max(0, durations[idx] - t - 10))
    s = oracle.status()
    idx2, t2 = expected_position(durations, s0["index"], s0["time"], time.time() - w0)
    print(f"   … near the end: LMS at track {s['index']} {s['time']:.1f}s; continuous: track {idx2} {t2:.1f}s")
    if s["index"] != idx2 or abs(s["time"] - t2) > 6:
        raise CheckFailed(f"near the end: LMS at track {s['index']} {s['time']:.1f}s, expected track {idx2} {t2:.1f}±6s")


def p5_seek_streams_then_file(oracle, album_id):
    # A seek in a song playing from its copy streams the rest of it (LMS
    # starts mid-song); the next song is back on its copy.
    on_copy(oracle, album_id, 1, copies_ahead=1)
    time.sleep(5)
    s, t_seek, t_boundary = seek_to_end_and_cross(oracle, 25)
    seek_streams = stream_requests(t_seek - 1)
    seek_streams = [r for r in seek_streams if r["t"] < seek_streams[0]["t"] + 5] if seek_streams else []
    time.sleep(10)
    oracle.assert_time_advancing()
    later = stream_requests(t_seek + 5)
    copies = app_log_count(copy_line(2, "next song"), since=t_seek)
    print(f"   … streams for the seek: {len(seek_streams)}; after it: {len(later)}; next song from its copy: {copies}")
    if not seek_streams:
        raise CheckFailed("the seek did not stream")
    if later or copies < 1:
        raise CheckFailed(f"the next song did not play from its copy (streams {later}, copy {copies})")


def p6_repeat_and_shuffle(oracle, album_id):
    # Repeat one replays the song from its copy; repeat all wraps to track 0
    # from its copy; shuffle plays the next song in LMS's play order from its copy.
    try:
        on_copy(oracle, album_id, 1, copies_ahead=0)
        oracle.player_rpc(["playlist", "repeat", 1])
        s = oracle.status()
        oracle.player_rpc(["time", str(s["duration"] - 20)])
        t_seek = time.time()
        time.sleep(30)
        s = oracle.status()
        replays = app_log_count(copy_line(1, "next song"), since=t_seek)
        print(f"   … repeat one: track {s['index']} at {s['time']:.1f}s, from its copy: {replays}", flush=True)
        if s["index"] != 1 or s["time"] > 15 or replays < 1 or stream_requests(t_seek + 5):
            raise CheckFailed(f"repeat one: track {s['index']} {s['time']:.1f}s, copy {replays}")

        oracle.player_rpc(["playlist", "repeat", 2])
        last = s["tracks"] - 1
        oracle.player_rpc(["playlist", "index", last])
        wait_for_index(oracle, last, 10)
        oracle.wait_until_advancing(timeout=15)
        wait_for_copies(oracle, [0], timeout=90)
        s, t_seek, _ = seek_to_end_and_cross(oracle, 25)
        time.sleep(5)
        wraps = app_log_count(copy_line(0, "next song"), since=t_seek)
        print(f"   … repeat all: wrapped to track {s['index']}, from its copy: {wraps}", flush=True)
        oracle.assert_time_advancing()
        if s["index"] != 0 or wraps < 1 or stream_requests(t_seek + 5):
            raise CheckFailed(f"repeat all: track {s['index']}, copy {wraps}")
        oracle.player_rpc(["playlist", "repeat", 0])

        oracle.player_rpc(["playlist", "shuffle", 1])
        time.sleep(1)
        oracle.player_rpc(["playlist", "index", 1])   # a strm: the copies' plan follows the shuffled order
        oracle.wait_until_advancing(timeout=15)
        ids = wait_for_copies(oracle, [1, 2], timeout=120)
        s, t_seek, _ = seek_to_end_and_cross(oracle, 25)
        got = current_track_id(oracle)
        time.sleep(5)
        shuffled = app_log_count(copy_line(2, "next song"), since=t_seek)
        print(f"   … shuffle: track {s['index']} id {got} (play order says {ids[2]}), from its copy: {shuffled}")
        oracle.assert_time_advancing()
        if s["index"] != 2 or got != ids[2] or shuffled < 1 or stream_requests(t_seek + 5):
            raise CheckFailed(f"shuffle: track {s['index']} id {got}, expected id {ids[2]}, copy {shuffled}")
    finally:
        oracle.player_rpc(["playlist", "repeat", 0])
        oracle.player_rpc(["playlist", "shuffle", 0])


def p7_next_mid_song(oracle, album_id):
    # Next pressed mid-song (Material sends `playlist index +1`): LMS starts
    # the next song from 0 and it plays from its copy, twice in a row.
    on_copy(oracle, album_id, 1, copies_ahead=2)
    for expected in (2, 3):
        time.sleep(8)
        w = time.time()
        oracle.player_rpc(["playlist", "index", "+1"])
        s = wait_for_index(oracle, expected, 10)
        oracle.wait_until_advancing(timeout=15)
        s = oracle.status()
        copies = app_log_count(copy_line(expected, "from the start"), since=w - 1)
        streams = stream_requests(w)
        print(f"   … Next → track {s['index']} at {s['time']:.1f}s, from its copy: {copies}, streams: {len(streams)}", flush=True)
        if s["index"] != expected or s["time"] > 8 or copies < 1 or streams:
            raise CheckFailed(f"Next: track {s['index']} {s['time']:.1f}s, copy {copies}, streams {streams}")


FAKE_PLAYER = smoke.LANE["fake_mac"]   # one per lane: both lanes' fakes register with the same LMS
FAKE_HOST = os.environ.get("LYRPLAY_FAKE_HOST", "ser5")   # ssh host next to the LMS


def p8_sync_group_streams(oracle, album_id):
    # In a sync group (with a fake second player, scripts/smoke/fakeplayer.py)
    # every song streams: a copy would put us out of step with the others.
    here = os.path.dirname(os.path.abspath(__file__))
    slim_port = smoke.LANE["slim_port"]
    script = smoke.LANE["fake_script"]   # per lane: the other lane's fake is not ours to overwrite or kill
    ssh = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]   # never a password prompt, never a hung connect
    run(["scp", "-q", *ssh, os.path.join(here, "fakeplayer.py"), f"{FAKE_HOST}:{script}"], check=True, timeout=40)
    run(["ssh", *ssh, FAKE_HOST, f"nohup python3 {script} --port {slim_port} --mac {FAKE_PLAYER} "
         f"--name {shlex.quote(smoke.LANE['fake_name'])} "
         f"> {os.path.splitext(script)[0]}.log 2>&1 < /dev/null &"], check=True, timeout=40)
    try:
        deadline = time.time() + 20
        while not any(p.get("playerid") == FAKE_PLAYER and p.get("connected")
                      for p in oracle.rpc(["serverstatus", 0, 99]).get("players_loop", [])):
            if time.time() > deadline:
                raise CheckFailed("the fake player did not register")
            time.sleep(1)
        oracle.rpc(["power", "1"], player=FAKE_PLAYER)   # a new player starts powered off
        smoke.load_album(oracle, album_id)
        oracle.wait_until_advancing(timeout=15)
        wait_for_copies(oracle, [0, 1, 2])
        # [A, sync, B] puts B in A's group with A's playlist: LyrPlay stays master.
        oracle.player_rpc(["sync", FAKE_PLAYER])
        time.sleep(2)
        if oracle.player_rpc(["status", "-", 1]).get("sync_slaves") is None:
            raise CheckFailed("the sync group did not form")
        # Two starts from 0 whose songs have copies (a jump, then Next): both
        # must stream. (The fake can't keep a seeked group's clock, so no
        # boundary is waited for here; the gapless strm takes the same check.)
        w = time.time()
        for target in (1, 2):
            oracle.player_rpc(["playlist", "index", target])
            wait_for_index(oracle, target, 15)
            time.sleep(6)
        s = oracle.status()
        copies = app_log_count("Playing the saved copy", since=w)
        synced = app_log_count("Streaming: in a sync group", since=w)
        streams = stream_requests(w)
        print(f"   … synced: track {s['index']} {s['mode']}, streams opened: {len(streams)}, "
              f"sync-group decisions: {synced}, songs from copies: {copies}")
        if s["mode"] != "play" or copies or synced < 2 or len(streams) < 2:
            raise CheckFailed(f"in a sync group: mode {s['mode']}, {copies} song(s) from copies, "
                              f"{synced} sync decision(s), {len(streams)} stream(s)")
    finally:
        try:
            oracle.player_rpc(["sync", "-"])
            oracle.rpc(["sync", "-"], player=FAKE_PLAYER)
            oracle.rpc(["stop"], player=FAKE_PLAYER)   # closes the transcoder LMS opened for it
            time.sleep(1)
        except Exception:
            pass
        # The whole script name and the space after it: "/tmp/fakeplayer" alone
        # is also the start of the other lane's script.
        pattern = "[p]ython3 " + script.replace(".", "\\.") + " "
        run(["ssh", *ssh, FAKE_HOST, f'pkill -f "{pattern}"; true'], timeout=40)
        time.sleep(1)
        oracle.rpc(["client", "forget"], player=FAKE_PLAYER)


def transcoders():
    # Every transcoder in the container, whichever player it serves: P9 runs
    # under smoke.whole_server so the other lane's songs are not counted.
    # [f]lac: the pattern must not match pgrep's own sh -c command line.
    r = run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "ser5",
             'docker exec lms-test sh -c "pgrep -af \\"[f]lac|[o]pusenc|[s]ox|[l]ame\\""'], timeout=40)
    return [line for line in r.stdout.splitlines() if line.strip()]


def p9_no_transcoder_leak(oracle, album_id):
    # Ten songs from copies: LMS opens each song's transcoder before the strm
    # and we never read it. It must be closed at the next strm, not pile up.
    oracle.player_rpc(["stop"])
    time.sleep(2)
    baseline = len(transcoders())   # other players' (P8's fake player, a download)
    smoke.load_album(oracle, album_id)
    oracle.wait_until_advancing(timeout=15)
    tracks = oracle.status()["tracks"]
    wait_for_copies(oracle, list(range(tracks)), timeout=300)
    oracle.player_rpc(["playlist", "index", 0])
    oracle.wait_until_advancing(timeout=15)
    w = time.time()
    most = 0
    # Forward only (the copies behind the playing song are deleted), then the
    # last song again (a restart from 0 is a strm too): ten strms in all.
    for n in range(10):
        time.sleep(6)
        target = min(n + 1, tracks - 1)
        oracle.player_rpc(["playlist", "index", target])
        wait_for_index(oracle, target, 10)
        time.sleep(2)
        procs = transcoders()
        most = max(most, len(procs) - baseline)
        print(f"   … track {target}: {len(procs)} transcoder process(es)", flush=True)
    copies = app_log_count("Playing the saved copy", since=w)
    streams = stream_requests(w)
    oracle.player_rpc(["stop"])
    time.sleep(3)
    left = len(transcoders()) - baseline
    print(f"   … songs from copies: {copies}, streams: {len(streams)}, most transcoder processes at once: {most} "
          f"(one idle pipeline is sh + flac + opusenc), after stop: {left} (baseline {baseline})")
    if copies < 10 or streams:
        raise CheckFailed(f"{copies} of 10 songs from copies, {len(streams)} stream(s)")
    if most > 3 or left > 0:
        raise CheckFailed(f"transcoders pile up: {most} at once, {left} left after stop")


def p9_alone(oracle, album_id):
    with smoke.whole_server("P9 counts every transcoder process in the LMS container"):
        p9_no_transcoder_leak(oracle, album_id)


# Fallback cap when LMS does not report the song's bitrate. The cap must be
# below the stream's bitrate but above a sixth of it: LMS gives a rebuffer 30s
# before it restarts the song, and its threshold is 5s of the stream.
SLOW_KBPS = int(os.environ.get("LYRPLAY_SLOW_KBPS", "64"))


def song_kbps(oracle):
    """The playing song's bitrate (LMS's status `r` tag), 0 when LMS does not say."""
    loop = oracle.player_rpc(["status", "-", 1, "tags:r"]).get("playlist_loop") or [{}]
    m = re.match(r"(\d+)", str(loop[0].get("bitrate", "")))
    return int(m.group(1)) if m else 0


def slow_kbps(oracle, album_id, divisor):
    """A link cap of the first song's bitrate / divisor (LMS's status `r` tag,
    read from an uncapped load of the album), or LYRPLAY_SLOW_KBPS."""
    smoke.load_album(oracle, album_id)
    loop = oracle.player_rpc(["status", "-", 1, "tags:r"]).get("playlist_loop") or [{}]
    m = re.match(r"(\d+)", str(loop[0].get("bitrate", "")))
    kbps = max(16, int(m.group(1)) // divisor) if m else SLOW_KBPS
    print(f"   … song bitrate {loop[0].get('bitrate', '?')}: capping the link at {kbps} kbit/s", flush=True)
    return kbps


def wait_for_mode(oracle, mode, timeout):
    deadline = time.time() + timeout
    s = oracle.status()
    while time.time() < deadline and s["mode"] != mode:
        time.sleep(1)
        s = oracle.status()
    return s


def assert_frozen(oracle, s, secs=3):
    time.sleep(secs)
    s2 = oracle.status()
    if s2["mode"] != "pause" or abs(s2["time"] - s["time"]) > 0.5:
        raise CheckFailed(f"not holding still while paused: {s['time']:.1f}s → {s2['time']:.1f}s ({s2['mode']})")


def play_resumes(oracle):
    press("play")
    oracle.wait_until_advancing(timeout=40)
    time.sleep(8)   # a thin buffer at the resume may rebuffer once more
    oracle.assert_time_advancing()


def c1_starved_stream_rebuffers(oracle, album_id):
    # A link slower than the stream (a car on cellular): the output buffer
    # runs dry. squeezelite reports STMo and LMS rebuffers (pause, refill,
    # resume); the app used to let BASS play each fragment as it arrived.
    kbps = slow_kbps(oracle, album_id, 2)
    fault(f"/shape?kbps={kbps}")
    t0 = time.time()
    try:
        smoke.load_album(oracle, album_id)
        oracle.wait_until_advancing(timeout=60)
        print(f"   … playing through a {kbps} kbit/s link; watching 75s", flush=True)
        time.sleep(75)
        reports = app_log_count("sending STMo", since=t0)
        paused = app_log_count("LMS paused us to rebuffer", since=t0)
        resumed = app_log_count("Rebuffer done", since=t0)
        mode = oracle.status()["mode"]
    finally:
        fault("/shape?kbps=0")
    print(f"   … STMo sent {reports}×, rebuffer pauses {paused}, resumes {resumed}; LMS mode {mode}", flush=True)
    if reports < 1:
        raise CheckFailed("the output never ran dry at this cap, or the app did not report it (no STMo)")
    if paused < 1:
        raise CheckFailed("LMS did not pause us after STMo")
    if resumed < 1:
        raise CheckFailed("LMS never resumed us after a rebuffer (its 30s give-up restarts the song instead)")
    if mode != "play":
        raise CheckFailed(f"LMS mode {mode} after the rebuffers, expected play")
    oracle.wait_until_advancing(timeout=30)
    oracle.assert_time_advancing()


def pause_checks(oracle, t_press, s):
    local = app_log_count("User pause:", since=t_press - 1)
    held = app_log_count("staying paused, sending it again", since=t_press - 1)
    confirmed = app_log_count("LMS confirmed the user's pause", since=t_press - 1)
    print(f"   … LMS {s['mode']} at {s['time']:.1f}s, {time.time() - t_press:.0f}s after the press; "
          f"app: paused locally {local}, held LMS's unpause {held}, confirmed {confirmed}", flush=True)
    if s["mode"] != "pause":
        raise CheckFailed(f"LMS still {s['mode']} after the pause")
    if local < 1:
        raise CheckFailed("the pause did not take effect on the phone at the press")
    if confirmed < 1:
        raise CheckFailed("LMS never confirmed the pause (no strm p)")
    assert_frozen(oracle, s)


def c2_pause_while_buffering(oracle, album_id):
    # LMS drops a Pause while the player is BUFFERING (StreamingController.pm
    # state table: Pause × BUFFERING → _NoOp). On a slow link a song buffers
    # for many seconds, and a listener hearing nothing presses pause right then.
    kbps = slow_kbps(oracle, album_id, 8)   # a long buffering: the press lands in it
    fault(f"/shape?kbps={kbps}")
    try:
        smoke.load_album(oracle, album_id)
        time.sleep(0.5)
        before = oracle.status()
        press("pause")
        t_press = time.time()
        s = wait_for_mode(oracle, "pause", 60)
        print(f"   … LMS was {before['mode']} at {before['time']:.1f}s when pause was pressed", flush=True)
        pause_checks(oracle, t_press, s)
    finally:
        fault("/shape?kbps=0")
    play_resumes(oracle)


def c3_pause_while_starved(oracle, album_id):
    # The 2026-10-24 car log: the stream starved on cellular and the pause did
    # nothing for the rest of the drive.
    kbps = slow_kbps(oracle, album_id, 2)
    fault(f"/shape?kbps={kbps}")
    try:
        smoke.load_album(oracle, album_id)
        oracle.wait_until_advancing(timeout=60)
        time.sleep(25)   # the buffer drains; rebuffers begin
        press("pause")
        t_press = time.time()
        s = wait_for_mode(oracle, "pause", 45)
        pause_checks(oracle, t_press, s)
    finally:
        fault("/shape?kbps=0")
    play_resumes(oracle)


def c5_song_after_a_pause_while_buffering(oracle, album_id):
    # A song LMS starts with a 'u' (a jump with a fade-in) is paused while it
    # buffers, so the app holds the 'u' and the stream never plays. The next
    # song, picked in Material, must play. Needs an app without a push stream,
    # and without -Lifeboat 2: a saved copy plays at once, whatever the link.
    if LIFEBOAT:
        raise CheckFailed("precondition: run C5 without LYRPLAY_LIFEBOAT and -Lifeboat 2")
    kbps = slow_kbps(oracle, album_id, 8)
    smoke.fresh_app(oracle)
    fault(f"/shape?kbps={kbps}")
    t0 = time.time()
    try:
        oracle.player_rpc(["playlist", "jump", 0, 1])
        time.sleep(1.5)
        press("pause")
        deadline = time.time() + 60
        while time.time() < deadline and not app_log_count("staying paused, sending it again", since=t0):
            time.sleep(1)
        if not app_log_count("staying paused, sending it again", since=t0):
            raise CheckFailed("precondition: the app never held LMS's unpause")
        wait_for_mode(oracle, "pause", 20)
        time.sleep(1)
    finally:
        fault("/shape?kbps=0")
    smoke.load_album(oracle, album_id)
    print("   … another song started over JSON-RPC", flush=True)
    oracle.wait_until_advancing(timeout=15)
    oracle.assert_time_advancing()


def c4_downloads_wait_for_the_stream(oracle, album_id):
    # The copies download over the stream's link at the stream's bitrate (bd
    # xrvg). Needs -Lifeboat 2. A link of three times the song's bitrate: the
    # downloads are held until the stream is 25s ahead (~20s), then the first
    # song's copy downloads (slowly: minutes). Then the link drops to half the
    # bitrate: the queue drains, the app suspends the download in flight and
    # starts no other; the stream has the link. The cap lifted, the downloads
    # go on and the copy completes.
    base = slow_kbps(oracle, album_id, 1)
    wide, narrow = base * 3, base // 2
    clear_copies(oracle, queue_too=True)   # earlier scenarios saved this album
    fault(f"/shape?kbps={wide}")
    t0 = time.time()
    try:
        smoke.load_album(oracle, album_id)
        oracle.wait_until_advancing(timeout=60)
        ids = play_order_ids(oracle)
        print(f"   … playing through a {wide} kbit/s link: the stream fills its queue, then a copy downloads", flush=True)
        deadline = time.time() + 75
        while time.time() < deadline and not download_requests(t0):
            time.sleep(2)
        started = download_requests(t0)
        held0 = app_log_count("Holding copy downloads", since=t0)
        print(f"   … first download {time.time() - t0:.0f}s after the load (held {held0}× before it)", flush=True)
        if not started:
            raise CheckFailed("no copy download started within 75s (plan or -Lifeboat 2 missing?)")
        time.sleep(5)   # let it get going
        if glob.glob(os.path.join(lifeboat_dir(), f"{ids[0]}.*audio")):
            raise CheckFailed("the first copy was complete before the link narrowed: nothing in flight to suspend "
                              "(a longer song or a slower link is needed)")
        fault(f"/shape?kbps={narrow}")
        t_narrow = time.time()
        print(f"   … link narrowed to {narrow} kbit/s with a download in flight; watching 40s", flush=True)
        time.sleep(40)
        held = app_log_count("Holding copy downloads", since=t_narrow)
        new = download_requests(t_narrow)
        copies = [i for i in range(len(ids)) if glob.glob(os.path.join(lifeboat_dir(), f"{ids[i]}.*audio"))]
        print(f"   … app held the downloads {held}×; new downloads meanwhile {len(new)}; copies complete {copies}", flush=True)
        if held < 1:
            raise CheckFailed("the stream ran behind on the narrow link but the downloads were never held")
        if new:
            raise CheckFailed(f"a copy download started while the stream was behind: {new}")
    finally:
        fault("/shape?kbps=0")
    t_lift = time.time()
    deadline = t_lift + 30
    while time.time() < deadline and app_log_count("Copy downloads go on", since=t_lift) < 1:
        time.sleep(2)
    released = app_log_count("Copy downloads go on", since=t_lift)
    print(f"   … cap lifted: downloads released {released}× within {time.time() - t_lift:.0f}s", flush=True)
    if released < 1:
        raise CheckFailed("the downloads were not released once the stream caught up")
    wait_for_copies(oracle, [0], timeout=60)   # the suspended download went on to completion
    print("   … the suspended copy completed", flush=True)
    oracle.wait_until_advancing(timeout=30)
    oracle.assert_time_advancing()


def saved_copies():
    return glob.glob(os.path.join(lifeboat_dir(), "*audio"))


def o32_queue_filled_while_stopped(oracle, album_id):
    # Download before you go (bd tcr5): the queue is built while the player is
    # stopped, and the copies download without a stream. Clearing the queue
    # drops them; an album inserted after the current song downloads too.
    fresh_start(oracle, album_id, settle=5)
    wait_for_copies(oracle, [0, 1], timeout=120)
    oracle.player_rpc(["stop"])
    oracle.player_rpc(["playlist", "clear"])
    time.sleep(14)   # the idle queue watch asks every 10s, the plan runs 0.5s later
    if saved_copies():
        raise CheckFailed(f"{len(saved_copies())} copies kept after the queue was cleared")
    print("   … copies dropped with the queue", flush=True)
    w = time.time()
    oracle.player_rpc(["playlistcontrol", "cmd:add", f"album_id:{album_id}"])
    ids = wait_for_copies(oracle, [0, 1], timeout=90)
    s = oracle.status()
    if s["mode"] != "stop":
        raise CheckFailed(f"the player is in mode {s['mode']!r}: filling the queue must not start playback")
    if not download_requests(w):
        raise CheckFailed("the copies did not come through the proxy")
    print(f"   … {len(saved_copies())} copies saved while stopped", flush=True)
    others = [a["id"] for a in oracle.rpc(["albums", 0, 50]).get("albums_loop", []) if a["id"] != album_id]
    if not others:
        raise CheckFailed("the library has only one album: nothing to insert")
    other = others[0]
    oracle.player_rpc(["playlistcontrol", "cmd:insert", f"album_id:{other}"])
    new_ids = play_order_ids(oracle)
    if new_ids[1] == ids[1]:
        raise CheckFailed(f"inserting album {other} did not change the queue")
    wait_for_copies(oracle, [1, 2], timeout=90)
    if oracle.status()["mode"] != "stop":
        raise CheckFailed("the player started playing on the queue edit")
    print(f"   … copies follow the inserted album (song 1 is now id {new_ids[1]})", flush=True)


def o33_next_song_deleted_online_then_cut(oracle, album_id):
    # avt6: the next song is deleted from the queue while the current one
    # streams, then the network dies before the boundary. Offline the phone
    # must play the new next song (the old track 2), not the deleted one; back
    # online LMS is on that song (found by id) at the time played there.
    # The seek comes first: it starts a stream, and a stream start re-plans
    # anyway (+3s). After that only the queue watch can drop the deleted copy.
    # The link is capped so the seek's stream is still open at the cut (on
    # the LAN the remainder buffers in a second, the decode ends and the STMd
    # goes out on a link that is already dead: bd 690q, another case).
    fresh_start(oracle, album_id, settle=10)
    ids = play_order_ids(oracle)
    wait_for_copies(oracle, [0, 1, 2], timeout=120)
    durations = oracle.playlist_durations()
    if durations[0] < 130:
        raise CheckFailed(f"opening track too short for a seek to 70s before its end ({durations[0]:.0f}s)")
    fault("/shape?kbps=1200")   # above FLAC's rate (no starving), well below the LAN's
    try:
        oracle.player_rpc(["time", f"{durations[0] - 70:.1f}"])
        oracle.wait_until_advancing(timeout=15)
        time.sleep(4)   # past the stream-start plan
        w_del = time.time()
        oracle.player_rpc(["playlist", "delete", 1])
        new_ids = play_order_ids(oracle)
        if new_ids[1] != ids[2]:
            raise CheckFailed(f"delete left the queue as {new_ids[:3]}, expected {[ids[0], ids[2]]}…")
        durations = oracle.playlist_durations()
        deadline = time.time() + 20
        while glob.glob(os.path.join(lifeboat_dir(), f"{ids[1]}.*audio")):
            if time.time() > deadline:
                raise CheckFailed(f"the deleted song's copy (id {ids[1]}) was kept {time.time() - w_del:.0f}s after the delete")
            time.sleep(1)
        print(f"   … deleted song's copy dropped {time.time() - w_del:.0f}s after the delete", flush=True)
        w0 = time.time()
        t0 = oracle.status()["time"]
        fault("/kill?scope=http")
    finally:
        fault("/shape?kbps=0")
    outage(90, "drop")
    wait_back(oracle, timeout=45)
    time.sleep(6)
    s = watch_monotonic(oracle)
    idx, t = expected_position(durations, 0, t0, time.time() - w0)
    got = current_track_id(oracle)
    print(f"   … LMS on id {got} at track {s['index']} {s['time']:.1f}s; expected id {new_ids[idx]} (track {idx}) {t:.1f}s", flush=True)
    if idx != 1:
        raise CheckFailed(f"the outage did not cross the boundary (expected track {idx})")
    if got != new_ids[1] or abs(s["time"] - t) > 8:
        raise CheckFailed(f"LMS on id {got} {s['time']:.1f}s, expected id {new_ids[1]} {t:.1f}±8s "
                          "(offline the phone played the wrong next song)")


def commands_dead_play(oracle, album_id, reset=True, front=False, forget=False, secs=120):
    # Car 2026-11-17 (1.8.1 build 4): a weak link where SlimProto's small
    # frames keep arriving but every web request (JSON-RPC, stream) times out.
    # Paused online (LMS knows), then lock-screen Play: the saved copies must
    # play once the commands are seen to fail, and LMS must land where they got
    # to once the web side is back - never left paused with the Play lost.
    s0 = fresh_start(oracle, album_id, settle=10)
    durations = oracle.playlist_durations()
    wait_for_copies(oracle, [s0["index"], s0["index"] + 1])
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    s_p = oracle.status()
    if not front:
        run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
        time.sleep(3)
    t0 = time.time()
    fault(f"/outage?secs={secs}&after=drop&new=hold&scope=http")
    if reset:
        fault("/kill?scope=http")   # stream + JSON-RPC sockets reset; without: frozen (stalled, no reset)
    print(f"   … paused at track {s_p['index']} {s_p['time']:.1f}s; web side dead {secs}s, SlimProto up"
          f"{'' if reset else ' (stream frozen, not reset)'}; app {'in front' if front else 'in the background'}", flush=True)
    time.sleep(3)
    if forget:
        press("forgetposition")   # Debug hook: the phone has no saved position (the car's state)
        time.sleep(1)
    press("play"); t_play = time.time()
    time.sleep(25)
    copies = app_log_count("playing the saved copies", since=t_play - 1)
    print(f"   … copies took over: {'yes' if copies else 'no'}", flush=True)
    if not copies:
        raise CheckFailed("the saved copies did not take over within 25s of Play (commands dead, SlimProto live)")
    time.sleep(max(0, secs - (time.time() - t0)))
    deadline = time.time() + 45
    while time.time() < deadline and oracle.status()["mode"] != "play":
        time.sleep(1)
    time.sleep(8)
    s = watch_monotonic(oracle, seconds=6)
    moved = app_log_count("Command link back - moving LMS", since=t_play)
    idx, t = expected_position(durations, s_p["index"], s_p["time"], time.time() - t_play)
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s; saved music would be at track {idx} {t:.1f}s"
          f" (move after the link came back: {moved})")
    # Copies start 6-15s after the press (the commands must be seen failing first).
    if s["mode"] != "play" or s["index"] != idx or not (t - 18 <= s["time"] <= t + 4):
        raise CheckFailed(f"LMS {s['mode']} at track {s['index']} {s['time']:.1f}s, expected play at track {idx} {t - 18:.1f}-{t + 4:.1f}s")


def o34_commands_dead_play(oracle, album_id):
    commands_dead_play(oracle, album_id)


def o35_commands_dead_play_front(oracle, album_id):
    commands_dead_play(oracle, album_id, front=True)


def o36_commands_dead_no_saved_position(oracle, album_id):
    commands_dead_play(oracle, album_id, forget=True)


def o37_commands_dead_stream_frozen(oracle, album_id):
    commands_dead_play(oracle, album_id, reset=False)


def o38_play_survives_short_web_outage(oracle, album_id):
    # The web side comes back 25s after Play, between the retries: LMS paused
    # (our Play never got there) must not end the attempt - LMS ends up playing.
    fresh_start(oracle, album_id, settle=10)
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
    time.sleep(3)
    fault("/outage?secs=30&after=drop&new=hold&scope=http")
    fault("/kill?scope=http")
    time.sleep(3)
    press("play"); t_play = time.time()
    time.sleep(max(0, 30 - (time.time() - t_play) + 3))
    deadline = time.time() + 60
    while time.time() < deadline and oracle.status()["mode"] != "play":
        time.sleep(1)
    s = oracle.status()
    gave_up = app_log_count("paused on server", since=t_play) + app_log_count("out of retries", since=t_play)
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s, {time.time() - t_play:.0f}s after Play (gave up: {gave_up})")
    if s["mode"] != "play":
        raise CheckFailed(f"LMS {s['mode']} {time.time() - t_play:.0f}s after Play: the Play was lost")


def late_landing(oracle, album_id, answer_after):
    # Review of db1f166: the press's jump, held by the dead link, reaches LMS
    # late while the copies already play. LMS stops us and streams; the app
    # must keep the copy (web still dead: the stream can't load) or hand back
    # (web back), and LMS must end where the copies got to.
    s0 = fresh_start(oracle, album_id, settle=10)
    durations = oracle.playlist_durations()
    wait_for_copies(oracle, [s0["index"], s0["index"] + 1])
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    s_p = oracle.status()
    run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
    time.sleep(3)
    fault("/outage?secs=40&after=resume&new=hold&scope=http")   # held requests go on at the end
    fault("/kill?scope=http")
    print(f"   … paused at track {s_p['index']} {s_p['time']:.1f}s; web side held 40s (delivered late)", flush=True)
    time.sleep(3)
    press("play"); t_play = time.time()
    time.sleep(33)   # copies play by now; the outage ends at ~+34s
    if answer_after:
        fault(f"/oneway?secs={answer_after}")   # the late requests land, their answers never come
        print(f"   … late delivery with answers dropped for {answer_after}s", flush=True)
    time.sleep(8)
    m = oracle.status()
    print(f"   … during: LMS {m['mode']} at track {m['index']} {m['time']:.1f}s", flush=True)
    time.sleep(max(0, answer_after - 8) + 25)
    s = watch_monotonic(oracle, seconds=6)
    kept = app_log_count("the saved copy plays on", since=t_play)
    handback = app_log_count("Handback", since=t_play) + app_log_count("handing back", since=t_play)
    idx, t = expected_position(durations, s_p["index"], s_p["time"], time.time() - t_play)
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s; saved music would be at track {idx} {t:.1f}s"
          f" (copy kept: {kept}, handback: {handback})")
    if s["mode"] != "play" or s["index"] != idx or not (t - 18 <= s["time"] <= t + 4):
        raise CheckFailed(f"LMS {s['mode']} at track {s['index']} {s['time']:.1f}s, expected play at track {idx} {t - 18:.1f}-{t + 4:.1f}s")


def o39_late_landing_web_dead(oracle, album_id):
    late_landing(oracle, album_id, answer_after=30)


def o40_late_landing_web_back(oracle, album_id):
    late_landing(oracle, album_id, answer_after=0)


def o41_flap_while_copies_play(oracle, album_id):
    # The web side answers for 4s while the copies play, then dies again: the
    # move to the copies may start and fail; it must wait for LMS again, not
    # use up its retries, and land once the link is really back.
    s0 = fresh_start(oracle, album_id, settle=10)
    durations = oracle.playlist_durations()
    wait_for_copies(oracle, [s0["index"], s0["index"] + 1])
    oracle.player_rpc(["pause", "1"])
    time.sleep(3)
    s_p = oracle.status()
    run(["xcrun", "simctl", "launch", SIM_NAME, "com.apple.Preferences"])
    time.sleep(3)
    fault("/outage?secs=40&after=drop&new=hold&scope=http")
    fault("/kill?scope=http")
    time.sleep(3)
    press("play"); t_play = time.time()
    time.sleep(37)
    fault("/end")
    print("   … web side up for 4s", flush=True)
    time.sleep(4)
    fault("/outage?secs=60&after=drop&new=hold&scope=http")
    fault("/kill?scope=http")
    print("   … web side dead again 60s", flush=True)
    time.sleep(60)
    deadline = time.time() + 45
    while time.time() < deadline and oracle.status()["mode"] != "play":
        time.sleep(1)
    time.sleep(10)
    s = watch_monotonic(oracle, seconds=6)
    gave_up = app_log_count("out of retries", since=t_play)
    idx, t = expected_position(durations, s_p["index"], s_p["time"], time.time() - t_play)
    print(f"   … LMS {s['mode']} at track {s['index']} {s['time']:.1f}s; saved music would be at track {idx} {t:.1f}s (out of retries: {gave_up})")
    if gave_up or s["mode"] != "play" or s["index"] != idx or not (t - 18 <= s["time"] <= t + 4):
        raise CheckFailed(f"LMS {s['mode']} at track {s['index']} {s['time']:.1f}s, expected play at track {idx} {t - 18:.1f}-{t + 4:.1f}s"
                          f" (out of retries: {gave_up})")


SCENARIOS = [
    ("O1", "25s, connections survive", o1_resume),
    ("O2", "25s, download cut", o2_cut),
    ("O3", "40s paused, cut", o3_paused),
    ("O4", "90s, download killed, dry", o4_dry),
    ("O5", "320s, LMS forgets us", o5_forgotten),   # slow: only when asked for
    # Phase 2 (app launched with -Lifeboat 2), only when named:
    ("O6", "90s killed, plays the copy", o6_lifeboat_midtrack),
    ("O7", "420s, copies across tracks", o7_lifeboat_tracks),
    ("O8", "offline Next/Pause/Play", o8_offline_buttons),
    ("O9", "paused offline, back < 5min", o9_paused_offline),
    ("O10", "offline launch, saved music", o10_saved_music_launch),
    ("O11", "suspended, lock-screen Play", o11_suspended_play),
    ("O12", "offline skip, slow reconnect", o12_skip_then_slow_reconnect),
    # Edge cases (review 2026-10-19), phase 2, only when named:
    ("O13", "end of playlist offline", o13_end_of_playlist_offline),
    ("O14", "repeat all, end offline", o14_repeat_all_offline),
    ("O15", "shuffle, boundary offline", o15_shuffle_offline),
    ("O42", "shuffle, 330s, forgotten", o42_shuffle_forgotten),   # slow: only when asked for
    ("O43", "track-end notice lost", o43_track_end_notice_lost),
    ("O16", "seek 1s before the cut", o16_seek_1s_before_cut),
    ("O17", "seek 6s before the cut", o17_seek_6s_before_cut),
    ("O18", "flap during the jump", o18_flap_during_jump),
    ("O19", "queue edited offline", o19_queue_edited_offline),
    ("O20", "paused offline, forgotten", o20_paused_offline_forgotten),
    ("O44", "paused offline, forgotten (short)", o44_paused_offline_forgotten_short),
    ("O45", "forgotten, then two more drops", o45_paused_offline_forgotten_flap),
    ("O46", "forgotten, Next during the restore", o46_paused_offline_forgotten_next),
    ("O47", "forgotten, Play from Material", o47_paused_offline_forgotten_play_elsewhere),
    ("O48", "paused radio, app opened", o48_paused_radio_on_open),
    ("O49", "Play, first reconnect fails", o49_play_after_failed_reconnect),
    ("O50", "as O49, forgotten by LMS", o50_play_after_failed_reconnect_forgotten),
    ("O51", "as O49, Pause wins", o51_pause_after_failed_reconnect),
    ("O21", "copies ran out, forgotten", o21_copies_ran_out_forgotten),
    ("O22", "missing copy in the plan", o22_missing_copy_in_plan),
    ("O23", "background/foreground offline", o23_background_foreground_offline),
    ("O24", "backup server set, offline", o24_backup_server_offline),
    ("O25", "mixed FLAC/MP3 queue offline", o25_mixed_formats),
    ("O26", "failed match restarts the copy", o26_failed_match_restarts_copy),
    ("O27", "jump lost, lands late", o27_jump_lost_then_lands_late),
    ("O28", "Material link stranded", o28_material_link_stranded),
    ("O29", "paused, then a weak link", o29_paused_then_weak_link),
    ("O30", "paused, then no route", o30_paused_then_no_route),
    ("O31", "paused, weak link, app opened", o31_paused_weak_link_app_opened),
    # Download before you go (bd tcr5, avt6), -Lifeboat 2, only when named:
    ("O32", "queue filled while stopped", o32_queue_filled_while_stopped),
    ("O33", "next song deleted, then cut", o33_next_song_deleted_online_then_cut),
    ("O34", "commands dead, SlimProto live, Play", o34_commands_dead_play),
    ("O35", "as O34, app in front", o35_commands_dead_play_front),
    ("O36", "as O34, no saved position", o36_commands_dead_no_saved_position),
    ("O37", "as O34, stream frozen not reset", o37_commands_dead_stream_frozen),
    ("O38", "Play survives a 30s web outage", o38_play_survives_short_web_outage),
    ("O39", "press's jump lands late, web dead", o39_late_landing_web_dead),
    ("O40", "press's jump lands late, web back", o40_late_landing_web_back),
    ("O41", "web flaps while copies play", o41_flap_while_copies_play),
    # Playing saved copies online (bd 5syr), phase 2, only when named:
    ("P1", "next song from its copy", p1_next_song_from_file),
    ("P2", "150s drop on a copy", p2_drop_while_file_plays),
    ("P3", "flapping 2 min on a copy", p3_flapping),
    ("P4", "handback after copies", p4_handback),
    ("P5", "seek streams, next on copy", p5_seek_streams_then_file),
    ("P6", "repeat one/all, shuffle", p6_repeat_and_shuffle),
    ("P7", "Next mid-song, from copy", p7_next_mid_song),
    ("P8", "sync group streams", p8_sync_group_streams),
    ("P9", "no transcoder leak", p9_alone),   # single-lane: takes the other lane's lock
    # A slow link (bd jbbf, tes3), only when named:
    ("C1", "starved stream rebuffers", c1_starved_stream_rebuffers),
    ("C2", "pause while LMS buffers", c2_pause_while_buffering),
    ("C3", "pause on a starved stream", c3_pause_while_starved),
    ("C5", "song after a held unpause", c5_song_after_a_pause_while_buffering),
    ("C4", "downloads wait for the stream", c4_downloads_wait_for_the_stream),   # -Lifeboat 2
]
DEFAULT = {"O1", "O2", "O3", "O4"}


def baseline(oracle):
    """What every scenario may take for granted, whatever ran (or died) before
    it: no outage and no cap at the proxy, the player connected to LMS, repeat
    and shuffle off, no sync group."""
    fault("/end")
    fault("/shape?kbps=0")
    deadline = time.time() + 60   # the scenario before may have ended in a drop: the app reconnects
    while not connected(oracle):
        if time.time() > deadline:
            raise CheckFailed("the player is not connected to LMS (60s after the last scenario): relaunch the app (--fresh)")
        time.sleep(1)
    r = oracle.player_rpc(["status", "-", 1])
    for setting in ("repeat", "shuffle"):
        if int(r.get(f"playlist {setting}", 0) or 0):
            oracle.player_rpc(["playlist", setting, 0])
    if r.get("sync_master") or r.get("sync_slaves"):
        oracle.player_rpc(["sync", "-"])


def main():
    table = {sid: (label, fn) for sid, label, fn in SCENARIOS}
    order, fresh, app_log = smoke.parse_args(sys.argv[1:], list(table), DEFAULT)
    import appinfo
    print(f"lane {smoke.LANE['lane']}: simulator {pin_simulator()}, "
          f"player {smoke.PLAYER_NAME!r}, fault proxy {FAULT_CTL}")
    appinfo.report(SIM_NAME)
    oracle = smoke.Oracle(smoke.LMS_HOST, smoke.LMS_PORT)
    try:
        fault("/status")
        if not oracle.player_id:
            oracle.discover(smoke.PLAYER_NAME)
        album_id = smoke.pick_album(oracle)
        print(f"player {oracle.player_id}, album {album_id}, fault proxy {FAULT_CTL}\n")
    except (CheckFailed, OSError) as e:
        print(f"SETUP FAILED — {e}")
        return 1
    if app_log:
        smoke.start_app_log(app_log)
    failed = 0
    for sid in order:
        label, fn = table[sid]
        try:
            with smoke.scenario_limit():
                baseline(oracle)
                if sid in fresh:
                    smoke.fresh_app(oracle)
                fn(oracle, album_id)
            result = "PASS"
        except CheckFailed as e:
            result, failed = f"FAIL — {e}", failed + 1
        except Exception as e:
            import traceback
            traceback.print_exc()
            result, failed = f"FAIL — {type(e).__name__}: {e}", failed + 1
        finally:
            try:
                fault("/end")
                fault("/shape?kbps=0")   # a scenario that died with the cap on must not slow the rest
            except CheckFailed as e:
                print(f"   … fault proxy not reset: {e}", flush=True)
        print(f"{sid} {label:<28} {result}", flush=True)
        time.sleep(3)
    try:
        oracle.player_rpc(["stop"])
    except Exception:
        pass
    smoke.stop_app_log()
    print(f"\n{len(order) - failed}/{len(order)} outage scenarios passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
