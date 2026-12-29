# coretest: why is the CPU slow just when the game needs it?

On an iPhone with an A20 Pro, the fast cores run at about 1.5 GHz in a crowd, where the main thread is what holds
the frame up. They run at 2.1 GHz in lighter play, and at 3.75 GHz while loading, at the same thermal state. iOS
doesn't say why. This app runs a made-up frame with the same shape, changes one thing at a time, and shows which
change moves the clock.

**Not run on a phone yet.** Checked on an M4 and in the Simulator, which have no such limit: that shows the test
works, not what the phone does.

## Running it

Needs a paired iPhone in Developer Mode, `config/local.env`, and a wildcard profile (as [jittest](../jittest/README.md)).

```sh
research/coretest/build.sh                  # builds and installs both apps
SP_NO_INSTALL=1 research/coretest/build.sh  # only builds; unsigned without a team
research/coretest/build.sh sim              # for the Simulator
research/coretest/build.sh mac && research/coretest/out/coretest -rounds 1 -soak 3 -tail 3 -slot 1.6   # 40 s
```

There are two apps because Game Mode comes from the Info.plist: **Core Test** is a game, as Slashplayed is, and
**Core Test Plain** isn't. On the phone, unplugged, with Low Power Mode off, and **already warm** (straight after
20 minutes of play; quit the game first):

1. Core Test: tap **Start (4 minutes)**, and leave the phone alone until it says Done.
2. Then **Baseline only (1 minute)** in Core Test and in Core Test Plain in turn, three times each.

That's about 12 minutes. Each run saves its report as `coretest-<build>-<time>.txt`, in Files > On My iPhone > Core Test
(or Core Test Plain). Leaving the app ends the run, and its report says so.

## What it does

A frame is a main thread with 60 million instructions of mixed work, which hands 140 short jobs (84 million) to 8 workers
by semaphore, and a presenter with 5 million. The GPU gets a fixed amount of work every 60th of a second, however fast
the CPU is. The main thread never sleeps, except in `light frame`. It's a thread of the test's own, new for each case:
one that has left the QoS system can't come back.

A run is 25 s of the baseline, to see the clock fall if it does; three rounds of every case in a shuffled order, 3.2 s
each, with the baseline twice in each round; and 12 s of the baseline with the GPU idle. The baseline is what the game does:
main thread at fixed priority 50, workers at 31, GPU about 60% busy.

| Cases | What they change |
|---|---|
| `main timeshare 50`, `main interactive` | the main thread's scheduling class |
| `workers fixed 47`, `workers initiated`, `workers utility` | the workers' |
| `gpu off`, `gpu 95%` | the GPU's load |
| `two workers` | the same work on fewer cores at once |
| `no workers`, `light frame` | less CPU work: the main thread's alone, or about 40% of all of it |
| `latency tiers` | the public latency and throughput tiers that the main thread loses with its class |
| `workgroup` | an `os_workgroup` interval from `AudioWorkIntervalCreate`, with each frame's deadline |
| `realtime`, `realtime+workgroup` | a realtime main thread: to know, not to ship (below) |
| `activity` | an `NSProcessInfo` activity, user-initiated and latency-critical |
| `display link`, `metal link` | the frame driven by `CADisplayLink` or `CAMetalDisplayLink` |

The report has a table of medians, each case against the baselines of its own round, and every case as it ran. The
`join`, `interval`, and `policy` columns there are the errors of the calls behind a hint (0: accepted; the table marks a
case with `!` when one was refused), and `priority` and `priority_after` what the main thread had at a case's two ends. The counters are the game's own `frames:` line's (`shims/appkit/spframe.m`).

## Reading a phone's report

**First, `baseline from the start`.** If the fast cores never come down to about 1.5 GHz, the limit wasn't met, and the
rest says nothing about it: run it again on a warmer phone. If they come down only after many seconds, a 3.2 s case
is too short to show the clock coming back, and "no change" proves little; the 12 s at the end are then the better evidence.

A case counts when `fast GHz vs base %` has the same sign in all three rounds and is over 10%: on the M4, where nothing
should move it, single rounds were up to 8% apart. Then look at `main ms`, which is what the game would gain.

| What raises the clock | What it means | What to change in the game | Risk |
|---|---|---|---|
| `main interactive` or `main timeshare 50` | iOS holds the clock down for a fixed-priority thread | `SP_MAIN_QOS`, which exists, on by default | The main thread falls below fixed-priority threads; watch the slowest 5% |
| `latency tiers` | it's the lost tiers, not the priority | set both after the client's own call | Low: the priority stays |
| `workers utility` or `workers initiated` | the workers' class decides | give the client's workers that class | Late jobs, so hitches; utility can move them all to slow cores |
| `workers fixed 47` | workers count as urgent only there | raise the workers | They compete with the main thread for fast cores, and use more energy |
| `two workers`, but not `workers …` | cores busy at once share a limit | fewer workers at a time | Slower loading; the main thread may wait for jobs |
| `no workers` and `light frame`, but not `two workers` | the CPU's total work is the limit | less work in all: only optimizing helps | None of its own |
| `gpu off` or the end of the run, with `gpu 95%` lower | CPU and GPU share a limit | less GPU work: render scale, passes | Picture quality |
| `activity` | iOS wants to be told | hold one while a game runs | Low; some battery |
| `workgroup`, without `!` | a deadline is what's missing | join the main thread to one | Apple documents these for realtime threads only, so an update may end it |
| `display link` or `metal link` | the frame's driver decides | drive the client's loop from a link | High: the client owns its loop |
| only `realtime` | iOS keeps the clock for realtime threads | nothing | See below |
| Core Test Plain, in all three pairs | Game Mode costs clock | take the game keys out of the Info.plist | Loses what Game Mode does give (Bluetooth latency, fewer background tasks) |
| nothing, with the baseline at 1.5 GHz | no public setting reaches the limit | only less work, and less heat | None of its own |

For Game Mode, `console mode` in the `before:` line should differ between the two apps. If it doesn't, Game Mode wasn't on,
and the pairs compare nothing.

**Why not realtime.** A realtime thread promises to need the CPU for a part of each period only, and a crowded frame breaks
that: it asks for 10 ms of 16.7 and needs over 20. It runs above UIKit, audio, and the system's own work, which it can
starve, and the kernel takes its priority away when it never lets go: it ended every case at priority 0. On the M4 that was
worse at once: 71% more main thread time a frame, most of it on slow cores, and a slowest 5% of 64 ms instead of 24.

**The workgroup probably needs a realtime thread too.** In the Simulator, `os_workgroup_join` refused the main thread
at fixed priority 50 (`EINVAL`) and took a realtime one, as XNU's source and Apple's header say. The Mac tool's join was
accepted without. If the phone refuses as well, the case is marked `!`, and a deadline isn't to be had without the risk above.

## What play has already shown

293 windows of 31 s from eight sessions on that iPhone, 39 of them with the fast cores at 1.55 GHz or less. These are
things that go together, not proof:

- **The CPU's total use goes with it best.** With under 1.1 cores busy, 3% to 7% of the windows were that slow; with 1.1 to 1.3,
  59%; with 1.9 or more, all 13.
- **It never happened at a nominal thermal state** (0 of 27 windows), but heat alone isn't it: at `fair`, loading ran at
  3.75 GHz.
- **The GPU needn't be full.** Its load doesn't go with the clock at all (rank correlation 0.01), and slow windows
  had it 53% to 64% busy. A limit shared with the GPU is still possible.
- **A busy main thread isn't needed**, though it was enough: all 14 windows with it over 75% busy were slow, and so were 25
  others.
- Memory pressure and time at a thermal state go with it only weakly.

That looks like a power limit for the CPU once the phone is warm, reached within a minute. If so, `no workers` and
`light frame` will raise the clock, and the main thread's class won't.

## Results on an M4

Medians of three rounds of 2.4 s a case, Mac16,1, macOS 27.3, nothing else measuring. The baseline: 19.7 ms a frame,
151 to 153 million instructions, 3.0 cores busy, the main thread always on fast cores, those at 3.9 GHz, GPU 64% busy.

| Case | Main thread, against the baseline (least to most) | Fast clock | What shows that the case took |
|---|---|---|---|
| `main timeshare 50`, `main interactive` | 0% (0 to +1), +1% (-2 to +7) | -1%, 0% | priority 50 and 47, class user-interactive |
| `workers fixed 47`, `initiated`, `utility` | -1%, -3%, -4% (-8 to +6) | 0% | `utility`: twice the waiting for a core |
| `gpu off`, `gpu 95%` | -7% (-11 to -1), +2% (-5 to +2) | +3%, 0% | GPU 0% and 99% busy |
| `no workers`, `two workers` | +4% (-3 to +11), -3% (-4 to -1) | 0%, -2% | 1.1 and 2.8 cores busy |
| `light frame` | -53% (25 million instructions, not 60) | +3% | 67 million instructions a frame |
| `latency tiers`, `workgroup`, `activity` | -1%, +2%, -6% (-8 to +5) | 0%, -3%, +2% | every call accepted |
| `realtime`, `realtime+workgroup` | +71%, +82% | -2%, -3% | priority 97; 29% and 27% on fast cores |

So nothing but realtime matters on an M4, as expected of a Mac that's cool and at its full clock.

- **The figures agree with each other:** clock × instructions a cycle × time gives the counted instructions within 0.5% in every
  case, and the main thread did 59.9 to 60.0 million a frame (59.1 to 59.3 when realtime).
- **In the Simulator** (iPhone 18 Pro, iOS 27.0) one tap ran all 18 cases three times in 229 s, both display links
  included, and saved the report. Leaving the app ended a run and said so. Its GPU timestamps are no use, so `gpu%` is `-` there.
- **Not shown:** anything of a phone's clock, heat, Game Mode, or CPU energy, or that the made-up frame meets the limit as
  the game does.
