# Playback Smoke-Test Harness — LMS Server as Test Oracle

**Status**: v0 implemented (this directory). bd epic `LMS_StreamTest-6b1`; v1
(OSLog correlation) and v2 (lifecycle/device scenarios) tracked as children.

## Why

Manual listening is the verification bottleneck for this project. But LyrPlay is a
SlimProto client of an *observable server*: nearly every playback behavior is mirrored
in LMS state that is queryable over JSON-RPC. A healthy audio pipeline shows up as
machine-checkable signals — no ears, no audio capture:

- the player is registered and `connected`
- `mode` is `play`
- `time` advances monotonically at ~1x wall clock
- `playlist_cur_index` changes at the expected track boundary, not early or late

Historical shipped bugs map directly onto these signals:

| Bug class | Oracle signal that catches it |
|---|---|
| Gapless early-jump (LMS_StreamTest-sfk) | index advances tens of seconds before the boundary |
| Silent playback after interruption (u7h) | `mode == play` but `time` frozen (stall watchdog) |
| Recovery lands at wrong track/position | post-recovery `playlist_cur_index`/`time` ≠ saved values (v2) |
| Player never reconnects | player absent from `serverstatus.players_loop` |

What the oracle **cannot** catch: audible glitches (clicks at gapless seams, 100ms
audio bursts), CarPlay hardware behavior, real phone-call interruptions. Those stay
human-verified.

## Usage

```bash
scripts/smoke/run.sh             # build, boot sim, launch app, all scenarios
scripts/smoke/run.sh S1 S5       # a subset, in the order named
python3 scripts/smoke/smoke.py   # scenarios only (app already running)
python3 scripts/smoke/smoke.py --fresh S5        # relaunch the app before each scenario
python3 scripts/smoke/test_rig.py                # the rig's own self-test (no simulator, no LMS)
```

`run.sh` builds the iOS app (incremental, cached DerivedData), boots the
simulator, pre-seeds UserDefaults so the app launches already configured
against the test server, and runs the scenarios. Exit nonzero on any failure.

### Which build is under test

Several git worktrees share this Mac and its simulator, and the simulator
runs whatever was installed last. Three things keep a session from certifying
another branch's build (it happened twice on 2026-12-24):

- **One build folder per checkout**:
  `~/Library/Developer/Xcode/DerivedData/LyrPlay-smoke-<checkout folder>-<hash of its path>`
  (`python3 scripts/smoke/appinfo.py dd` prints it). Outside the repo on
  purpose: under `Documents/` iCloud's Finder metadata breaks codesign.
  `LYRPLAY_SMOKE_DD` overrides the folder; `LYRPLAY_APP_PATH` tests a prebuilt
  `.app` and skips the build.
- **Every build is recorded** (`appinfo.py stamp`, called by `run.sh`): the
  binary's fingerprint with the checkout, commit and source state it was
  built from.
- **`smoke.py` and `outage.py` print the binary under test at start**: the
  build's path, the checkout and short SHA it was built from. They warn in a
  `!!!!` box when the app installed in the simulator was built from another
  checkout, is older than this checkout's app source (commits or uncommitted
  changes outside `scripts/`, `docs/` and `*.md`), or is not a rig build at
  all. A warning means the results say nothing about this checkout: run
  `run.sh` again. A `LYRPLAY_APP_PATH` bundle is named as such and not checked.

The simulator is shared: hold `/tmp/lyrplay-xcodebuild.lock` for a rig run
(`lockf -k /tmp/lyrplay-xcodebuild.lock scripts/smoke/run.sh …`; lane 2 has
its own simulator and lock, see "Two lanes"), start every
session with `run.sh` (another worktree may have installed its build since),
and let go of the lock between sessions.

### Two lanes

Two workers can run rig scenarios at the same time, one **lane** each.
`LYRPLAY_LANE=1` (the default) is the rig exactly as described everywhere
else in this file; `LYRPLAY_LANE=2` is a second, independent set of
everything a run needs to itself. `lane.py` holds the table and resolves it
for `run.sh`, `smoke.py`, `outage.py`, `targeted.py` and `appinfo.py`.

| | lane 1 (default) | lane 2 |
|---|---|---|
| simulator | `iPhone 17` | `LyrPlay Rig 2` (iPhone 17, newest runtime; `lane.py setup` creates it) |
| lock file (`lockf -k`) | `/tmp/lyrplay-xcodebuild.lock` | `/tmp/lyrplay-rig-lane2.lock` |
| player name on LMS | `SmokeTest Player` | `SmokeTest Player 2` |
| fault proxy on ser5 (web / SlimProto / control) | 9011 / 3491 / 9099 | 9012 / 3492 / 9097 |
| build folder | `LyrPlay-smoke-<checkout>-<hash>` | `LyrPlay-smoke-lane2-<checkout>-<hash>` |
| fake sync player (P8) | `02:00:00:00:99:98`, `/tmp/fakeplayer.py` | `02:00:00:00:99:97`, `/tmp/fakeplayer-lane2.py` |
| screenshots (`LYRPLAY_SHOT_DIR`) | `/tmp` | `/tmp/lyrplay-lane2` |
| live app log (`lane.py app-log`) | `/tmp/app.log` | `/tmp/lyrplay-lane2-app.log` |

Both lanes use the same LMS (`lms-test`, 9010 / 3490): the oracle of each
lane finds its own player by name and only reads and drives that player. The
app makes up its MAC per install, so the second simulator is a second player.
(9021 / 3501 / 9098 is the proxy in front of `lms-test2`: not a lane.)

```bash
export LYRPLAY_LANE=2 LYRPLAY_PROXY=1            # lane 2, the app through lane 2's proxy
LOCK="$(python3 scripts/smoke/lane.py lock)"     # /tmp/lyrplay-rig-lane2.lock
LYRPLAY_LAUNCH_ARGS="-Lifeboat 2" lockf -k "$LOCK" scripts/smoke/run.sh S1 S2 S3
LYRPLAY_LIFEBOAT=1 lockf -k "$LOCK" python3 scripts/smoke/outage.py O2
python3 scripts/smoke/lane.py                    # everything this lane resolves to
```

- `LYRPLAY_PROXY=1` sends the app through the lane's own proxy (lane 1:
  9011 / 3491). The explicit `LYRPLAY_APP_WEB_PORT` / `LYRPLAY_APP_SLIM_PORT`
  still work, but `lane.py` refuses a setting that points a lane at another
  lane's proxy, simulator, player name or fake player (and lane 2 at
  production's or `lms-test2`'s ports): with a shared proxy an outage in one
  lane cuts the other, and this lane's own outages would be no-ops.
- Every `simctl` call names the lane's simulator by UDID (`lane.py udid`),
  never `booted`: with two lanes two simulators are booted.
- Lane 2's proxy is one more `faultproxy.py` process on ser5. Start it once;
  it stays until ser5 restarts or it is killed:

  ```bash
  scp scripts/smoke/faultproxy.py ser5:/tmp/faultproxy-lane2.py
  ssh ser5 "$(LYRPLAY_LANE=2 python3 scripts/smoke/lane.py proxy)"
  curl -s http://192.168.1.8:9097/status                        # is it up?
  ssh ser5 'pkill -f "[p]ython3 /tmp/faultproxy-lane2\.py "'    # stop it (lane 2 idle)
  ```

  Its log is `/tmp/faultproxy-lane2.log` on ser5.
- The Mac (M4, 10 cores, 16 GB) carries two iPhone simulators and the Apple
  TV one. There is no lane 3. Unit suites keep their own simulator
  ("iPhone 17 Pro") and lock (`/tmp/lyrplay-unittest.lock`); a lane's first
  build is a full build, so start it when `uptime` shows the machine is not
  busy with one.
- `layout.sh` takes its simulator by name: hold the lock of the lane that
  simulator belongs to.

**What must never run while the other lane does.** Everything below looks
at, or changes, the whole server and not one player:

| What | Why | How it is kept apart |
|---|---|---|
| `outage.py P9` (transcoder leak) | counts every transcoder process in the `lms-test` container (`docker exec lms-test pgrep`): the other lane's songs are counted too | single-lane. P9 takes the other lane's lock file while it runs and fails at once when that lane is running (`smoke.whole_server`) |
| Server preferences: `prioritizeNative 0` for an Opus run, transcoding rules | both lanes' streams change format under them | by hand: only with both lane locks held, and put back before letting go |
| Library rescan / wipe, adding or removing test tracks (`LYRPLAY_MIXED_TRACKS`, `TARGET_TRACKS` are ids in this library) | album and track ids both lanes picked at start go stale; a scan slows every reply | no script does it; by hand only with both locks held |
| Restarting or reconfiguring the `lms-test` container, clearing all players (`client forget` for a player that is not the lane's) | drops the other lane's player and queue mid-scenario | no script does it; both locks held |
| Stopping or restarting a fault proxy | cuts that lane's app | only the lane's own, with that lane's lock held |
| A third player with a lane's name or MAC on `lms-test` (a device, a second simulator seeded as `SmokeTest Player`) | discovery is by name: the oracle would drive the wrong player | `lane.py` refuses the other lane's name; do not seed it by hand |

Safe side by side, each on its own player and proxy: S1–S6, O1–O43, P1–P8,
C1–C4, T1–T7. P8's fake sync player has a MAC, a name and a script file per
lane, and its cleanup kills only its own. What two lanes still share is the
LMS process itself (one Perl event loop) and the LMS host: a scenario that
measures LMS's own timing is as exposed to the other lane's load as it is to
any other player on that server.

The defaults point at the `lms-test` server on ser5 (web 9010, SlimProto 3490; demo library), so test players never land on the production LMS.

Env knobs (defaults): `LYRPLAY_LANE` (1), `LYRPLAY_PROXY` (unset; 1 = the app
goes through the lane's fault proxy), `LYRPLAY_LMS_HOST` (192.168.1.8), `LYRPLAY_LMS_PORT`
(9010), `LYRPLAY_SLIM_PORT` (3490), `LYRPLAY_SIM_NAME` (iPhone 17),
`LYRPLAY_PLAYER_NAME` (SmokeTest Player), `LYRPLAY_PLAYER_ID` (skips
discovery), `LYRPLAY_SOAK_SECONDS` (60), `LYRPLAY_APP_PATH` (prebuilt .app,
skips the build), `LYRPLAY_SMOKE_DD` (build folder), `LYRPLAY_BUILD_TIMEOUT`
(1800), `LYRPLAY_SCENARIO_TIMEOUT` (1200), `LYRPLAY_LAUNCH_ARGS` (also used
when a scenario or `--fresh` relaunches the app).

### Nothing waits forever

A driver once held the rig lock for 90 minutes: a bare `wait` in a shell
script also waited on a background `simctl spawn … log stream`, which never
ends. In the rig itself every external wait now has a limit:

- `run.sh` / `layout.sh`: each `xcodebuild` and `simctl` step runs under
  `limit <seconds>` (`limit.sh`; exit 142 and a `TIMED OUT` line).
- `smoke.py` / `outage.py`: every command goes through `smoke.run` (a
  deadline, and the command's whole process group is killed at it); JSON-RPC
  and the fault proxy have request timeouts; each scenario has a hard limit
  (`LYRPLAY_SCENARIO_TIMEOUT`), after which it is a FAIL and the run goes on.
- The app's live log (`.info` lines, which the simulator does not keep for
  `log show`): `--app-log <file>` on `smoke.py` / `outage.py`. The stream is
  killed when the script exits and ends by itself after two hours.

In a driver script of your own: never `wait` without a PID, never leave a
`log stream` in the background, and give the lock a command that ends.

## Scenarios — v0

Test content is selected from the server library at run time (no hardcoded
IDs): an album with ≥ 2 tracks, an opening track of 20–300s (true track order
via `sort:tracknum`), and at least one track ≥ 45s for the seek proof.

| ID | Scenario | Pass criteria |
|---|---|---|
| S1 | register & play | player discovered by name ≤ 30s; album loads; mode=play; time advancing at 1x ±0.15 after buffering settles |
| S2 | pause/resume | time frozen (±0.5s over 3s) while paused; single post-resume sample within [-0.5, +4.0]s of the pause position (catches restart-at-0; pause taken ≥ 5s in so the cases are distinguishable) |
| S3 | skip next/prev | index +1 with time restarting < 3s; index -1; advancing after |
| S4 | seek | **provable** forward jump: +25s from the playhead on a ≥ 45s track — bigger than natural playback can sweep within the 8s poll window, so a matched position proves the seek |
| S5 | gapless boundary | seek to duration−15 on track 0; index 0→1 within an effective **−4s/+10s** window of the boundary (tighter risks false fails from LMS server-side time interpolation; the sfk class fires ~30s early and is caught decisively); next track advancing after |
| S6 | stall soak | 60s (configurable) of mode=play with time at ~1x; track boundaries mid-window tolerated (bounded re-measure, max 3) |

Notes on intent vs. mechanics:

- **Stall watchdog** is not a background thread; it's `assert_time_advancing`,
  called explicitly in every scenario. A stall during an index-wait surfaces
  as that scenario's timeout instead.
- Scenarios share player state (the loaded album) for speed; `ensure_playing`
  re-establishes the baseline so any subset is still runnable. Named
  scenarios run in the order given (repeats allowed).
- JSON-RPC replies: the oracle asks for `Accept-Encoding: identity` and still
  reads a gzip body (LMS sent them unasked on 2026-12-24: `UnicodeDecodeError
  … 0x8b`); a reply that is not a JSON object is asked for once more and then
  fails the request, never the run. `outage.py` uses the same client.
- `wait_until_advancing` separates re-buffering after loads/jumps/seeks from
  genuine stalls — without it, the first measurement window after any stream
  restart reads ~0.5x and false-fails.

## Architecture

```
run.sh     — build (always; stale binaries must never get certified) into
             this checkout's own DerivedData, record the build (appinfo.py),
             boot sim (newest runtime for the device name),
             pre-seed UserDefaults (keys/types match SettingsManager.Keys),
             install + launch, then exec smoke.py
smoke.py   — Oracle (JSON-RPC client + assertion vocabulary),
             run / fresh_app / scenario_limit / --app-log (shared with outage.py),
             pick_album (runtime test-content selection),
             scenarios S1–S6, pass/fail table, exit code
appinfo.py — build folder per checkout, build records, the "app under test" check
lane.py    — rig lanes (LYRPLAY_LANE): simulator, lock, player, proxy ports per lane
limit.sh   — `limit <seconds> <command>` for the shell scripts
test_rig.py — self-test: gzip replies from a fake server, deadlines, arguments, lanes
```

Python 3 stdlib only; no new dependencies.

## Outage scenarios (O1–O43, P1–P9, C1–C4)

Network drops and offline playback (saved copies). `faultproxy.py` runs on
the host next to the test LMS and sits between the app and LMS: it freezes,
refuses, cuts or throttles the app's connections while the oracle talks to
LMS directly. `outage.py` holds the scenarios; its docstring has the table of
outages and pass criteria, `faultproxy.py`'s the control API (`:9099`).

```bash
export LYRPLAY_APP_WEB_PORT=9011 LYRPLAY_APP_SLIM_PORT=3491   # the app goes through the proxy (lane 1; any lane: LYRPLAY_PROXY=1)
LYRPLAY_LAUNCH_ARGS="-Lifeboat 2" scripts/smoke/run.sh        # build + smoke S1–S6
LYRPLAY_LIFEBOAT=1 python3 scripts/smoke/outage.py O1 O2 O3 O4 O6 O7 O8 O9 O10 O11 O12 O13 O14 O15 O16 O17 O18 O19 O20 O21 O22 O23 O24 O25 O26
LYRPLAY_LIFEBOAT=1 python3 scripts/smoke/outage.py P1 P2 P3 P4 P5 P6 P7 P8 P9
```

### Order independence

A result must not depend on what ran before. Before every scenario the
runner ends any outage, lifts the cap, waits for the player to be connected
and turns repeat, shuffle and sync off; each scenario then sets up the queue,
position, copies and plan it depends on itself. Three that used to depend on
their predecessor (all passed from a fresh launch):

- **O6** saved nothing under its 400 kbit/s cap when track 0's copy had been
  dropped (copies behind the playing song are): a FLAC stream takes that link
  and the downloads wait for it. It now saves the copies first on the open
  link, then seeks under the cap (a song with a complete copy only streams
  after a seek) and checks that a stream was open at the cut. The cap is
  400 kbit/s or 1.25× the song's bitrate, whichever is more.
- **C4** deleted the copies under the running app, whose download state
  (the song in flight, a hold, downloads given up for this launch) came from
  the scenarios before. It now quits the app, deletes them and starts it
  again.
- **P1** waited for track 1's copy but not for the app's plan. The app finds
  copies through the plan and plans again ~3 s after a queue change; after
  O32 (another queue, track 1 another song) the copy was there at once and
  the next song was decided against the old plan. P1 now waits until the
  plan (`Lifeboat/<server uuid>/plan.json`) holds the queue (`wait_for_plan`).

When in doubt about leftovers in the app itself: `--fresh` relaunches it
before every scenario, `--fresh=O6,C4` before those. To check an order, name
it: `outage.py P1 O32 P1 O6`.

Saved copies played online (bd 5syr): `P1`–`P9` (table in `outage.py`).
They count the app's `.default` log lines and the proxy's request log
(`/requests`: every HTTP request line the app sent, so a scenario can tell
which songs were streamed). P8 starts `fakeplayer.py` (a silent SlimProto
player) on the LMS host over ssh (`LYRPLAY_FAKE_HOST`, default ser5) for a
sync group; P9 counts transcoder processes in the `lms-test` container.
The fake reads and discards its stream: LMS feeds a sync group from one
source read, so a member that never reads stalls the group (LyrPlay sends
STMo after ~5 s). It starts a gapless next song as soon as the stream
arrives, so LMS's drift figures after a song change are not meaningful.

O5 (320 s) runs only when named. O25 needs a queue that mixes FLAC and MP3
songs: `LYRPLAY_MIXED_TRACKS=11,130,12,131,13,132` on the test LMS. Stream format for a run:
`-AudioFormat <integer>0</integer>` (MP3) or `<integer>2</integer>` (Opus);
the test LMS needs `prioritizeNative 0` for an Opus stream. The full run
takes about 2 hours. Design: wiki `Architecture/Offline Playback.md`.

## Two servers (H, D, F, L, P)

Saved copies belong to the LMS they were downloaded from (bd 92bz.3): the
app keeps them in `Caches/Lifeboat/<server uuid>/` (downloads in flight in
`Lifeboat/staging/`; which LMS was verified at which address in
`Lifeboat/addresses.json`), and `outage.py` looks in the folder of the LMS
under test. The app's log names a server by the first 8 characters of its uuid. `two_servers.py` checks that with a second LMS whose track ids overlap
the first one's with other songs: `lms-test2` on the same host (web 9020,
SlimProto 3500; 40 generated tracks, titles "S2 …"), behind its own fault
proxy:

```bash
# once, on the LMS host (next to the first proxy, which stays as it is):
python3 faultproxy.py --web 9021:9020 --slim 3501:3500 --ctl 9098
# then, with the rig lock:
export LYRPLAY_LAUNCH_ARGS="-Lifeboat 2 -AudioFormat <integer>2</integer>"
LYRPLAY_APP_PATH=<this build's .app> LYRPLAY_BASE_APP=<a build from before the per-server folders> \
    python3 scripts/smoke/two_servers.py H D F L P R B X U
```

H: one LMS at two addresses (direct, then through its proxy) shares one
folder and fetches nothing again. D: Settings changed to the other LMS: the
first one's folder is deleted, the same track ids play the other server's
songs, a cut plays nothing of the first. F: the other LMS as backup: after a
failover it plays its own songs, the primary's folder is kept, never
exposed, and plays again after failing back. In D and F a copy that plays on
the second server is proven to be its own (in its folder, written after the
switch and before it played, as long as that server's song; needs `ffprobe`).
L: copies saved by the base build are deleted by the build under test, not
moved into a server's folder: its first launch, with no network, plays
nothing, and the queue is downloaded again once the server is verified.
P: paused, both servers cut with the other LMS as backup: automatic failover
moves Settings to the backup without connecting, the copies exposed do not
change, and Play plays the session's saved copies; then the same from a cold
launch (nothing connected this launch, "Play saved music").
The saved position (part 4): R, B and X pause each server at a place of its
own (lms-test on track 2, lms-test2 on track 0) and check that every launch,
background/foreground, 40 s freeze (SIGSTOP: LMS drops the player, the app
reconnects and jumps) and Play leaves or puts each server at ITS place. R:
the app pointed at one server, the other, and back. B: failover to the other
LMS and back; Play on the backup continues the backup's song, Play back on
the primary the primary's. X: one address (a forwarder the script starts on
this Mac, 127.0.0.1:19031/13531) that leads to lms-test, then lms-test2,
then lms-test again. U: lms-test paused at its place, then reached at an
address the app has no record of (a forwarder on 127.0.0.1:19032/13532) that
answers the identity question with 401: no jump goes out while it refuses,
the position is kept, and once it answers the app restores it there. In R, B
and X a server gets at most one jump of its own per step (none when the
paused stream is still on the server, and none on a live foreground).
The script's docstring has the pass criteria. It switches
servers by preferences and a relaunch, or by the app's own failover; it leaves
the app on lms-test direct.

## Targeted checks (T1–T7)

`targeted.py` drives the decoder's open and supersede paths, which the
scenarios above only reach by luck: a sample-rate change at a gapless
boundary, a stream request held, slowed or stranded by the fault proxy, a skip
while that request is in flight, and rapid skips. Besides LMS's state it reads
the app's log (info level), so it needs the log streamed to a file. Its
docstring has the table. Track ids are lms-test's (`TARGET_TRACKS`,
`TARGET_LONG_TRACKS`).

```bash
export LYRPLAY_APP_WEB_PORT=9011 LYRPLAY_APP_SLIM_PORT=3491
LYRPLAY_LAUNCH_ARGS="-Lifeboat 0" scripts/smoke/run.sh S1
xcrun simctl spawn "iPhone 17" log stream --level info \
    --predicate 'subsystem == "com.lmsstream"' > /tmp/app.log &
python3 scripts/smoke/targeted.py /tmp/app.log            # all
python3 scripts/smoke/targeted.py /tmp/app.log T6 T7      # a subset
```

On lane 2 (`LYRPLAY_LANE=2 LYRPLAY_PROXY=1` exported, no port exports): the
simulator is `"$(python3 scripts/smoke/lane.py udid)"` and the log file
`"$(python3 scripts/smoke/lane.py app-log)"`.

T6 is the case behind bd 92bz.30: LMS serves a player's stream to whichever
`/stream` connection asks (the request names the player, not the song), so a
superseded request that reaches LMS after the next `strm` takes the start of
the new song, and the open for that `strm` gets what is left. The app cancels
a superseded open (`BASS_StreamCancel`), which closes its socket but cannot
recall a request already sent; when the open for the current `strm` still
finds no start, the app checks `status` and asks LMS for the stream again
(`time +0`) instead of reporting STMn. T6 passes on what LMS shows (track 3
from its start, position following the clock, no STMn), whichever way the
app got there, and prints which. T7 (rapid skips) and S3 from a fresh launch
reach the same case without the proxy's help now and then (S3: 2 of 10
launches before the fix).

Not covered: a `time +0` POST delayed on its own while the user skips again.
The proxy holds connections by kind or path, not one JSON-RPC request by its
body, and what it holds it still delivers after the client has closed.

## Roadmap

- **v1 — log correlation** (`LMS_StreamTest-6b1.2`): stream OSLog (subsystem
  `com.lmsstream`) during scenarios; dump tail on failure; assert no
  error-level audio logs during passing scenarios.
- **v2 — lifecycle & device** (`LMS_StreamTest-6b1.3`): background >45s
  recovery, route change, interruption. Simulator can background the app;
  lock screen and real interruptions need a USB device (wiki:
  `Setup/iPhone Build Workflow.md`). Recovery assertions: post-recovery
  `playlist_cur_index`/`time` match saved pre-background values
  (`performPlaylistRecovery()` end-to-end).
