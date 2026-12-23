# graphics_lab

Four pieces that show what Zig can do with a picture, each a program with one window: a path
tracer, a fluid, a software rasterizer and a slime mould. All the CPU code is Zig; the two GPU
pieces run Metal kernels, which have to be written in Metal's own language. Windows come from
`programs/zwin`. Nothing is loaded from a file: every scene, colour and shape is made by the code.

```sh
zig build marbles      # or ink, island, mycelium
zig build test         # units, goldens, input, threads, lanes, CPU against GPU
zig build bench        # every piece timed; -- --threads N
zig build island -- --headless --frames 60 --png out.png   # no window; --help lists the rest
```

| | |
|---|---|
| ![Marbles](shots/marbles.jpg) | **Marbles** (`zig build marbles`). A path tracer that sharpens while you hold still. Drag to turn, scroll to zoom, click a marble to focus on it, space for another arrangement, G for CPU or GPU, V for one lane or eight, [ and ] for the lens. |
| ![Ink](shots/ink.jpg) | **Ink** (`zig build ink`). Pigment in water on paper, on the CPU. Move to stir, press to pour, space for a bloom, P for other inks, D for a dark ground, C to clear. Left alone, it paints. |
| ![Island](shots/island.jpg) | **Island** (`zig build island`). About 40,000 triangles with shadows, reflections and 4x antialiasing, with no GPU. Drag, scroll, click to plant a tree, space for another island, left and right for the hour, N for night, T to stop time, R to stop turning. |
| ![Mycelium](shots/mycelium.jpg) | **Mycelium** (`zig build mycelium`). 1.5 million agents that each follow a scent, on the GPU. Move to lure them, press to pull, right button to scatter, space to start again. |

Escape closes any of them. The window's title shows the frame rate.

## Measured

`zig build bench -- --threads 3` on an Apple M2 (4 fast cores, 4 slow), 1100x720, Zig 0.17.0
ReleaseFast. **Provisional: the machine was busy (load 47)**, so wall times and frame rates are
far worse than on an idle one. Milliseconds of CPU, summed over the threads, are the steadier
column, but they too include time on slow cores and in shared caches.

| | frame | fps | CPU per frame |
|---|---|---|---|
| Marbles, 1 lane, 1 thread | 1222 ms | 1 | 658 ms |
| Marbles, 8 lanes, 1 thread | 600 ms | 2 | 240 ms |
| Marbles, 8 lanes, 3 threads | 181 ms | 6 | 250 ms |
| Marbles, GPU | 5.3 ms | 189 | |
| Ink, 8 lanes, 1 thread | 78 ms | 13 | 37 ms |
| Ink, 8 lanes, 3 threads | 39 ms | 26 | 43 ms |
| Ink, pressure solver only, 1 lane | | | 11.1 ms |
| Ink, pressure solver only, 8 lanes | | | 4.3 ms |
| Island, 1 lane, 1 thread | 563 ms | 2 | 287 ms |
| Island, 8 lanes, 1 thread | 350 ms | 3 | 121 ms |
| Island, 8 lanes, 3 threads | 120 ms | 8 | 122 ms |
| Mycelium, 300,000 agents, 3 threads | 45 ms | 22 | 57 ms |
| Mycelium, 300,000 agents, GPU | 1.9 ms | 522 | |
| Mycelium, 1,500,000 agents, GPU | 3.7 ms | 270 | |

"1 lane" is the same source compiled for vectors of one, not a separately tuned scalar program.
Eight lanes cost 2.4 to 2.7 times less CPU than one, on registers that hold four floats. GPU
rows are the GPU's own time for the frame and leave out showing it.

## What Zig made easy

- **One kernel, any width.** `Lanes(n)` in `programs/zplay/src/simd.zig` is 100 lines. The tracer, the
  rasterizer and the island's shading are written once over it; `Tracer(1)` and `Tracer(8)` are
  the scalar and vector programs, and a test holds them to the same picture.
- **One struct for two processors.** The scene is an `extern struct` written by Zig into memory
  the GPU reads. No serialization, no bindings generator.
- **Cocoa and Metal without a line of C.** `objc_msgSend` cast to the right function type at
  compile time is the whole bridge (`zwin/src/macos/objc.zig`).
- **Tests that see pictures.** Everything runs headless on a fixed clock, so a frame is a value
  to compare. The same frame comes out on 1 and 3 threads, pixel for pixel. The tests found a
  stroke that began in the window's corner and a village that came out with three houses.
- **Safety where it counts.** The suite runs optimized with overflow and bounds checks on, the
  shipped programs without.

## What was painful

- **No gather.** `@Vector` cannot load from many addresses. Each lane fetches its marble,
  shadow texel or terrain height by itself, and fluid advection stays one cell at a time.
- **`@sin`, `@cos` and `@exp` on vectors call libm once a lane.** Fast kernels need their own
  approximations.
- **Metal shaders are not Zig.** The tracer and the mould exist twice, in Zig and in Metal, kept
  together by a test. Zig has no Metal target.
- **Vector ergonomics.** No operators on structs, so vector maths reads as method chains; `and`
  and `or` do not work on vectors of bool; a lane needs a compile-time index.
- **`objc_msgSend` is unchecked.** A wrong argument type compiles and corrupts memory.
- **A moving standard library.** Mutexes, timers and sleep changed or left between versions, so
  the thread pool stands on pthreads.

## Worth building further

1. **A game core around Island's shape.** The parts a small 3D game needs are here and tested:
   window and input (`zwin`), a job pool, a deterministic clock with scripted input, a mesh
   builder and a lens. Put a Metal renderer behind the same mesh and keep the software one for
   tests, thumbnails and machines without a GPU. It still needs sound output on macOS
   (`programs/audio_forge` has filters and a processing graph, but only an ALSA backend), textures and
   skinned models, collision, controllers, and an iOS window.
2. **`zwin` as the shared window**, with a zwp backend so programs run on zigix unchanged.
3. **`Lanes` as a small library.** It is the most reusable idea here.

Software rendering is worth keeping for tools, tests and zigix, whose desktop is drawn by the CPU. For a game on a Mac or an iPhone, the GPU column settles it.

## Tests

`zig build test`: golden pictures in `goldens/` at 220x144 (drift locks with a small tolerance;
`-Dupdate-goldens=true` rewrites them, then look at them), the same frame on 1 and 3 threads, one
lane against eight, the CPU's Marbles and Mycelium against the GPU's, scripted mouse and keys,
the rasterizer covering a random mesh with neither gap nor overlap, pressure that removes
divergence, and twelve islands that come out whole.
