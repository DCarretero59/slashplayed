# colordraw: a colour copy that's drawn, not copied

The game draws a full-screen pass into one texture (S), copies all of it to another (D), and the next pass draws on in S
while it reads D. So the same pixels are stored twice, and loaded once. Can the first pass draw straight into D, and
the next one start by drawing D back into S, with the same bits in both, and is that cheaper?

**Yes on an M4, by 0.20 to 0.41 ms of GPU time a frame. Its saving isn't measured on a phone.** The shim does it by
default on iPhone and iPad (`SP_COLOR_DRAW`, [how](../../docs/internals/shims.md#a-colour-copy-drawn-sp_color_draw)).

`main.m` makes the same calls around made-up passes, with our own shaders, at the size, formats, usage bits, and load
and store actions of the real ones, and includes the shim's own source, so its hooks' cost is counted. It compares no
hooks at all, the hooks with nothing held, and the copy drawn, in turn. `./run.sh [gpu|energy|cpu]` runs it.

## Results

Apple M4, macOS 27.3, command buffers that don't retain what they use, as the game has calls to make (`RETAINED=1` for the
other kind: about the same, -0.394, -0.391, and -0.202 ms). Medians; in brackets the quartiles of the pairs' differences from no hooks.

| | No hooks | Hooks, off | Copy drawn |
|---|---|---|---|
| GPU ms, the two passes and the copy, smooth surfaces (41 rounds, the first of 3 runs) | 0.862 | 0.860 | 0.464: **-0.398** [-0.420, -0.366] |
| the same, noise that doesn't compress (41, the first of 3) | 0.964 | 0.966 | 0.557: **-0.413** [-0.422, -0.401] |
| the same, smooth, the next pass drawing over a third of the target (41, the first of 3) | 0.731 | 0.733 | 0.497: **-0.236** [-0.251, -0.216] |
| GPU mJ, smooth (15 rounds of 240) | 1.70 | 1.68 | 0.99: **-0.69** [-0.80, -0.26] |
| GPU mJ, noise (15) | 2.26 | 1.99 | 1.17: **-1.09** [-1.63, -0.56] |
| GPU mJ, smooth, over a third of the target (15) | 1.23 | 1.13 | 1.04: **-0.23** [-0.26, -0.10] |
| CPU us, a frame of 78 render, 9 compute, and 5 copy passes (3 runs of 251) | 380 to 457 | +2.4 to +8.7 | +8.3 to +18.8 |

- The other two GPU runs gave -0.394 and -0.390 ms smooth, -0.389 and -0.402 noise, and -0.210 and -0.200 over a third.
- How much of the target the game's next pass draws over isn't known: the less it is, the less is saved.
- The energy is the chip's own count (IOReport's `GPU Energy`), and doesn't have the memory's in it. It's good to
  about 0.3 mJ: that's how far the hooks that hold nothing came out from none, so the third of the target shows little.
- The whole Mac's power says more than the GPU's own count, which leaves the memory out: -4.0 mJ a frame, 95% -5.3 to -2.6
  (22 pairs of 3 s, 12 frames 60 times a second, smooth surfaces, the Mac's own sensor read ten times a second, lower in
  20 of 22). Other apps were running, so an earlier run of 9 pairs was too noisy to say. This part isn't in `run.sh`.
- The CPU's quartiles are wider than its difference.
- An iPhone's GPU is another one, with other clocks and memory: none of this says what it saves there.

## The bits

A half drawn from a texture comes out bit for bit on the M4, NaNs included: all 65,536 values, in each channel. The shim
tries that on the device's GPU first, and does nothing if one differs.

## Tried, and worth nothing

On the same M4, in a longer replay (not kept here) of the frame's full-screen passes at their sizes and formats, with the
same pixels each time, none of these moved the median by more than 0.035 ms, up as often as down:

- leaving out loads that the pass draws over anyway, and clears;
- not storing the depth and stencil that the shading passes only test against;
- leaving out the visibility result buffer that no draw uses;
- making the same copy with a draw instead of a blit, still stored and loaded.
