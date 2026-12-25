#!/usr/bin/env python3
"""Which app binary is the rig testing, and is it this checkout's build?

Several git worktrees share one Mac and one simulator. On 2026-12-24 two rig
sessions certified another branch's build: the DerivedData folder was shared,
and the simulator runs whatever was installed last. So:

  * every checkout builds into its own DerivedData folder (`dd` below);
  * run.sh records each build it makes, by the binary's fingerprint, with the
    checkout, commit and source state it was built from (`stamp`);
  * smoke.py / outage.py print at start what is installed in the simulator and
    warn loudly when that is not a build of this checkout as it is now (`report`).

    appinfo.py dd [name]              this checkout's DerivedData folder (name: smoke, layout;
                                      default: the lane's, smoke or smoke-lane2)
    appinfo.py stamp <.app>           record a build run.sh just made from this checkout
    appinfo.py stamp --prebuilt <.app>   record an explicit LYRPLAY_APP_PATH bundle (source unknown)
    appinfo.py report [simulator]     what is installed, and whether it matches (default: the lane's simulator)

The source state ignores scripts/, docs/ and *.md: editing the rig does not
make an app build stale.
"""
import glob
import hashlib
import json
import os
import subprocess
import sys
import time

BUNDLE_ID = "elm.LMS-StreamTest"
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DERIVED = os.path.expanduser("~/Library/Developer/Xcode/DerivedData")
STAMPS = os.path.join(DERIVED, "LyrPlay-smoke-stamps")
# What does not end up in the app.
NOT_APP = [":(exclude)scripts", ":(exclude)docs", ":(exclude)*.md", ":(exclude).claude",
           ":(exclude).beads", ":(exclude).github"]


def default_dd(root=ROOT, name="smoke"):
    """Outside the repo (iCloud's Finder metadata under Documents/ breaks
    codesign), and one per checkout: the folder name carries the checkout's
    path, so two worktrees never build over each other."""
    tag = hashlib.sha1(os.path.realpath(root).encode()).hexdigest()[:8]
    return os.path.join(DERIVED, f"LyrPlay-{name}-{os.path.basename(root)[:40]}-{tag}")


def git(root, *args):
    r = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise OSError(f"git {' '.join(args[:2])} failed: {r.stderr.strip()[:200]}")
    return r.stdout


def source_state(root=ROOT):
    """The checkout as the compiler sees it: commit, whether app files differ
    from it, and one hash over tracked content, uncommitted changes and
    untracked files (all without scripts/docs)."""
    try:
        sha = git(root, "rev-parse", "--short", "HEAD").strip()
        dirty = bool(git(root, "status", "--porcelain", "--", ".", *NOT_APP).strip())
        h = hashlib.sha256()
        h.update(git(root, "ls-files", "-s", "--", ".", *NOT_APP).encode())
        h.update(git(root, "diff", "--", ".", *NOT_APP).encode("utf-8", "replace"))
        for name in git(root, "ls-files", "-o", "--exclude-standard", "--", ".", *NOT_APP).splitlines():
            path = os.path.join(root, name)
            h.update(f"{name}:{os.path.getsize(path) if os.path.isfile(path) else 0}\n".encode())
        return {"root": os.path.realpath(root), "sha": sha, "dirty": dirty, "src": h.hexdigest()[:16]}
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"root": os.path.realpath(root), "sha": "?", "dirty": False, "src": f"unknown ({e})"}


def fingerprint(app):
    """The app's own code: its executable and the debug dylib Xcode splits it
    into. `simctl install` copies them unchanged, so the installed app and the
    build it came from have the same fingerprint."""
    name = os.path.splitext(os.path.basename(app.rstrip("/")))[0]
    files = sorted(set([os.path.join(app, name)] + glob.glob(os.path.join(app, "*.dylib"))))
    h = hashlib.sha256()
    found = False
    for path in files:
        if os.path.isfile(path):
            found = True
            h.update(os.path.basename(path).encode())
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
    return h.hexdigest()[:24] if found else None


def stamp(app, prebuilt=False):
    fp = fingerprint(app)
    if fp is None:
        raise SystemExit(f"no executable in {app}")
    os.makedirs(STAMPS, exist_ok=True)
    path = os.path.join(STAMPS, fp + ".json")
    if prebuilt:
        if os.path.exists(path):   # a rig build of some checkout: its record says more
            return path
        record = {"app": os.path.realpath(app), "prebuilt": True}
    else:
        record = dict(source_state(), app=os.path.realpath(app))
    record["at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    with open(path + ".tmp", "w") as f:
        json.dump(record, f, indent=1)
    os.replace(path + ".tmp", path)
    for old in glob.glob(os.path.join(STAMPS, "*.json")):   # records of builds long gone
        if time.time() - os.path.getmtime(old) > 30 * 86400:
            os.remove(old)
    return path


def loud(lines):
    bar = "!" * 78
    print("\n".join([bar] + [f"!! {line}" for line in lines] + [bar]), flush=True)


def report(sim="booted"):
    """Print the binary under test; True when it is this checkout's build of
    the source as it is now. Never raises: a rig that can't tell says so."""
    now = source_state()
    here = f"{now['root']} @ {now['sha']}{' + uncommitted app changes' if now['dirty'] else ''}"
    try:
        r = subprocess.run(["xcrun", "simctl", "get_app_container", sim, BUNDLE_ID, "app"],
                           capture_output=True, text=True, timeout=30)
        installed = r.stdout.strip() if r.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        installed = None
    fp = fingerprint(installed) if installed else None
    if fp is None:
        loud([f"APP UNDER TEST UNKNOWN: {BUNDLE_ID} is not installed in simulator {sim!r} (or simctl failed).",
              f"This checkout: {here}"])
        return False
    try:
        with open(os.path.join(STAMPS, fp + ".json")) as f:
            built = json.load(f)
    except (OSError, ValueError):
        built = None
    if built is None:
        print(f"app under test: {installed}", flush=True)
        loud(["THE INSTALLED APP IS NOT A BUILD THE RIG MADE (no record of this binary):",
              "installed by Xcode, a UI test run or another tool. Results say nothing about",
              f"this checkout ({here}). Run scripts/smoke/run.sh first."])
        return False
    if built.get("prebuilt"):
        print(f"app under test: {built['app']} (LYRPLAY_APP_PATH, installed {built['at']}); "
              f"built from: unknown — not checked against this checkout ({here})", flush=True)
        return False
    was = f"{built['root']} @ {built['sha']}{' + uncommitted app changes' if built.get('dirty') else ''}"
    print(f"app under test: {built['app']}\n"
          f"    built from: {was} ({built['at']})", flush=True)
    if built["root"] != now["root"]:
        loud(["THE INSTALLED APP WAS BUILT FROM ANOTHER CHECKOUT:",
              f"    installed: {was}",
              f"    this checkout: {here}",
              "Results say nothing about this checkout. Run scripts/smoke/run.sh from here first."])
        return False
    if built["src"] != now["src"]:
        loud(["THE INSTALLED APP IS OLDER THAN THIS CHECKOUT'S APP SOURCE:",
              f"    installed: built @ {built['sha']}{' + uncommitted app changes' if built.get('dirty') else ''} ({built['at']})",
              f"    now:       {here}",
              "Run scripts/smoke/run.sh to build and install the current source."])
        return False
    return True


def main(argv):
    if argv[:1] == ["dd"]:
        # No name: this lane's build folder (lane 1: "smoke", as before lanes).
        import lane
        print(default_dd(name=argv[1] if len(argv) > 1 else lane.resolve()["dd"]))
    elif argv[:1] == ["stamp"] and len(argv) in (2, 3):
        stamp(argv[-1], prebuilt="--prebuilt" in argv[1:-1])
    elif argv[:1] == ["report"]:
        import lane   # no simulator named: this lane's, by UDID (two lanes = two booted simulators)
        return 0 if report(argv[1] if len(argv) > 1 else lane.udid()) else 3
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
