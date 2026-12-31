# depthdraw: a depth copy drawn by the pass that uses it

The game copies its whole depth and stencil texture, and the next pass loads the copy as its depth target. The copy
is stored to memory and at once loaded back into the GPU's tiles. Can the pass draw the copy itself instead, with the
same bits, and is that cheaper?

**Yes on an M4, by about 0.22 ms of GPU time a frame. Its saving isn't measured on a phone.** The shim does it by
default on iPhone and iPad (`SP_DEPTH_DRAW`, [how](../../docs/internals/shims.md#a-depth-copy-drawn-sp_depth_draw)).

`main.m` makes the same calls around made-up passes, with our own shaders, at the size, formats, usage bits, and load
and store actions of the real ones, and includes the shim's own source, so its hooks' cost is counted. It compares no
hooks at all, the hooks with nothing taken, and the copy drawn, in turn. `./run.sh [gpu|energy|cpu]` runs it.

## Results

Apple M4, macOS 27.3, command buffers that don't retain what they use, as the game has calls to make (`RETAINED=1` for the
other kind: the same, -0.223 and -0.230 ms). Medians; in brackets the quartiles of the pairs' differences from no hooks.

| | No hooks | Hooks, off | Copy drawn |
|---|---|---|---|
| GPU ms, four passes around the copy, smooth surfaces (41 rounds, the first of 3 runs) | 1.372 | 1.368 | 1.145: **-0.219** [-0.252, -0.203] |
| the same, noise that doesn't compress (41, the first of 3) | 1.736 | 1.734 | 1.519: **-0.228** [-0.246, -0.202] |
| GPU mJ, smooth (15 rounds of 240) | 8.15 | 7.82 | 6.13: **-1.9** [-2.5, -1.2] |
| GPU mJ, noise (15) | 10.07 | 10.58 | 9.16: **-1.5** [-2.4, -0.4] |
| CPU us, a frame of 78 render, 9 compute, and 5 copy passes (3 runs of 251) | 377 to 383 | +9.0 to +9.9 | +13.5 to +14.4 |

- The other two GPU runs gave -0.223 and -0.227 ms smooth, and -0.232 and -0.225 noise.
- The Mac wasn't idle for the energy: hooks that take nothing came out 0.4 to 0.5 mJ below none, so it's good to about that.
- The energy is the chip's own count (IOReport's `GPU Energy`), and doesn't have the memory's in it.
- The whole Mac's power says more than the GPU's own count, which leaves the memory out: -3.5 mJ a frame, 95% -6.1 to -0.8
  (22 pairs of 3 s, 6 frames 60 times a second, smooth surfaces, the Mac's own sensor read ten times a second, lower in
  19 of 22). Other apps were running, so an earlier run of 9 pairs was too noisy to say. This part isn't in `run.sh`.
- The CPU's quartiles are wider than its difference; the three runs agree on the medians.
- An iPhone's GPU is another one, with other clocks and memory: none of this says what it saves there.

## What a drawn depth can't be

A fragment's depth isn't always stored as it was given. On the M4: -0 becomes 0, what's outside 0 to 1 is clamped,
and a fragment whose depth is NaN is dropped, its stencil with it. Every other value, denormals included, comes out
bit for bit. No drawing leaves such a value in a depth texture, whatever the depth bias, clamp, or viewport
(`DepthDrawTests`), only a clear or a copy, so the shim follows those, and tries the draw on the device's GPU first.

## Not done: joining two passes on one target

Where a pass ends and the next begins on the same target, joining them would save a store and a load. But a shader may
read the texture its pass draws in: in two passes it gets what the first one stored, joined it gets what was in memory
before (0.25 against 0.125 in our test, with no complaint from Metal's validation). When a draw shows that it reads it,
draws before it have already covered the first pass's pixels, so they can't be given back, and nothing earlier says it
will come. So it can't be shown to be exact at run time.
