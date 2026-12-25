# Who decodes or encodes pictures in this repository, and what to do about it

Surveyed on 25 Dec 2026. Nothing here has been changed: each program belongs to others.

| Program | Has | Step |
|---|---|---|
| `zbrowse/src/image` | Its own PNG, JPEG, GIF and WebP decoders (first frame only) into a premultiplied `zraster.Surface`; the lossy and lossless WebP decoders here started from its | 1 |
| `zplay` | Copies zbrowse's `png.zig` and `jpeg.zig` at build time, for glTF textures | 2 |
| `zig_pdf_engine/src/render/image.zig` | `JpegDecoder` returns a flat grey picture instead of the JPEG | 3 |
| `zig_inference/src/image.zig` | `stb_image` and `stb_image_write`, which are C | 4 |
| `zig_pdf_generator/src/image.zig` | Its own PNG decoder without interlacing, 16 bits cut to 8; JPEG is embedded as it is, which is right. `pdf_extract.zig` has its own PNG writer | 5 |
| `zwin/src/png.zig`, `zig-qrcode/src/png.zig`, `zig_video/src/writers.zig` | Three small PNG writers for RGB; zraster's test harness, and so the UIs' golden pictures, imports zig-qrcode's | 6 |
| zcomp, graphics_lab, zterm_ui, zmonitor_ui | Only the harness's PNGs | with 6 |
| zig_docx, zig_ai, http_sentinel, zterm_plex | Look at the first bytes and pass the file on | none |

## Steps, each by itself

1. **zbrowse.** Replace `png.zig`, `jpeg.zig`, `gif.zig` and `webp.zig` by one call in `decode.zig`:
   `zig_image.decode` with `.damage = .keep`, `.limits = .{ .max_side = 16384 }`, then
   `toPremultipliedArgb` into the surface. `Damaged` becomes `BadImage`. It gains colour profiles,
   EXIF orientation, AVIF, and `Animation` for pictures that move. JPEG pixels change by small
   amounts (libjpeg's arithmetic instead of floating point), so its golden pictures need a new
   look. SVG stays where it is. Its sandboxed process must have the memory of `Limits.max_memory`.
2. **zplay**, before zbrowse deletes the files it copies: `picture.zig` calls `zig_image.decode` with
   `.to_srgb = false` and `.orient = false`, as glTF asks for a texture's stored values.
3. **zig_pdf_engine.** Decode DCT streams with `.to_srgb = false, .orient = false`: right for grey
   and RGB. For CMYK a PDF's own `/Decode` array and colour space decide what the values mean, and
   `decode` gives RGB; an option to get the stored CMYK has to be added here first.
4. **zig_inference.** `decode` and `encode.png`/`encode.jpeg` cover both stb files, which can then
   go, and with them libc for this part.
5. **zig_pdf_generator.** `zig_image.decode` for PNG, then its own split into RGB and `/SMask`.
   It also builds for wasm32, and `decode` brings in every format, AV1 included: measure the
   module, and if it matters add a choice of formats here first.
6. **The PNG writers.** `encode.png` takes RGBA. Golden pictures compared by file bytes change;
   those compared by pixels do not. Move the harness last, on its own.

Until step 1, a fault found in zbrowse's decoders has to be mended in both places.
