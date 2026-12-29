#!/usr/bin/env python3
"""Reads the on and off blocks of SP_DEPTH_DRAW=ab or SP_COLOR_DRAW=ab (shims/metal/spdepthdraw.m, spcolordraw.m) out of
a console log:

    scripts/depthdraw.py <spconsole.log>

Each line of the log is four blocks of a second, on, off, off, on, so that what drifts through them (heat, the scene)
weighs on both alike. Prints the median of their differences, on less off, with a 95% interval (a bootstrap), over all of
them and by the phone's thermal state: GPU ms a frame, then ms from frame to frame. Below 0 is a saving.
"""
import argparse, collections, random, re, statistics

LINE = re.compile(r"(?:depth|color)draw: ab (\d+): gpu on (\S+) (\S+) off (\S+) (\S+) frame on (\S+) (\S+) off (\S+) (\S+) ms, frames (\d+) (\d+) (\d+) (\d+), heat (\d+), copies (.*)")
HEAT = ["nominal", "fair", "serious", "critical"]
ENOUGH = 30  # of a block's 45 counted frames


def read(path):
    """[(heat, gpu on - off, frame on - off, gpu off)], how many were left out, and the ways the copies went."""
    kept, left, ways = [], 0, collections.Counter()
    with open(path, errors="replace") as f:
        for line in f:
            m = LINE.search(line)
            if not m:
                continue
            for way, n in re.findall(r"([a-z][^,()]*?) (\d+)(?: \(last [^)]*\))?(?:, |$)", m[15].strip()):
                ways[way] += int(n)
            v = [float(x) for x in m.groups()[1:9]]
            if min(int(x) for x in m.groups()[9:13]) < ENOUGH or min(v) <= 0 or "drawn" not in m[15]:
                left += 1  # away, or frames without such a copy: nothing to compare
                continue
            kept.append((int(m[14]), (v[0] + v[1] - v[2] - v[3]) / 2, (v[4] + v[5] - v[6] - v[7]) / 2, (v[2] + v[3]) / 2))
    return kept, left, ways


def middle(v):
    r = random.Random(1)
    b = sorted(statistics.median(r.choices(v, k=len(v))) for _ in range(2000))
    return f"{statistics.median(v):+.3f} ({b[50]:+.3f} to {b[1949]:+.3f})"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("log")
    kept, left, ways = read(p.parse_args().log)
    print(f"{len(kept)} fours of blocks compared, {left} left out (few frames, or none with the copy)")
    if not ways["drawn"]:
        print("NOTHING WAS DRAWN: this session compares nothing. Why is in the copies below, and in the log's \"NOTHING IS DRAWN\" line")
    print("copies: " + (", ".join(f"{w} {n}" for w, n in ways.most_common()) or "none"))
    for name, rows in [("all", kept)] + [(HEAT[min(h, 3)], [k for k in kept if k[0] == h]) for h in sorted({k[0] for k in kept})]:
        if len(rows) < 5:
            print(f"  {name:<9}{len(rows):4}  too few")
            continue
        print(f"  {name:<9}{len(rows):4}  GPU {middle([k[1] for k in rows])} ms of {statistics.median(k[3] for k in rows):.2f}   frame {middle([k[2] for k in rows])} ms")


if __name__ == "__main__":
    main()
