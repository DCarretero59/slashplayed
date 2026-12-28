# staytest: does playing silence keep a game connected while it's away?

Two minutes in another app, and the game is logged out: iOS suspends it after about 30 s, it answers nobody, and the
server hangs up. An app that plays audio isn't suspended. Is that also so for one that plays silence, and does
the rest of the shims get along with it ([how](../../docs/internals/shims.md#staying-connected-sp_stay_connected))?

**Yes in the Simulator, until the shim's own 5 minutes are up. Not tried on a phone, nor with the game.**

`main.m` is a toy that does what matters here the way the game does: a main loop of its own that shares the main thread
with UIKit and waits for a thread that draws, a sound, and a connection served by a thread that needs nothing of the
main loop. It includes the shims' own sources. `server.py` is the other end, and hangs up after 60 s without an answer.
`build.sh` builds it, and its header says how to run it.

## The Simulator doesn't suspend as a phone does

- **An app with the audio background mode is never suspended there.** `runningboardd`, which decides, writes the
  decision down and skips it: "Ignoring suspend because this process is simulated and has background audio
  capabilities". So that line, not whether the app went on, is the answer for such an app:
  `xcrun simctl spawn <udid> log show --last 10m --debug --info --predicate 'process == "runningboardd" AND eventMessage CONTAINS "uspend"'`.
- **One that has played any sound is never even to be suspended there**, with the background mode or without: it keeps
  two assertions (`AudioRecording`, `MediaPlayback`) for good, also with its units stopped or disposed of and its
  session deactivated. A phone does suspend the game with its sound stopped. So the comparison without
  `SP_STAY_CONNECTED` needs the toy without its sound (`nosound`), and that iOS suspends the game once the silence ends
  is for a phone to show ("NOT SUSPENDED" in the log if it doesn't).
- It has no battery, no thermal state, no memory limit in the background, and no CPU limit there.

## Results

iPhone 17 Simulator, iOS 27.0, on an M4. Seconds after leaving.

| | iOS decided to suspend it | Answered the server |
|---|---|---|
| Off, without the background mode (the app as it was) | after 32 s | until then; the server hung up |
| Off, with the background mode | after 32 s | (it wasn't suspended, see above) |
| `awake`, back after 91 s | never | throughout |
| `awake`, left alone for 396 s | never (see above) | throughout; the silence ended at 300 s |
| `awake`, with a sound of its own, and a server that went away after 135 s | never (see above) | until then, and the silence ended with it |

- The background mode alone changes nothing: the decision came at the same second with it and without it.
- The toy's sound, which it restarts every 7 s, never played while it was away, and played again on the way back.
- The GPU gate parked nothing for good: drawing went on at once each time, also after six switches in a row.
- The toy used about 0.01 s of CPU time a second while away. That says nothing of the game.

## What only a phone and the game can show

- Whether iOS keeps the game running for silence, on battery and with the screen locked too, and suspends it afterwards.
- Whether the server keeps the player logged in: the game's own loop doesn't run while it's away, only its other threads.
- What that costs in battery, CPU time, and memory.
