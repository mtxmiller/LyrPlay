#!/usr/bin/env python3
"""Targeted checks for the decoder's open and supersede paths, against the
test LMS through the fault proxy (server as oracle, plus the app's log).
From PR #182 (bd 92bz.6, T1-T5) and bd 92bz.30 (T6, T7).

T1  44.1 kHz short track -> 96 kHz -> 44.1 kHz: both boundaries, then stop.
T2..T6 start on a long 44.1 kHz song 50 s before its end, so its stream is
fully delivered seconds before its decode ends and the 96 kHz song is asked for.
T2  the 96 kHz stream's request held by the fault proxy for 6 s, then served.
T3  the 96 kHz stream's answer slowed (1 kbit/s cap while its first bytes pass),
    skip to track 3 meanwhile: the superseded open is cancelled, or, if it had
    already succeeded at 96 kHz, must not be kept.
T4  the 96 kHz request stranded (never answered): the open times out, a current error; LMS moves on.
T5  as T4, with a skip to track 3 and the stranded connection reset: a superseded error, not reported.
T6  the 96 kHz request held, skip to track 3 (the app cancels the held open),
    hold ended: the proxy still delivers the OLD request, LMS answers it with
    track 3 and the open for track 3 may find no start. No STMn; track 3 must
    play from its start, position following the clock, to the end of the
    playlist. Prints whether the open lost its stream and what the app did.
T7  rapid skips on an album (several within a second, forward and back):
    LMS ends on the track last chosen, it plays, and no STMn was sent. Prints
    the re-requests sent and those dropped because a newer strm arrived.

The app must be running through the fault proxy (ports 9011/3491), with its
log streamed to a file at info level:

    xcrun simctl spawn "iPhone 17" log stream --level info \\
        --predicate 'subsystem == "com.lmsstream"' > /tmp/app.log &
    python3 scripts/smoke/targeted.py /tmp/app.log [T1 ...]

Track ids are lms-test's: TARGET_TRACKS (default 138,141,143: 25 s 44.1k,
20 s 96k, 20 s 44.1k), TARGET_LONG_TRACKS (102,141,143: 260 s 44.1k first).
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke   # noqa: E402
import outage  # noqa: E402
from smoke import CheckFailed  # noqa: E402

LOG = sys.argv[1] if len(sys.argv) > 1 else ""
REREQUEST = "asking LMS to stream the song again"
CANCELLED = "Cancelled the superseded stream open"
DROPPED = "Stream re-request dropped"
TRACKS = os.environ.get("TARGET_TRACKS", "138,141,143")   # 25 s 44.1k, 20 s 96k, 20 s 44.1k


def log_lines(since_offset):
    with open(LOG, errors="replace") as f:
        f.seek(since_offset)
        return f.read().splitlines()


def log_mark():
    return os.path.getsize(LOG)


def proxy_now():
    return json.loads(outage.fault("/requests?since=9e12"))["now"]


def streams_since(t):
    reply = json.loads(outage.fault(f"/requests?since={t}"))
    return [r for r in reply["requests"] if r["request"].startswith("GET /stream")]


def load(oracle):
    oracle.player_rpc(["stop"])
    time.sleep(2)
    oracle.player_rpc(["playlist", "repeat", 0])
    oracle.player_rpc(["playlist", "shuffle", 0])
    t0 = proxy_now()
    oracle.player_rpc(["playlistcontrol", "cmd:load", f"track_id:{TRACKS}"])
    return t0


def follow(oracle, seconds, until_stop=True):
    """Samples (wall, mode, index, time) every 0.5 s."""
    samples, start = [], time.time()
    while time.time() - start < seconds:
        s = oracle.status()
        samples.append((round(time.time() - start, 1), s["mode"], s["index"], round(s["time"], 1)))
        if until_stop and s["mode"] == "stop" and time.time() - start > 5:
            break
        time.sleep(0.5)
    return samples


def summary(samples):
    out, prev = [], None
    for w, mode, index, t in samples:
        if (mode, index) != prev:
            out.append(f"{w}s {mode} index {index} t={t}")
            prev = (mode, index)
    return "; ".join(out)


def played_seconds(samples, index):
    ts = [t for _, mode, i, t in samples if i == index and mode == "play"]
    return max(ts) if ts else 0.0


def advanced_from_zero(samples, index, need=14.0):
    """The track at `index` played from its start: first seen within 3 s of
    it, then position following the clock (no jump, no restart once past
    3 s) to at least `need` seconds. One late sample proves nothing."""
    run = [(w, t) for w, mode, i, t in samples if i == index and mode == "play"]
    if not run:
        raise CheckFailed(f"track index {index} never played")
    if run[0][1] > 3:
        raise CheckFailed(f"track index {index} first seen at {run[0][1]}s, not from its start")
    steps = 0
    for (w0, t0), (w1, t1) in zip(run, run[1:]):
        if t1 - t0 > (w1 - w0) + 1.5:
            raise CheckFailed(f"track index {index} jumped {t0}s -> {t1}s in {w1 - w0:.1f}s")
        if t0 > 3 and t1 < t0 - 0.5:
            raise CheckFailed(f"track index {index} went back {t0}s -> {t1}s")
        if t1 > t0:
            steps += 1
    if run[-1][1] < need or max(t for _, t in run) < need:
        raise CheckFailed(f"track index {index} reached only {max(t for _, t in run):.1f}s")
    if steps < need:
        raise CheckFailed(f"track index {index} advanced in only {steps} samples")


def show(lines, *needles):
    for line in lines:
        if any(n in line for n in needles):
            print("   app: " + line.split("] ", 1)[-1][-170:], flush=True)


def count(lines, needle):
    return sum(1 for line in lines if needle in line)


def t1(oracle):
    mark = log_mark()
    load(oracle)
    samples = follow(oracle, 110)
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    show(lines, "DEFERRING track start", "STARTING DEFERRED TRACK", "Deferred track started")
    for index, least in ((0, 18), (1, 14), (2, 14)):
        got = played_seconds(samples, index)
        if got < least:
            raise CheckFailed(f"track index {index} reached only {got:.1f}s (expected >= {least}s)")
    if samples[-1][1] != "stop":
        raise CheckFailed(f"playlist did not reach stop: {samples[-1]}")


LONG_TRACKS = os.environ.get("TARGET_LONG_TRACKS", "102,141,143")   # 260 s 44.1k, 20 s 96k, 20 s 44.1k


def stamp(line):
    """Seconds of the day from a log stream line."""
    try:
        h, m, sec = line.split(" ")[1].split("-")[0].split(":")
        return int(h) * 3600 + int(m) * 60 + float(sec)
    except (IndexError, ValueError):
        return None


def wait_log(mark, needle, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        hits = [line for line in log_lines(mark) if needle in line]
        if hits:
            return hits[0]
        time.sleep(0.05)
    raise CheckFailed(f"no {needle!r} in the app log within {timeout}s")


def near_the_end(oracle):
    """The long song playing 50 s before its end, its stream fully delivered."""
    oracle.player_rpc(["stop"])
    time.sleep(2)
    oracle.player_rpc(["playlist", "repeat", 0])
    oracle.player_rpc(["playlist", "shuffle", 0])
    oracle.player_rpc(["playlistcontrol", "cmd:load", f"track_id:{LONG_TRACKS}"])
    oracle.wait_until_advancing(timeout=15)
    oracle.player_rpc(["time", f"{oracle.status()['duration'] - 50:.0f}"])
    time.sleep(1.5)
    deadline = time.time() + 15
    while any(c["request"].startswith("GET /stream") for c in json.loads(outage.fault("/status"))["connections"]):
        if time.time() > deadline:
            raise CheckFailed("the long song's stream is still being delivered 15s after the seek")
        time.sleep(0.2)
    return log_mark(), proxy_now()


def open_times(lines):
    """(start, end, outcome) of each decoder open in the log lines."""
    out, started = [], None
    for line in lines:
        if "Starting decoder for" in line:
            started = stamp(line)
        elif started is not None and ("Decoder created:" in line or "Decoder stream creation failed" in line):
            out.append((round(stamp(line) - started, 2), line.split("] ", 1)[-1].strip()[-45:]))
            started = None
    return out


def end_of_playlist(oracle, mark, samples, last_index=2):
    if played_seconds(samples, last_index) < 14:
        raise CheckFailed(f"track index {last_index} reached only {played_seconds(samples, last_index):.1f}s")
    if samples[-1][1] != "stop":
        raise CheckFailed(f"playlist did not reach stop: {samples[-1]}")
    after = follow(oracle, 12, until_stop=False)
    if any(mode == "play" for _, mode, _, _ in after):
        raise CheckFailed(f"playback started again after the end: {summary(after)}")


def t2(oracle):
    mark, _ = near_the_end(oracle)
    outage.fault("/outage?secs=90&after=resume&scope=http&new=hold")
    wait_log(mark, "sending STMd", 45)
    time.sleep(6)
    outage.fault("/end")
    samples = follow(oracle, 120)
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    print(f"   decoder opens (seconds, outcome): {open_times(lines)}", flush=True)
    show(lines, "DEFERRING track start", "STARTING DEFERRED TRACK", "Deferred track started", "Buffer stalled mid-track")
    opens = open_times(lines)
    if not opens or opens[0][0] < 4:
        raise CheckFailed("the 96 kHz open was not delayed")
    if played_seconds(samples, 1) < 14:
        raise CheckFailed(f"the 96 kHz track reached only {played_seconds(samples, 1):.1f}s")
    end_of_playlist(oracle, mark, samples)


def t3(oracle):
    mark, _ = near_the_end(oracle)
    outage.fault("/shape?kbps=1")
    wait_log(mark, "sending STMd", 45)
    time.sleep(0.8)
    print("   … skip to track 3 while the 96 kHz stream's answer is slowed", flush=True)
    oracle.player_rpc(["playlist", "index", 2])
    time.sleep(0.4)
    outage.fault("/shape?kbps=0")
    samples = follow(oracle, 90)
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    print(f"   decoder opens (seconds, outcome): {open_times(lines)}", flush=True)
    show(lines, "DEFERRING track start", "uperseded", "STARTING DEFERRED TRACK", "Deferred track started",
         "Decoder stream creation failed", "Stream open failed")
    if played_seconds(samples, 1) > 0:
        raise CheckFailed("LMS showed the skipped track playing")
    end_of_playlist(oracle, mark, samples)
    lines = log_lines(mark)
    for needle in ("STARTING DEFERRED TRACK", "Deferred track started"):
        if count(lines, needle):
            raise CheckFailed(f"app log has {needle!r}: the skipped track was started")
    # The skip cancels the open (BASS_StreamCancel, bd 92bz.30); one that had
    # already returned its 96 kHz stream is dropped by the generation guard.
    if not count(lines, "Deferred start superseded") and not count(lines, CANCELLED):
        raise CheckFailed("the 96 kHz open was neither cancelled nor dropped as superseded "
                          "(no 'Deferred start superseded', no cancel in the app log): this run did not reach the case")


def t4(oracle):
    mark, _ = near_the_end(oracle)
    outage.fault("/strand?path=/stream&count=1")
    wait_log(mark, "sending STMd", 45)
    try:
        wait_log(mark, "Stream open failed", 25)
        samples = follow(oracle, 110)
    finally:
        outage.fault("/kill?scope=http")
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    print(f"   decoder opens (seconds, outcome): {open_times(lines)}", flush=True)
    show(lines, "Decoder stream creation failed", "Stream open failed", "sending STMn")
    end_of_playlist(oracle, mark, samples)


def t5(oracle):
    mark, _ = near_the_end(oracle)
    outage.fault("/strand?path=/stream&count=1")
    wait_log(mark, "sending STMd", 45)
    time.sleep(2)
    print("   … skip to track 3 while track 2's request is stranded, then reset it", flush=True)
    oracle.player_rpc(["playlist", "index", 2])
    time.sleep(1.5)
    outage.fault("/kill?scope=http")
    samples = follow(oracle, 90)
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    print(f"   decoder opens (seconds, outcome): {open_times(lines)}", flush=True)
    show(lines, "Decoder stream creation failed", "Stream open failed", "sending STMn", "superseded")
    if not count(lines, "Decoder stream creation failed"):
        raise CheckFailed("track 2's open did not fail (no superseded error to drop)")
    if count(lines, "Stream open failed") or count(lines, "sending STMn"):
        raise CheckFailed("the superseded error was reported to LMS")
    if played_seconds(samples, 1) > 0:
        raise CheckFailed("LMS showed the skipped track playing")
    end_of_playlist(oracle, mark, samples)


def t6(oracle):
    mark, _ = near_the_end(oracle)
    outage.fault("/outage?secs=90&after=resume&scope=http&new=hold")
    wait_log(mark, "sending STMd", 45)
    time.sleep(2)
    print("   … skip to track 3 while track 2's request is held (it has not reached LMS)", flush=True)
    oracle.player_rpc(["playlist", "index", 2])
    time.sleep(4)
    outage.fault("/end")
    samples = follow(oracle, 60)
    print("   " + summary(samples), flush=True)
    lines = log_lines(mark)
    print(f"   decoder opens (seconds, outcome): {open_times(lines)}", flush=True)
    show(lines, "Decoder created", "uperseded", "Decoder stream creation failed", "Stream open failed", "sending STMn",
         REREQUEST)
    if played_seconds(samples, 1) > 0:
        raise CheckFailed("LMS showed the skipped track playing")
    if count(lines, "sending STMn"):
        raise CheckFailed("STMn was sent for a playable track")
    advanced_from_zero(samples, 2)
    end_of_playlist(oracle, mark, samples)
    # 41 = BASS_ERROR_FILEFORM on the open for track 3; a cancelled open is 51.
    failed, asked = count(lines, "Decoder stream creation failed: 41"), count(lines, REREQUEST)
    print(f"   track 3's open lost its stream: {'yes' if failed else 'no'}; "
          f"cancelled opens {count(lines, CANCELLED)}, re-requests {asked}", flush=True)


# (start index, [(playlist index argument, seconds to wait after it)]): several within a second.
SKIP_ROUNDS = [
    (1, [("+1", 0.15), ("+1", 0.15), ("+1", 0)]),
    (4, [("-1", 0.1), ("-1", 0.1), ("-1", 0)]),
    (1, [("+1", 0.05), ("-1", 0.05), ("+1", 0.05), ("+1", 0)]),
    (2, [("+1", 0.25), ("+1", 0.25), ("-1", 0.25), ("-1", 0.25), ("+1", 0)]),
    (0, [(3, 0), (1, 0), (4, 0), (2, 0)]),
    (3, [("-1", 0), ("-1", 0), ("+1", 0), ("-1", 0), ("+1", 0), ("+1", 0)]),
    (2, [("+1", 0.4), ("-1", 0.4), ("+1", 0.4), ("-1", 0)]),
    (1, [(1, 0.02), (1, 0.02), ("+1", 0.02), (1, 0)]),
]


def press(oracle, move):
    """One `playlist index` command, sent once: the oracle's rpc() asks again
    after a garbled reply, and LMS has then taken a relative skip twice."""
    try:
        oracle._rpc_once(["playlist", "index", move], oracle.player_id)
    except ValueError:
        pass   # a reply that is not JSON: the command itself was taken
    except OSError as e:
        if "unexpected JSON-RPC reply" not in str(e):
            raise


def t7(oracle):
    album_id = smoke.pick_album(oracle)
    smoke.load_album(oracle, album_id)
    oracle.player_rpc(["playlist", "repeat", 0])
    oracle.player_rpc(["playlist", "shuffle", 0])
    tracks = oracle.status()["tracks"]
    if tracks < 6:
        raise CheckFailed(f"album {album_id} has {tracks} tracks, the rounds need 6")
    rerequests = 0
    for number, (start, moves) in enumerate(SKIP_ROUNDS, 1):
        oracle.player_rpc(["playlist", "index", start])
        oracle.assert_index(start)
        oracle.wait_until_advancing(timeout=15)
        mark, expected = log_mark(), start
        for move, pause in moves:
            press(oracle, move)
            expected = expected + int(move) if isinstance(move, str) else move
            if pause:
                time.sleep(pause)
        try:
            oracle.assert_index(expected)
            oracle.wait_until_advancing(timeout=15)
            oracle.assert_time_advancing(window=4.0)
            s = oracle.status()
            if s["index"] != expected:
                raise CheckFailed(f"playlist index moved to {s['index']} after the skips, expected {expected}")
        except CheckFailed as e:
            show(log_lines(mark), "Decoder stream creation failed", "Stream open failed", "sending STMn", REREQUEST)
            raise CheckFailed(f"round {number} {[m for m, _ in moves]} from {start}: {e}")
        lines = log_lines(mark)
        asked, dropped = count(lines, REREQUEST), count(lines, DROPPED)
        rerequests += asked
        print(f"   round {number}: {[m for m, _ in moves]} from {start} -> index {expected} playing"
              f"{f', {asked} re-request(s)' if asked else ''}{f', {dropped} dropped' if dropped else ''}", flush=True)
        if count(lines, "sending STMn"):
            show(lines, "Decoder stream creation failed", "Stream open failed", "sending STMn", REREQUEST)
            raise CheckFailed(f"round {number}: STMn was sent for a playable track")
    print(f"   {len(SKIP_ROUNDS)} rounds, {rerequests} stream re-request(s)", flush=True)


CHECKS = [("T1", "44.1k -> 96k -> 44.1k", t1), ("T2", "96k request held 6s", t2),
          ("T3", "skip during the slowed 96k open", t3), ("T4", "open error (current) advances", t4),
          ("T5", "open error superseded by a skip", t5), ("T6", "skip while the request is held", t6),
          ("T7", "rapid skips", t7)]


def main():
    if not os.path.isfile(LOG):
        print(__doc__)
        return 2
    selected = set(a.upper() for a in sys.argv[2:]) or {c[0] for c in CHECKS}
    outage.pin_simulator()   # the lane's simulator by UDID, never "booted"
    oracle = smoke.Oracle(smoke.LMS_HOST, smoke.LMS_PORT)
    oracle.use_curl = True   # LMS sometimes gzips a reply; urllib cannot read it
    oracle.discover(smoke.PLAYER_NAME)
    failed = 0
    for cid, label, fn in CHECKS:
        if cid not in selected:
            continue
        try:
            fn(oracle)
            result = "PASS"
        except CheckFailed as e:
            result, failed = f"FAIL — {e}", failed + 1
        except Exception as e:
            import traceback
            traceback.print_exc()
            result, failed = f"FAIL — {type(e).__name__}: {e}", failed + 1
        finally:
            outage.fault("/end")
            outage.fault("/shape?kbps=0")
        print(f"{cid} {label:<30} {result}", flush=True)
        time.sleep(4)
    oracle.player_rpc(["stop"])
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
