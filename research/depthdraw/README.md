# depthdraw: a depth copy drawn by the pass that uses it

The game copies its whole depth and stencil texture, and the next pass loads the copy as its depth target. The copy
is stored to memory and at once loaded back into the GPU's tiles. Can the pass draw the copy itself instead, with the
same bits, and is that cheaper?

**Yes on an M4, by about 0.23 ms of GPU time a frame. Not measured on a phone.** The shim can do it with
`SP_DEPTH_DRAW=1`, off by default ([how](../../docs/internals/shims.md#a-depth-copy-drawn-sp_depth_draw)).

`main.m` makes the same calls around made-up passes, with our own shaders, at the size, formats, usage bits, and load
and store actions of the real ones, and includes the shim's own source, so its hooks' cost is counted. It compares no
hooks at all, the hooks with nothing taken, and the copy drawn, in turn. `./run.sh [gpu|energy|cpu]` runs it.

## Results

Apple M4, macOS 27.3. Medians; in brackets the quartiles of the pairs' differences from no hooks.

| | No hooks | Hooks, off | Copy drawn |
|---|---|---|---|
| GPU ms, four passes around the copy, smooth surfaces (41 rounds) | 1.379 | 1.376 | 1.153: **-0.230** [-0.251, -0.199] |
| the same, noise that doesn't compress (41) | 1.974 | 2.010 | 1.736: **-0.244** [-0.292, -0.208] |
| GPU mJ, smooth (15 rounds of 240) | 9.71 | 9.57 | 8.31: **-1.33** [-1.70, -1.09] |
| GPU mJ, noise (15) | 14.82 | 14.89 | 11.81: **-3.24** [-3.44, -1.75] |
| CPU us, a frame of 78 render, 9 compute, and 5 copy passes (3 runs of 251) | 442 to 468 | +5.6 to +7.4 | +12.9 to +13.8 |

- The energy is the chip's own count (IOReport's `GPU Energy`), and doesn't have the memory's in it.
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
