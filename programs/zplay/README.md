# zplay

`zplay` is a small game engine in Zig. A program describes each frame as a scene of placed meshes
and a flat layer of panels and text, and zplay draws it with Metal, or without a GPU on its own
tile rasterizer. Windows come from `programs/zwin`, text from `programs/zfont`. There is no C or
Objective-C source; the shaders are in Metal's language, because Metal takes no other.

```sh
zig build demo                        # three toys on a board: point, click, drag, scroll, space
zig build demo -- --png out.png       # one frame, no window; --soft for the software renderer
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
| `rig` | Characters of rigid parts: clips, cross-fades, short clips on top, and springs. |
| `motion` | A clock of equal steps, timed cues, particles, camera shake. |
| `ui` | Panels, rings, soft shadows and text as one list of quads. |
| `synth`, `audio` | Sounds made while loading, and a mixer that CoreAudio pulls from without locks or allocation. |
| `cpu` (module `zplay_cpu`) | Thread pool, vector lanes and rasterizer, for programs that want no more. |

## Rules

- Fill a `Scene` every frame between `begin` and `Stage.draw`. Lists have fixed sizes; what does
  not fit is counted in `dropped`.
- Meshes are added while loading. Adding one later makes the next frame copy them all.
- Colours are written as sRGB and lit as linear light.
- Everything runs headless on `zwin`'s fixed clock, so a frame can be compared with another.

## Not here

Editor, scripts, entities, physics, skinned meshes, model and texture files, level of detail,
music, controllers. Real windows and sound are macOS only. The tests check sound as numbers;
nobody's ears are among them.
