#!/usr/bin/env python3
"""Reads the frame dumps of SP_GPU_DUMP (shims/metal/spgpudump.m) out of a console log:

    scripts/gpudump.py <spconsole.log or console.txt> [--dump N] [--top N] [--trace DIR]

Prints, for one dump (the last full one by default): GPU ms per pass, the costliest first; what the passes load
from memory and store to it; suspects, which are places to look and not proofs; and what the client asked of the
device where an iPhone's answer differs from a Mac's. --trace joins it, by order in the frame, to the per-encoder
times of an Instruments Metal trace exported as gpu-encoders.csv and gpu-intervals.csv.

Then, over every dump in the log: with SP_GPU_DUMP=60,split, what each dispatch of a compute encoder costs, and the
frames where such encoders were split beside the ones of the same dump left alone (control); the render passes given
the same as in the frame before; each pass by the phone's thermal state, the ones that grew most first; and the time of
draws that never change, which shows the GPU's clock.

"alone" is time when nothing else ran on the GPU: the most that removing the pass can save. "share" splits the time
of passes that ran at once evenly between them, so the shares add up to the frame.
"""
import argparse, collections, csv, difflib, functools, os, re, statistics, sys

# Bits a pixel in memory, uncompressed, of the formats a render target can have; by MTLPixelFormat.
BITS = {1: 8, 10: 8, 11: 8, 12: 8, 13: 8, 14: 8, 20: 16, 22: 16, 23: 16, 24: 16, 25: 16, 30: 16, 31: 16, 32: 16, 33: 16, 34: 16,
        40: 16, 41: 16, 42: 16, 43: 16, 53: 32, 54: 32, 55: 32, 60: 32, 62: 32, 63: 32, 64: 32, 65: 32, 70: 32, 71: 32, 72: 32,
        73: 32, 74: 32, 80: 32, 81: 32, 90: 32, 91: 32, 92: 32, 93: 32, 94: 32, 103: 64, 104: 64, 105: 64, 110: 64, 112: 64,
        113: 64, 114: 64, 115: 64, 123: 128, 124: 128, 125: 128, 250: 16, 252: 32, 253: 8, 255: 32, 260: 32}
NAMES = {10: "R8", 20: "R16", 25: "R16F", 30: "RG8", 55: "R32F", 53: "R32U", 60: "RG16", 65: "RG16F", 70: "RGBA8", 71: "RGBA8s", 80: "BGRA8",
         81: "BGRA8s", 90: "RGB10A2", 92: "RG11B10F", 93: "RGB9E5", 94: "BGR10A2", 105: "RG32F", 110: "RGBA16", 115: "RGBA16F",
         125: "RGBA32F", 250: "D16", 252: "D32F", 253: "S8", 255: "D24S8", 260: "D32FS8"}
# An M4 Mac's answers, macOS 27.3 (the GpuDumpTests' own lines), for the questions an iPhone answers differently.
MAC = {"supportsFamily:": {**{1000 + i: int(i <= 9) for i in range(1, 13)}, 2001: 1, 2002: 1, 3001: 1, 3002: 1, 3003: 1, 4001: 0, 4002: 0, 5001: 1, 5002: 1},
       "supportsFeatureSet:": {**{i: 1 for i in range(17)}, 10000: 1, 10001: 1, 10002: 0, 10003: 1, 10004: 1, 10005: 1}}
LOADS, STORES = ("load",), ("store", "store+resolve", "custom")


def name(f):
    return NAMES.get(f, f"f{f}")


class Pass:
    def __init__(self, line):
        self.kind, self.id, rest = (line.split(" ", 2) + [""])[:3]
        self.frame, self.buffer, self.encoder = map(int, re.match(r"F(\d+)B(\d+)E(\d+)", self.id).groups())
        self.part, self.mode = 0, ""
        self.f = dict(re.findall(r"(?:^| )([\w.]+)=(\S*)", rest))
        self.times = [(k, *map(float, re.match(r"(-?[\d.]+)-(-?[\d.]+)$", self.f[k]).groups())) for k in "VFC" if k in self.f]
        self.att = []
        for m in re.finditer(r"(?:^| )([cds]\d)(r?)=T(\d+)\.(\d+)\.(\d+):f(\d+):(\d+)x(\d+):(\w+)<([^:]*):([\w+]+)(?:>(\S+))?", rest):
            self.att.append(dict(slot=m[1], resolve=bool(m[2]), tex=int(m[3]), level=int(m[4]), slice=int(m[5]), fmt=int(m[6]), w=int(m[7]), h=int(m[8]),
                                 load=m[9], source=m[10], store=m[11], fate=m[12] or ""))
        # What it binds: (T or U, number) -> (how, who wrote it last, who reads what it writes)
        self.binds = {(k, int(n)): (how, by, to) for k, n, how, by, to in re.findall(r"([TU])(\d+):(\w*)(?:<(\w+))?(?:>([\w+]+))?", self.f.get("uses", "") + "," + self.f.get("also", ""))}
        self.uses = {n: how for (k, n), (how, _, _) in self.binds.items() if k == "T"}
        self.dispatches = []
        self.ops = self.f["ops"].split(",") if self.f.get("ops") else []
        self.share = self.alone = 0.0

    def n(self, k):
        return int(self.f.get(k, "0").split("/")[0])

    def what(self):
        """What it is, in one line."""
        if self.kind == "render":
            a = next((x for x in self.att if not x["resolve"]), None)
            colors = "+".join(name(x["fmt"]) for x in self.att if x["slot"][0] == "c" and not x["resolve"])
            depth = "+".join(name(x["fmt"]) for x in self.att if x["slot"] == "d0")
            size = f"{a['w']}x{a['h']}" if a else "no targets"
            extra = "".join(f" {k}={self.f[k]}" for k in ("icb", "indirect", "layers", "tile", "parallel") if k in self.f)
            return f"{size} {colors or '-'}{'/' + depth if depth else ''}, {self.f.get('draws', '?')} draws, {self.f.get('vtx', '?')} vertices{extra}"
        s = ", ".join(self.ops[:4]) + (f", and {self.n('n') - 4} more" if self.n("n") > 4 else "")
        if "uploads" in self.f:
            c, b = self.f["uploads"].split(":")
            s += f"{', ' if s else ''}{c} uploads of {int(b) / 1e6:.2f} MB"
        return (self.f.get("type", "") + " " if self.kind == "compute" else "") + (s or "nothing")

    def shape(self):
        """The same pass in another frame."""
        return (self.kind, tuple((x["slot"], x["fmt"], x["w"], x["h"], x["load"], x["store"]) for x in self.att),
                tuple(re.sub(r"T\d+|\d{5,}", "T", o) for o in self.ops[:6]))


class Times:
    """A pass of which only the times were written, or one part of a split one."""
    def __init__(self, frame, buffer, word):
        name, _, rest = word.partition("=")
        m = re.match(r"E(\d+)(?:p(\d+))?$", name)
        kind, sig, *spans = rest.split(":")
        self.frame, self.buffer, self.encoder, self.part, self.mode, self.f = frame, buffer, int(m[1]), int(m[2] or 0), kind[1:], {"sig": sig}
        self.id = f"F{frame}B{buffer}{name}"
        self.kind = dict(r="render", c="compute", b="blit")[kind[0]]
        self.times = [(x[0], *map(float, re.match(r"(-?[\d.]+)-(-?[\d.]+)$", x[1:]).groups())) for x in spans if x]
        self.share = self.alone = 0.0


class Dump:
    def __init__(self):
        self.passes, self.buffers, self.textures, self.memory, self.pipelines, self.notseen, self.head, self.whole = [], [], {}, {}, {}, "", "", False
        self.short, self.kinds = [], {}
        self.inputs = {}  # what each draw of a render pass was given: its id -> [(hash, a known gap, {where: what})]

    def field(self, k):
        m = re.search(rf" {k}=(\S+)", self.head)
        return m[1] if m else None

    def all(self):
        """Every pass with its times, in order."""
        return sorted(self.passes + self.short, key=lambda p: (p.frame, p.buffer, p.encoder, p.part))


def read(path):
    dumps, asked, answers, shapes, cur = [], {}, {}, {}, None
    for raw in open(path, errors="replace"):
        i = raw.find("gpudump: ")
        if i < 0:
            continue
        s = raw[i + 9:].rstrip("\n")
        if m := re.match(r"dump (\d+) (begin|end)", s):
            if m[2] == "begin":
                cur = Dump()
                cur.head = s
                dumps.append(cur)
            elif cur:
                cur.whole, cur = True, None
        elif m := re.match(r"asked (\w+:?)(\d*)=(\S+) by=(.*)", s):
            asked[m[1], m[2]] = (m[3], m[4])
        elif m := re.match(r"answers .*?(\w+:) (.*)", s):
            answers[m[1]] = {int(a): int(b) for a, b in re.findall(r"(\d+)=(\d)", m[2])}
        elif cur:
            w = s.split(" ", 1)[0]
            if w in ("render", "compute", "blit"):
                cur.passes.append(Pass(s))
            elif w == "times":
                m = re.match(r"times F(\d+)B(\d+) gpu=\S+ ?(.*)", s)
                cur.short += [Times(int(m[1]), int(m[2]), x) for x in m[3].split()]
            elif w == "frame":
                m = re.match(r"frame F(\d+) kind=(\w+)", s)
                cur.kinds[int(m[1])] = m[2]
            elif w == "inputs":
                cur.inputs[s.split()[1]] = [(m[1], bool(m[2]), dict((x.split("/", 1) + [""])[:2] for x in (m[3] or "").split(",") if x)) for m in re.finditer(r" ([0-9a-f]{8})(\??)(?::(\S*))?(?= |$)", s)]
            elif w == "shape":
                shapes[s.split()[1]] = Pass(s.split(" ", 2)[2])
            elif w == "buffer":
                m = re.match(r"buffer F(\d+)B(\d+) .*?gpu=(-?[\d.]+)-(-?[\d.]+)", s)
                cur.buffers.append((int(m[1]), int(m[2]), float(m[3]), float(m[4]), s))
            elif w == "texture":
                f = dict(re.findall(r" (\w+)=(\S+)", s))
                m = re.match(r"texture T(\d+) (\d+)x(\d+)x(\d+) .*? f(\d+) ", s)
                cur.textures[int(m[1])] = dict(w=int(m[2]), h=int(m[3]), d=int(m[4]), fmt=int(m[5]), usage=int(f["usage"], 16), bytes=int(f["bytes"]),
                                               storage=f["storage"], samples=int(f["samples"]), heap=f.get("heap"), hazard=int(f.get("hazard", 0)) % 3, surface=" surface" in s, fbonly=" framebufferonly" in s)
            elif w == "memory":
                cur.memory[int(s.split()[1][1:])] = s.split(" ", 2)[2]
            elif w == "dispatch":
                cur.passes[-1].dispatches.append(s.split(" ", 2)[2])
            elif w == "pipeline":
                cur.pipelines[s.split()[1]] = s.split(" ", 2)[2]
            elif w == "notseen:":
                cur.notseen = s[9:]
    return dumps, asked, answers, shapes


def sweep(spans):
    """[(start, end, key)] -> share and alone by key, and the time nothing ran, between the first and the last."""
    # Times round to microseconds. At a tie the end sorts first, leaving a zero-length stage active forever.
    spans = [(a, b, key) for a, b, key in spans if b > a]
    ev = sorted([(a, 1, i) for i, (a, b, _) in enumerate(spans)] + [(b, 0, i) for i, (a, b, _) in enumerate(spans)])
    share, alone, on, last, idle = collections.Counter(), collections.Counter(), set(), None, 0.0
    for t, start, i in ev:
        if last is not None and t > last:
            keys = {spans[j][2] for j in on}
            for k in keys:
                share[k] += (t - last) / len(keys)
            if len(keys) == 1:
                alone[next(iter(keys))] += t - last
            idle += (t - last) if not keys else 0
        last = t
        on.add(i) if start else on.discard(i)
    return share, alone, idle


def ours(d, p):
    """The strip copy (sphover.m): the bottom 3 rows of the drawable, to a buffer or by a pass of its own."""
    return p.kind == "blit" and len(p.ops) == 1 and re.match(r"copy:T\d+>U\d+:\d+x3x1:", p.ops[0]) and any(f" present={p.ops[0][5:].split('>')[0]} " in b[4] + " " for b in d.buffers)


def megabytes(d, x):
    t = d.textures.get(x["tex"], {})
    if t.get("storage") == "memoryless":
        return 0.0
    bits = 8 if x["slot"][0] == "s" else 32 if x["fmt"] == 260 else BITS.get(x["fmt"], 32)
    samples = 1 if x["resolve"] else t.get("samples", 1)
    return x["w"] * x["h"] * samples * bits / 8e6


def stores(x):
    return x["store"] in (("resolve", "store+resolve") if x["resolve"] else STORES)


HOW = dict(v="vertex", f="fragment", t="tile", m="mesh", c="bound", r="resident, read", w="resident, written", R="copied from", W="copied to", i="read", o="written")


def describe(d, k, n):
    if k == "U":
        return f"U{n} buffer {d.memory.get(n, '?')}"
    t = d.textures.get(n)
    if not t:
        return f"T{n} ?"
    use = "+".join(w for bit, w in ((1, "read"), (2, "write"), (4, "target"), (16, "view"), (32, "atomic")) if t["usage"] & bit)
    return (f"T{n} {t['w']}x{t['h']}{'x' + str(t['d']) if t['d'] > 1 else ''} {name(t['fmt'])} {t['storage']} usage={use or 'unknown'}{' ' + str(t['samples']) + ' samples' if t['samples'] > 1 else ''}"
            f"{' of the screen' if t['surface'] else ''}{' in heap ' + t['heap'] if t['heap'] else ''}{('', ', untracked', ', tracked')[t['hazard']]}")


def touches(q):
    """(what it reads, what it writes), resources by letter and number."""
    reads, writes = set(), set()
    for x in q.att:
        if x["load"] == "load":
            reads.add(("T", x["tex"]))
        if stores(x):
            writes.add(("T", x["tex"]))
    for r, (how, _, _) in q.binds.items():
        out = set(how) & set("owW")
        unsure = "c" in how and not set(how) & set("io")  # a pipeline with no reflection: it may do either
        if out or unsure:
            writes.add(r)
        if set(how) - set("cowW") or not out:
            reads.add(r)
    return reads, writes


def independent(d, p):
    """The passes of its frame after it that need nothing it made, directly or through another pass."""
    tainted, free = set(touches(p)[1]), []
    for q in d.passes[d.passes.index(p) + 1:]:
        if q.frame != p.frame:
            break
        reads, writes = touches(q)
        if (reads | writes) & tainted:
            tainted |= writes
        else:
            free.append(q)
    return free


def explain(d, p):
    """One pass in full: what it binds, who made each input, who reads each output, its dispatches in order."""
    print(f"\n{p.id}: {p.kind}, {p.share:.2f} ms shared, {p.alone:.2f} ms alone, {p.what()}")
    for s, a, b in p.times:
        print(f"  {dict(V='vertex', F='fragment', C='compute')[s]} {a:.3f} to {b:.3f} ms")
    wait = [f"{k} {p.f[k]}" for k in ("barriers", "fences") if k in p.f]
    if wait:
        print("  " + ", ".join(wait))
    for x in p.att:
        who = p.f.get(f"T{x['tex']}.readby", "nobody in the frames watched") if stores(x) else "-"
        print(f"  target {x['slot']}{' resolve' if x['resolve'] else ''} {x['load']}{' of ' + x['source'] if x['load'] == 'load' else ''}, {x['store']}: {describe(d, 'T', x['tex'])}; then read by {who}")
    for (k, n), (how, by, to) in p.binds.items():
        roles = [HOW[c] for c in how if c in HOW and not (c == "c" and set(how) & set("io"))]
        wrote = f"; made by {by}" if by else "; not made by the GPU in the frames watched" if set(how) & set("irRvf") else ""
        print(f"  {', '.join(roles)}: {describe(d, k, n)}{wrote}{'; then read by ' + to if to else ''}{' (the CPU may: that is not seen)' if to and k == 'U' and 'storage=shared' in d.memory.get(n, '') else ''}")
    if p.f.get("othertex"):
        print(f"  and {p.f['othertex']} binds of more")
    for i, s in enumerate(p.dispatches or p.ops):
        print(f"  {i}. {s}")
    if p.kind == "compute":
        free = independent(d, p)
        print(f"  after it, {len(free)} passes ({sum(q.share for q in free):.2f} ms) use nothing it made, as far as the dump sees (not through heaps or argument buffers): {' '.join(q.id for q in free[:12]) or 'none'}")
    for n in sorted(set(re.findall(r"\bP\d+", " ".join(p.dispatches) + " " + p.f.get("psos", ""))), key=lambda x: int(x[1:])):
        print(f"  pipeline {n}: {d.pipelines.get(n, '?')}")


def suspects(d):
    """(MB a frame or None, text): where to look, the most memory first."""
    out, order = [], [p for p in d.passes]
    frames = max(1, len({p.frame for p in order}))
    for p in order:
        t = {k: (a, b) for k, a, b in p.times}
        if "V" in t and "F" in t and t["F"][1] > t["F"][0] < t["V"][1] - 0.001:  # its fragments wait for all of its vertices otherwise
            out.append((None, f"{p.id} drew before its {p.f.get('vtx', '?')} vertices were done: its geometry didn't fit, so it ran in parts, each with a load and a store of every target"))
        for x in p.att:
            mb = megabytes(d, x) / frames
            if stores(x) and mb and re.match(r"unused|overwritten|freed|blitted-over", x["fate"]):
                sure = "" if re.match(r"(overwritten|freed|blitted-over)", x["fate"]) or x["fate"] == "unused" else " (another way to it exists)"
                out.append((mb, f"{p.id} stores {x['slot']} T{x['tex']} {x['w']}x{x['h']} {name(x['fmt'])}, then {x['fate'].replace(':', ' by ')}{sure}"))
            if x["load"] == "load" and mb and x["source"] == "nothing":
                out.append((mb, f"{p.id} loads {x['slot']} T{x['tex']}, which its last pass didn't store"))
            if x["load"] == "load" and mb and p.n("draws") == 1 and p.n("vtx") <= 6 and p.f.get("view") == f"{x['w']}x{x['h']}" and p.n("scissored") == 0 and x["slot"][0] == "c":
                out.append((mb, f"{p.id} loads {x['slot']} T{x['tex']} {x['w']}x{x['h']}, then draws once over all of it (needless unless it blends or discards)"))
    for a, b in zip(order, order[1:]):
        if a.kind != "render" or b.kind != "render" or a.frame != b.frame:
            continue
        ta = [(x["slot"], x["tex"], x["level"], x["slice"]) for x in a.att if not x["resolve"]]
        tb = [(x["slot"], x["tex"], x["level"], x["slice"]) for x in b.att if not x["resolve"]]
        if ta and ta == tb and all(x["load"] == "load" for x in b.att if not x["resolve"]) and not set(t[1] for t in ta) & set(b.uses):
            mb = 2 * sum(megabytes(d, x) for x in b.att if not x["resolve"]) / frames
            out.append((mb, f"{a.id} and {b.id} draw in the same targets one after the other: one pass split in two{'' if a.buffer == b.buffer else ', across two command buffers'}"
                            f"{', the first only clears' if a.n('draws') == 0 and 'icb' not in a.f else ''}"))
    attached = collections.defaultdict(list)
    for p in order:
        for x in p.att:
            attached[x["tex"]].append(x)
    used = collections.Counter(t for p in order for t in p.uses)
    computed = {t for p in order for t, how in p.uses.items() if "o" in how or "w" in how}
    for t, xs in attached.items():
        f = d.textures.get(t)
        if not f or f["storage"] == "memoryless":
            continue
        if not any(stores(x) or x["load"] == "load" for x in xs) and not used[t]:
            out.append((None, f"T{t} {f['w']}x{f['h']} {name(f['fmt'])} is never stored, loaded, or read: {f['bytes'] / 1e6:.1f} MB of memory that tile memory could spare"))
        flags = [n for bit, n in ((2, "shader write"), (16, "format view")) if f["usage"] & bit]
        mb = sum(megabytes(d, x) * ((x["load"] == "load") + stores(x)) for x in xs) / frames
        if flags and mb:
            out.append((None, f"T{t} {f['w']}x{f['h']} {name(f['fmt'])} ({mb:.1f} MB a frame) has {' and '.join(flags)} usage, which can turn compression off"
                              f"{'' if t in computed or not f['usage'] & 2 else '; no compute pass had it in this dump'}"))
        if f["storage"] == "shared" and mb:
            out.append((None, f"T{t} {f['w']}x{f['h']} {name(f['fmt'])} is a render target in shared storage ({mb:.1f} MB a frame)"))
    # A whole-texture copy whose source stays as it was until the copy is last read could be read in place.
    for i, p in enumerate(order):
        for o in p.ops if p.kind == "blit" else []:
            m = re.match(r"copy:T(\d+)>T(\d+):(\d+)x(\d+)x\d+:of(\d+)x(\d+):f(\d+):mip(\d+)", o)
            if not m:
                continue
            s, t, w, h, sw, sh, fmt = int(m[1]), int(m[2]), int(m[3]), int(m[4]), int(m[5]), int(m[6]), int(m[7])
            whole = (w, h) == (sw, sh)
            wrote = lambda q, k: any(x["tex"] == k for x in q.att) or re.search("[owW]", q.uses.get(k, ""))
            reads, spoiled = [], None
            for q in order[i + 1:]:
                if t in q.uses:
                    reads.append(q.id)
                    if spoiled:
                        break
                if wrote(q, t):
                    break
                if wrote(q, s):
                    spoiled = spoiled or q.id
            verdict = "never read in this dump" if not reads else f"read by {', '.join(reads[:4])}" + (
                f", but {spoiled} writes the source first" if spoiled and order.index(next(q for q in order if q.id == spoiled)) <= order.index(next(q for q in order if q.id == reads[-1])) else ", with the source still as it was")
            out.append((2 * w * h * BITS.get(fmt, 32) / 8e6 / frames, f"{p.id} copies {'all' if whole else 'part'} of T{s} to T{t}, {w}x{h} {name(fmt)}: the copy is {verdict}"))
    # Time the GPU spent on one compute or blit alone, straight after a render pass whose target it takes.
    for i, p in enumerate(order):
        if p.kind != "render" and p.alone / frames > 0.3 and i:
            q = next((q for q in reversed(order[:i]) if any(x["tex"] in p.uses for x in q.att)), None)
            if q and p.times and q.times:
                gap = p.times[0][1] - max(t[2] for t in q.times)
                out.append((None, f"{p.id} runs alone for {p.alone:.2f} ms, {gap:.2f} ms after {q.id}, whose target it takes{', in a serial encoder of ' + p.f['n'] + ' dispatches' if p.f.get('type') == 'serial' and p.n('n') > 1 else ''}"))
    # The same thing in each printed frame is one line, named by the first.
    same = collections.OrderedDict()
    for mb, s in out:
        same.setdefault(re.sub(r"\bT\d+", "T", re.sub(r"\bF\d+B", "B", re.sub(r"\d+\.\d\d ms", "ms", s))) if s[0] == "F" else s, []).append((mb, s))
    return sorted(((None if v[0][0] is None else sum(x[0] for x in v), v[0][1]) for v in same.values()), key=lambda x: -(x[0] or 0))


def report(d, top, want):
    frames = sorted({p.frame for p in d.passes})
    n = max(1, len(frames))
    print(d.head)
    spans = [(a, b, p.id) for p in d.passes for _, a, b in p.times]
    share, alone, idle = sweep(spans)
    for p in d.passes:
        p.share, p.alone = share[p.id], alone[p.id]
    total = sum(share.values())
    kinds = collections.Counter(p.kind for p in d.passes)
    print(f"{n} frames: {len(d.buffers) / n:.1f} command buffers ({sum(' encoders=0 ' in b[4] for b in d.buffers) / n:.1f} of them empty), "
          + ", ".join(f"{v / n:.1f} {k}" for k, v in kinds.items()) + f" encoders; {total / n:.2f} ms of GPU a frame, {idle / n:.2f} idle between")
    groups = collections.OrderedDict()
    for p in d.passes:
        groups.setdefault((p.shape(), sum(q.shape() == p.shape() and q.frame == p.frame for q in d.passes[:d.passes.index(p)])), []).append(p)
    if spans:
        print(f"\nGPU ms a frame, by pass (share, alone)")
        for ps in sorted(groups.values(), key=lambda ps: -sum(p.share for p in ps))[:top]:
            p = ps[0]
            print(f"  {sum(q.share for q in ps) / n:6.2f} {sum(q.alone for q in ps) / n:6.2f}  {' '.join(q.id for q in ps):<22} {p.kind:<8}{p.what()}{'  [OURS: the strip copy]' if ours(d, p) else ''}")
    else:
        print("\nno GPU times per pass in this dump; per command buffer:")
        for f, b, t0, t1, _ in sorted(d.buffers, key=lambda b: b[2] - b[3])[:top]:
            print(f"  {t1 - t0:6.2f}  F{f}B{b}")
    mine = [p for p in d.passes if ours(d, p)]
    print(f"\nours: {len(mine)} strip copies, {sum(p.share for p in mine) / n:.3f} ms a frame")
    load = sum(megabytes(d, x) for p in d.passes for x in p.att if x["load"] == "load" and not x["resolve"]) / n
    store = sum(megabytes(d, x) for p in d.passes for x in p.att if stores(x)) / n
    print(f"\nloads {load:.1f} MB and stores {store:.1f} MB a frame (whole targets, uncompressed: a ceiling)")
    for p in sorted(d.passes, key=lambda p: -sum(megabytes(d, x) * ((x["load"] == "load") + stores(x)) for x in p.att))[:min(top, 12)]:
        mb = sum(megabytes(d, x) * ((x["load"] == "load") + stores(x)) for x in p.att)
        if mb:
            print(f"  {mb:7.1f}  {p.id:<10} " + "  ".join(f"{x['slot']}{'r' if x['resolve'] else ''} {x['load']}/{x['store']}{'>' + x['fate'] if stores(x) else ''}" for x in p.att))
    print("\nsuspects (MB a frame where it's memory traffic)")
    for mb, s in suspects(d) or [(None, "none")]:
        print(f"  {'' if mb is None else f'{mb:.1f}':>6}  {s}")
    # In full: the costliest compute pass and the render pass before it, or the ones asked for.
    show = [p for p in d.passes if p.id in want]
    if not want and (heavy := max((p for p in d.passes if p.kind == "compute"), key=lambda p: p.share, default=None)):
        show = [p for p in d.passes[:d.passes.index(heavy)] if p.kind == "render" and p.frame == heavy.frame][-1:] + [heavy]
    for p in show:
        explain(d, p)
    print(f"\nnot seen: {d.notseen}")


def middle(v, digits=3):
    """The median, and where it lies 19 times out of 20 by the order of the values; with few, their range."""
    v = sorted(v)
    n, k = len(v), 0
    p = tail = 0.5 ** n
    while n >= 6 and tail + p * (n - k) / (k + 1) <= 0.025:
        p *= (n - k) / (k + 1)
        k += 1
        tail += p
    return f"{statistics.median(v):.{digits}f} ({v[k]:.{digits}f} to {v[n - 1 - k]:.{digits}f}{'' if n >= 6 else ', the range'}; {n})"


def key(p):
    return p.f.get("sig") or str(p.shape())


def occurrences(d):
    """Each pass by what it is and which one of those in its frame: ((shape, nth), frame) -> its parts, or itself."""
    out, seen, last = collections.OrderedDict(), collections.Counter(), None
    for p in d.all():
        if p.part < 2:
            k = key(p)
            last = (k, seen[k, p.frame])
            seen[k, p.frame] += 1
        out.setdefault((last, p.frame), []).append(p)
    return out


def about(shapes, k, dumps):
    p = shapes.get(k) or next((q for d in dumps for q in d.passes if key(q) == k), None)
    return f"{p.kind} {p.what()}" if p else f"shape {k}"


def lasts(ps):
    """From a pass's first stage to its last part's end."""
    t = [x for p in ps for x in p.times]
    return (min(a for _, a, _ in t), max(b for _, _, b in t)) if t else None


def busy(spans):
    share, _, _ = sweep([(a, b, 0) for a, b in spans])
    return share[0]


def crowded(d):
    """The frames that ran beside another one, as after a late frame: each is long because of the other, however it was split."""
    _, alone, _ = sweep([(a, b, p.frame) for p in d.all() for _, a, b in p.times])
    return {f for f in {p.frame for p in d.all()} if busy([x[1:] for p in d.all() if p.frame == f for x in p.times]) - alone[f] > 0.05}


def clock(dumps, shapes):
    """({(dump's number, frame): ms}, how many) of the single triangles that every frame has and that ran beside nothing else.
    They're the same work each time, so what changes in their time is the GPU's clock."""
    frames = {}
    for d in dumps:
        late, mine, rest = crowded(d), collections.defaultdict(dict), collections.defaultdict(list)
        for (k, f), ps in occurrences(d).items():
            p = shapes.get(k[0], ps[0])
            if p.kind == "render" and p.f.get("draws") == "1" and p.f.get("vtx") == "3" and ps[0].times and ps[0].times[-1][0] == "F":
                mine[f][k] = ps[0].times[-1][1:]
            else:
                rest[f] += [x[1:] for p in ps for x in p.times]
        for f in mine.keys() - late:
            frames[d.head.split()[1], f] = {k: (a, b) for k, (a, b) in mine[f].items() if b > a and busy([(max(a, x), min(b, y)) for x, y in rest[f]]) < 0.05 * (b - a)}
    same = set.intersection(*map(set, frames.values())) if frames else set()
    return ({at: busy([t[k] for k in same]) for at, t in frames.items()} if same else {}), len(same)


def speeds(dumps, fixed, many):
    if not fixed:
        return
    print(f"\nthe GPU's clock, by {many} draws that are the same in every frame and ran alone (GPU ms of the frame / of those draws: only the quotient compares work)")
    for d in dumps:
        n = d.head.split()[1]
        v = [(f, d.kinds.get(f, "none"), busy([x[1:] for p in d.all() if p.frame == f for x in p.times]), fixed[n, f]) for f in sorted({p.frame for p in d.all()}) if (n, f) in fixed]
        if v:
            print(f"  dump {n}:  " + "   ".join(f"F{f}{'' if k == 'none' else ' ' + k} {b:.3f} / {c:.3f} = {b / c:.2f}" for f, k, b, c in v))


def parts(dumps, shapes, fixed):
    """What each dispatch costs, and split frames beside the control ones of the same dump."""
    split = [d for d in dumps if d.field("split") == "1"]
    if not split:
        return
    cost, total, reach, over, frame, level = ({} for _ in range(6))
    beside = {}
    add = lambda t, k, kind, d, v: t.setdefault(k, {}).setdefault(kind, {}).setdefault(d, []).append(v)
    for i, d in enumerate(split):
        order, occ = d.all(), occurrences(d)
        rank = {id(p): n for n, p in enumerate(order)}
        for (k, f), ps in occ.items():
            if ps[0].kind != "compute" or not lasts(ps) or any(not p.times for p in ps):
                continue
            kind = {"o": "ordered", "f": "free"}.get(ps[0].mode) if ps[0].part else "control" if d.kinds.get(f) == "control" else None
            if not kind:
                continue  # left whole in a split frame, or in a mixed one: not a control either
            a, b = lasts(ps)
            for p in ps if ps[0].part else []:
                add(cost, (k, p.part), kind, i, sum(z - y for _, y, z in p.times))
            add(total, k, kind, i, sum(z - y for p in ps for _, y, z in p.times))
            before = next((q for q in reversed(order[:rank[id(ps[0])]]) if q.kind == "render" and q.frame == f and q.times), None)
            if before:
                x, y = before.times[-1][1:]  # its fragments
                add(reach, k, kind, i, b - x)
                add(over, k, kind, i, max(0.0, y - a))
        number, late = d.head.split()[1], crowded(d)
        if late:
            beside[number] = [f"F{f}" for f in sorted(late)]
        usual = statistics.median([v for (n, _), v in fixed.items() if n == number] or [0])
        for f, kind in d.kinds.items():
            t = [x[1:] for p in order if p.frame == f for x in p.times]
            if kind in ("control", "ordered", "free") and t and f not in late:
                add(frame, 0, kind, i, busy(t))
                if (number, f) in fixed:
                    add(level, 0, kind, i, busy(t) * usual / fixed[number, f])
    flat = lambda t: [x for v in t.values() for x in v]
    def against(t, kind):
        """The same dump's frames of a kind less its control ones."""
        c, o = t.get("control", {}), t.get(kind, {})
        return [statistics.median(o[i]) - statistics.median(c[i]) for i in o if i in c]
    print(f"\neach dispatch of the split encoders, over {len(split)} dumps (ms: median, 95% interval of it; how many)")
    whole = {k for k, n in cost}
    for k in sorted(whole, key=lambda k: -statistics.median(flat(total[k].get("ordered") or total[k].get("free")))):
        print(f"  {about(shapes, k[0], dumps)}{f', number {k[1] + 1} of these in the frame' if k[1] else ''}")
        for n in sorted(n for q, n in cost if q == k):
            print(f"    dispatch {n - 1}:  " + "   ".join(f"{kind} {middle(flat(cost[k, n][kind]))}" for kind in ("ordered", "free") if kind in cost[k, n]))
        for title, t in (("all of it", total), ("from the start of the draw before it to its end", reach), ("began before that draw's end, by", over)):
            if k not in t:
                continue
            print(f"    {title}:  " + "   ".join(f"{kind} {middle(flat(t[k][kind]))}" for kind in ("control", "ordered", "free") if kind in t[k]))
            for kind in ("ordered", "free"):
                if t is not over and (v := against(t[k], kind)):
                    print(f"      {kind} less control, by dump: {middle(v)}")
    if not whole:
        print("  none was split: see what the dumps' last lines say was left whole")
    if frame:
        print("  GPU busy in a whole frame:  " + "   ".join(f"{kind} {middle(flat(frame[0][kind]))}" for kind in ("control", "ordered", "free") if kind in frame[0]))
        for kind in ("ordered", "free"):
            if v := against(frame[0], kind):
                print(f"      {kind} less control, by dump: {middle(v)}")
                if level and (v := against(level[0], kind)):
                    print(f"        at one clock: {middle(v)}")
    if beside:
        print(f"  {sum(map(len, beside.values()))} frames ran beside another one ({'; '.join(', '.join(v) + f' of dump {n}' for n, v in beside.items())}): left out here, as each made the other longer"
              + ("" if frame else ". None is left to compare"))
    mixed = sum(k == "mixed" for d in split for k in d.kinds.values())
    if mixed:
        print(f"  {mixed} frames were part one kind and part another (the client had begun the next one): their split encoders count, the frames don't")
    left = collections.Counter()
    for d in split:
        if m := re.search(r"left whole \((.*)\)", d.notseen):
            for x in m[1].split("; "):
                left[x.rsplit(" x", 1)[0]] += int(x.rsplit(" x", 1)[1])
    if left:
        print("  left whole in the split frames: " + ", ".join(f"{v} for {k}" for k, v in left.most_common()))


def changed(a, b):
    """Where two frames' draws of one pass were given something else, in words."""
    if len(a) != len(b):
        return [f"{len(a)} draws, then {len(b)}"]
    if not any(x[2] for x in a):
        return [f"{sum(x[0] != y[0] for x, y in zip(a, b))} of its {len(a)} draws"]
    out = []
    for n, (x, y) in enumerate(zip(a, b)):
        at = f"draw {n} " if len(a) > 1 else ""
        for k in list(x[2]) + [k for k in y[2] if k not in x[2]]:
            v, w = x[2].get(k), y[2].get(k)
            if v == w:
                continue
            (size, _, rows), (size2, _, rows2) = (v or "").partition("/"), (w or "").partition("/")
            rows, rows2 = rows.split("."), rows2.split(".")
            if size.isdigit() and size == size2 and len(rows) == len(rows2):
                off = [i for i, (q, z) in enumerate(zip(rows, rows2)) if q != z]
                out.append(f"{at}{k}: {len(off)} of {len(rows)} rows of its {size} bytes ({', '.join(map(str, off[:6]))}{', ...' if len(off) > 6 else ''})")
            else:
                out.append(f"{at}{k}")
        if x[0] != y[0] and x[2] == y[2]:
            out.append(f"{at}the call, viewport, or scissor")
    return out


def repeats(dumps, shapes):
    """The render passes that were given the same as in the frame before, and what differed in the others. A pair with a frame
    that ran beside another one is left out whole, as parts() does: its times are too long, and it's no usual step of the game."""
    rows, pairs, beside = collections.OrderedDict(), 0, []
    for d in dumps:
        frames = sorted({int(re.match(r"F(\d+)", i)[1]) for i in d.inputs})
        if len(frames) < 2 or frames[1] != frames[0] + 1:
            continue
        if crowded(d) & set(frames[:2]):
            beside.append(f"F{frames[0]} and F{frames[1]} of dump {d.head.split()[1]}")
            continue
        pairs += 1
        share, alone, _ = sweep([(a, b, p.id) for p in d.all() for _, a, b in p.times])
        occ = occurrences(d)
        for (k, f), ps in occ.items():
            p, q = ps[0], occ.get((k, f + 1), [None])[0]
            if f != frames[0] or p.id not in d.inputs:
                continue
            row = rows.setdefault(k, dict(n=0, same=0, gap=False, share=0.0, alone=0.0, made=set(), why=collections.Counter()))
            row["n"] += 1
            row["share"] += share[p.id]
            row["alone"] += alone[p.id]
            a, b = d.inputs[p.id], d.inputs.get(q.id, []) if q else []
            row["gap"] |= any(x[1] for x in a + b)
            if [x[0] for x in a] == [x[0] for x in b]:
                row["same"] += 1
            else:
                row["why"].update(changed(a, b))
            if isinstance(p, Pass):  # what the GPU made: the same to the hash, whatever is in it
                row["made"] |= {f"{t}{n}" for (t, n), (_, by, _) in p.binds.items() if by} | {f"T{x['tex']} (loaded)" for x in p.att if x["load"] == "load"}
    if not pairs and not beside:
        return
    print(f"\nrender passes given the same as in the frame before, over {pairs} pairs of frames (ms a frame: share, alone; what differs is certain, the same is only a lead)")
    for k, x in sorted(rows.items(), key=lambda kv: (-(kv[1]["same"] / kv[1]["n"]), -kv[1]["share"])):
        why = f"; differs: {'; '.join(f'{w}' for w, _ in x['why'].most_common(4))}{', and more' if len(x['why']) > 4 else ''}" if x["why"] else ""
        made = f"; made by the GPU: {', '.join(sorted(x['made'])[:6])}{', and more' if len(x['made']) > 6 else ''}" if x["made"] and x["same"] else ""
        print(f"  {x['share'] / x['n']:6.3f} {x['alone'] / x['n']:6.3f}  same in {x['same']} of {x['n']}{' (with a gap)' if x['gap'] else ''}  {about(shapes, k[0], dumps)}{f', number {k[1] + 1} of these' if k[1] else ''}{why}{made}")
    if beside:
        print(f"  {len(beside)} pairs left out, as one or both frames ran beside another one ({'; '.join(beside)})" + ("" if pairs else ". None is left to compare"))


THERMAL = {"0": "nominal", "1": "fair", "2": "serious", "3": "critical"}


def heat(dumps, shapes, top):
    """GPU ms a frame of each pass, by the thermal state its dump began in. Split frames are left out."""
    states = collections.defaultdict(lambda: [0, collections.Counter(), 0.0, 0, collections.Counter()])  # frames, ms by shape, busy, dumps, passes by shape
    for d in dumps:
        t = d.field("thermal")
        if t is None or not d.all():
            continue
        frames = {p.frame for p in d.all() if d.kinds.get(p.frame, "control") in ("control", "none")}
        spans = [(a, b, p.id) for p in d.all() for _, a, b in p.times]
        share, _, _ = sweep(spans)
        s = states[t]
        s[0] += len(frames)
        s[3] += 1
        for (k, f), ps in occurrences(d).items():
            if f in frames:
                s[1][k[0]] += sum(share[p.id] for p in ps)
                s[4][k[0]] += 1
        for f in frames:
            s[2] += busy([x[1:] for p in d.all() if p.frame == f for x in p.times])
    states = {t: s for t, s in sorted(states.items()) if s[0] and s[2]}
    if not states:
        return
    print("\nby thermal state (GPU ms a frame, share, of all the passes of a shape; in brackets how many a frame)")
    print("  " + "  ".join(f"{THERMAL.get(t, t):>8}" for t in states) + ("    growth" if len(states) > 1 else ""))
    row = lambda v: "  " + "  ".join(f"{x:8.2f}" for x in v) + (f"  {v[-1] - v[0]:+8.2f}" if len(v) > 1 else "")
    print(row([s[2] / s[0] for s in states.values()]) + "  all of the frame, " + ", ".join(f"{s[3]} dumps {THERMAL.get(t, t)}" for t, s in states.items()))
    rows = {k: [s[1][k] / s[0] for s in states.values()] for k in {k for s in states.values() for k in s[1]}}
    for k, v in sorted(rows.items(), key=lambda kv: (-(kv[1][-1] - kv[1][0]) if len(states) > 1 else 0, -sum(kv[1])))[:top]:
        print(row(v) + f"  [{', '.join(f'{s[4][k] / s[0]:.1f}' for s in states.values())}] {about(shapes, k, dumps)}")


def capabilities(asked, answers):
    if not asked and not answers:
        return
    print("\nwhat the client asked the device" + ("" if any(v[1] == "client" for v in asked.values()) else " (nothing from the client itself)"))
    for (q, a), (r, by) in asked.items():
        mac = MAC.get(q, {}).get(int(a)) if a else None
        if by == "client" or mac is not None and str(mac) != r:
            print(f"  {q}{a} = {r}{'' if by == 'client' else f' (asked by {by})'}{f'   A MAC SAYS {mac}' if mac is not None and str(mac) != r else ''}")
    for q, t in answers.items():
        diff = [f"{k} ({v}, a Mac {MAC[q][k]})" for k, v in t.items() if MAC.get(q, {}).get(k, v) != v]
        if diff:
            print(f"  differs from a Mac, asked or not: {q} {', '.join(diff)}")


def align(a, b, score):
    """Pairs (i, j) in order that score the most in all."""
    best = [[0.0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) - 1, -1, -1):
        for j in range(len(b) - 1, -1, -1):
            best[i][j] = max(best[i + 1][j], best[i][j + 1], best[i + 1][j + 1] + score(a[i], b[j]))
    out, i, j = [], 0, 0
    while i < len(a) and j < len(b):
        if score(a[i], b[j]) > 0 and best[i][j] == best[i + 1][j + 1] + score(a[i], b[j]):
            out.append((i, j))
            i, j = i + 1, j + 1
        elif best[i][j] == best[i + 1][j]:
            i += 1
        else:
            j += 1
    return out


def trace(d, folder):
    """The trace's times beside the dump's passes at the same place in the frame: buffers are lined up by the kinds
    of encoder in them, then encoders in order. A guess where the two frames had different passes, so what found no
    partner is printed as well."""
    spans = [(int(r["start_ns"]) / 1e6, (int(r["start_ns"]) + int(r["duration_ns"])) / 1e6, r["encoder_id"]) for r in csv.DictReader(open(os.path.join(folder, "gpu-intervals.csv")))]
    share, alone, _ = sweep(spans)
    frames = collections.defaultdict(lambda: collections.defaultdict(list))
    for r in csv.DictReader(open(os.path.join(folder, "gpu-encoders.csv"))):
        frames[r["metal_frame"]][int(r["cb_position"])].append((int(r["encoder_position"]), r["command"][0], r["encoder_id"]))
    first = min(p.frame for p in d.passes)
    mine = collections.OrderedDict()
    for p in d.passes:
        if p.frame == first:
            mine.setdefault(p.buffer, []).append((p.kind[0].upper(), p))
    mine = list(mine.values())
    kinds = lambda b: "".join(x[-2] for x in b)
    alike = functools.lru_cache(None)(lambda a, b: difflib.SequenceMatcher(None, a, b, False).ratio())
    got, lost, seen = collections.defaultdict(list), collections.defaultdict(list), 0
    for f in frames.values():
        theirs = [(b, [(n, k, e) for n, k, e in sorted(f[b])]) for b in sorted(f)]
        if len(theirs) < len(mine) / 2:
            continue  # cut off by the trace's ends
        seen += 1
        left = {e: (f"{b}/{n}", k) for b, es in theirs for n, k, e in es}
        for i, j in align([kinds([(k, e) for _, k, e in es]) for _, es in theirs], [kinds(b) for b in mine], alike):
            b, es = theirs[i]
            for x, y in align(es, mine[j], lambda s, t: float(s[1] == t[0])):
                e = es[x][2]
                got[mine[j][y][1].id].append((share[e], alone[e], left.pop(e)[0]))
        for e, (where, k) in left.items():
            lost[where, k].append((share[e], alone[e]))
    if not seen:
        return print("\nno frame of the trace is like the dump's")
    print(f"\nthe trace's times ({seen} frames) for the dump's passes, lined up by order (ms a frame: share, alone; seen: in how many of the frames)")
    byid = {p.id: p for b in mine for _, p in b}
    ms = lambda v: f"{sum(x[0] for x in v) / seen:6.2f} {sum(x[1] for x in v) / seen:6.2f}  seen {len(v) / seen:4.0%}"
    for k, v in sorted(got.items(), key=lambda kv: -sum(x[0] for x in kv[1]))[:30]:
        print(f"  {ms(v)}  trace {collections.Counter(x[2] for x in v).most_common(1)[0][0]:<6} {k:<9} {byid[k].kind:<8}{byid[k].what()}")
    for (where, k), v in sorted(lost.items(), key=lambda kv: -sum(x[0] for x in kv[1]))[:10]:
        print(f"  {ms(v)}  trace {where:<6} no partner in the dump ({dict(R='render', C='compute', B='blit')[k]})")
    a, b = (sum(x[0] for v in g.values() for x in v) / seen for g in (got, lost))
    print(f"  {a:.2f} of {a + b:.2f} ms found a partner")


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("log")
    a.add_argument("--dump", type=int, help="which dump, from 1 (default: the last full one)")
    a.add_argument("--top", type=int, default=30)
    a.add_argument("--pass", dest="want", action="append", default=[], help="show this pass in full (F2B3E14; may be repeated; default: the costliest compute pass and the render pass before it)")
    a.add_argument("--trace", help="a folder with gpu-encoders.csv and gpu-intervals.csv")
    o = a.parse_args()
    dumps, asked, answers, shapes = read(o.log)
    whole = [d for d in dumps if d.whole and (d.passes or d.short)]
    if not whole:
        sys.exit(f"gpudump.py: no whole dump in {o.log} ({len(dumps)} begun). Was the game started with SP_GPU_DUMP, and drawn for longer than its interval?")
    d = next((d for d in reversed(whole) if d.passes), whole[-1])
    if o.dump:
        d = next((x for x in whole if x.head.startswith(f"dump {o.dump} ")), None) or sys.exit(f"gpudump.py: no dump {o.dump}; there are {', '.join(x.head.split()[1] for x in whole)}")
    print(f"{len(whole)} dumps: " + "; ".join(f"{x.head.split()[1]} {x.head.split('at=')[1].split()[0]} s{'' if x.passes else ' short'}" for x in whole))
    if d.passes:
        report(d, o.top, o.want)
        if o.trace:
            trace(d, o.trace)
    else:
        print(d.head + "\na short dump: only times, which are in the tables below")
    fixed, many = clock(whole, shapes)
    speeds(whole, fixed, many)
    parts(whole, shapes, fixed)
    repeats(whole, shapes)
    heat(whole, shapes, o.top)
    capabilities(asked, answers)


if __name__ == "__main__":
    main()
