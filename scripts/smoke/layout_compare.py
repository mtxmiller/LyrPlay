#!/usr/bin/env python3
"""Compare two Material layout runs (scripts/smoke/layout.sh).

    layout_compare.py build/layout/baseline build/layout/after [--pixels]

For every simulator and step in both runs it prints each measurement that
differs. With --pixels it also compares the screenshots (needs Pillow) and
writes a diff picture next to the second run's screenshot when more than
0.1 % of the pixels differ. Exit code 1 when anything differs.

Keys in IGNORED are expected to change between runs.
"""
import json
import os
import sys

IGNORED = {"seq"}


def flatten(value, prefix=""):
    if isinstance(value, dict):
        out = {}
        for key, item in value.items():
            if key in IGNORED:
                continue
            out.update(flatten(item, f"{prefix}{key}."))
        return out
    return {prefix.rstrip("."): value}


def compare_pixels(a, b):
    from PIL import Image, ImageChops
    one, two = Image.open(a).convert("RGB"), Image.open(b).convert("RGB")
    if one.size != two.size:
        return f"size {one.size} -> {two.size}"
    diff = ImageChops.difference(one, two).convert("L").point(lambda p: 255 if p > 24 else 0)
    changed = sum(1 for p in diff.getdata() if p) / (one.size[0] * one.size[1])
    if changed > 0.001:
        box = diff.getbbox()
        diff.save(b.replace(".png", ".diff.png"))
        return f"{changed:.2%} of pixels differ, inside {box}"
    return None


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    pixels = "--pixels" in sys.argv
    if len(args) != 2:
        sys.exit(__doc__)
    base, after = args
    differences = 0
    devices = sorted(d for d in os.listdir(base) if os.path.isfile(os.path.join(base, d, "results.json")))
    for device in devices:
        other = os.path.join(after, device, "results.json")
        if not os.path.isfile(other):
            print(f"{device}: missing in {after}")
            differences += 1
            continue
        one = json.load(open(os.path.join(base, device, "results.json")))
        two = json.load(open(other))
        steps = one.get("_order", [])
        if steps != two.get("_order", []):
            print(f"{device}: steps differ: {steps} vs {two.get('_order')}")
            differences += 1
        clean = True
        for step in steps:
            a, b = flatten(one.get(step, {})), flatten(two.get(step, {}))
            for key in sorted(set(a) | set(b)):
                if a.get(key) != b.get(key):
                    print(f"{device} / {step} / {key}: {a.get(key)!r} -> {b.get(key)!r}")
                    differences += 1
                    clean = False
            if pixels:
                pa, pb = (os.path.join(d, device, f"{step}.png") for d in (base, after))
                if os.path.isfile(pa) and os.path.isfile(pb):
                    note = compare_pixels(pa, pb)
                    if note:
                        print(f"{device} / {step} / screenshot: {note}")
                        differences += 1
                        clean = False
        if clean:
            print(f"{device}: {len(steps)} steps, no differences")
    sys.exit(1 if differences else 0)


if __name__ == "__main__":
    main()
