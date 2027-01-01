# zplay

`zplay` is a small game engine in Zig. A program describes each frame as a scene of placed meshes
and a flat layer of panels and text, and zplay draws it with Metal, or without a GPU on its own
tile rasterizer. Windows come from `programs/zwin`, text from `programs/zfont`. There is no C or
Objective-C source; the shaders are in Metal's language, because Metal takes no other.

```sh
zig build demo                        # three toys on a board: point, click, drag, scroll, space
zig build demo -- --png out.png       # one frame, no window; --soft for the software renderer
zig build view -- model.glb           # look at a model: drag, scroll, space for the next clip
zig-out/bin/zplay-crowd 400           # what a frame can hold, after zig build
zig build logo logo-cost              # examples/logo: the moving Z of a login screen, by the engine and without
zig build test                        # units, and the two renderers against each other
```

## Parts

| module | what |
|---|---|
| `mesh` | Shapes made in code, with smooth normals and gloss: ball, rounded box, revolved outline, drum, torus, tube, and a shell for clothes and armour. |
| `scene` | One frame: camera, sun with shadows, sixteen lamps that may be spotlights, haze, and placed meshes that are solid, glass or added light. Projection and picking rays. |
| `metal` | The renderer: shadow map, ambient occlusion, 4x antialiasing in high range, bloom. Three frames in flight; a frame allocates nothing once sizes have settled. |
| `soft` | The same picture without a GPU, less ambient occlusion, bloom and vignette. The reference in tests, and far too slow to play on. |
| `grid` | A board of square cells: colour, pattern, zone outlines and fog on any surface, and the cell under a ray. |
| `glb`, `model` | Models from glTF 2.0 binary files: textured triangles, skins, clips that can be mixed. See below. |
| `rig` | Characters of rigid parts: clips, cross-fades, short clips on top, and springs. |
| `motion` | A clock of equal steps, timed cues, particles, camera shake. |
| `ui` | Panels, rings, soft shadows, text, and pictures from a sheet of your own, as one list of quads. |
| `synth`, `audio` | Sounds made while loading, and a mixer that CoreAudio pulls from without locks or allocation. |
| `zwin.pad` | Controllers: sticks, buttons, presses and held steps, read once a frame. |
| `cpu` (module `zplay_cpu`) | Thread pool, vector lanes and rasterizer, for programs that want no more. |

## Models

```zig
var file = try zplay.glb.read(gpa, bytes, .{});           // checked, within limits, or refused
var model = try zplay.Model.init(gpa, &meshes, &file, .{ .max_side = 512 });
file.dropArt();                                           // the model has copied what it draws
var pose = try model.pose(gpa);
try scene.allowJoints(gpa, 256);
// each frame
model.play(&pose, clip, seconds);
model.settle(&pose);
model.draw(&scene, &pose, where, .{});
```

A file is taken for untrusted input: every offset, count and index is checked, sizes have limits the
caller can lower, and nothing outside the file is ever opened. It loads whole or is refused, as
`BadFile`, `Unsupported` or `TooLarge`. Refused as unsupported: sparse accessors, Draco and
meshopt, points and lines, morph targets, a second set of texture coordinates, cut-out
transparency, more than four joints a vertex. Tangents in a file are ignored and worked out from
the picture's lie on the surface. PNG and JPEG decoding is zbrowse's.

Shading is the engine's own, not a physically based one: roughness becomes gloss, and metal takes
its highlight and some sky from its colour. Clips and skins are tested against three.js on
Khronos' sample models, credited in `testdata/glb`.

## examples/logo

Three pieces that move while a password is checked, and say yes or no. `motion.zig` is arithmetic alone and
gives where each piece is at any moment; `main.zig` draws that with the engine, to PNGs, sheets and raw frames;
`flat.zig` draws the same with zraster's polygons, for a machine where one core does everything, and
`zig-out/bin/logo-cost` measures it. Six ideas are there to compare: `wheel`, `coin`, `orbit`, `layers`, `light`, `clockwork`.

## Rules

- Fill a `Scene` every frame between `begin` and `Stage.draw`. Lists have fixed sizes; what does
  not fit is counted in `dropped`.
- Items that share a mesh are drawn in one call. `Renderer.Limits` sets how many items, quads and
  board cells a frame may have; more is an error.
- Meshes are added while loading. Adding one later makes the next frame copy them all.
- Colours are written as sRGB and lit as linear light.
- Everything runs headless on `zwin`'s fixed clock, so a frame can be compared with another.

## Not here

Editor, scripts, entities, physics, model files other than .glb, level of detail,
music. Real windows and sound are macOS only. The tests check sound as numbers;
nobody's ears are among them.
