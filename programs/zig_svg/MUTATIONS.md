# Mutation tests

Each mutation breaks one rule in a copy of the sources and runs the tests that should notice.
Reproduce, from this folder (WORKDIR must not exist):

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig .. WORKDIR [NAME...]
```

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 53 mutations, 53 red; the unchanged copy (`none`)
passes. A test that no longer ends within two minutes or 3 GiB counts as red.

What the first runs changed:

- `raster-work`, `element-work`: other charges stopped the documents first. Each has one of its own now.
- `gradient-reflect`, `gradient-focus`, `gradient-linear-light`, `clip-of-clip`: no stored file
  used them. Files of resvg that do were added.
- `mask-luminance`, `mask-region`, `blend-soft-light`: resvg's files have white masks, content inside
  the region, and colours that the change leaves alone. Tests with values from the specifications
  were added.
- `point-work`, `css-attributes-work`: another charge or limit stopped the documents first. Each has a
  document of its own now.
- `dash-budget` survived once every point was paid for as it is made. The budget was not needed any
  more and is gone.
- `xml-end-tag` first left the parser at a place where the next rule refused the document.

| Mutation | File | Before | After | Tests with |
|---|---|---|---|---|
| raster-winding | raster.zig | `if (rule == .nonzero) winding` | `if (rule == .evenodd) winding` | resvg |
| raster-partial-pixel | raster.zig | `acc[ia + 1] += fa;` | `acc[ia] += fa;` | whole-pixel |
| raster-crisp-tie | raster.zig | `@floor(start + 0.5)` | `@ceil(start - 1.5)` | resvg |
| raster-work | raster.zig | `try work.spend(active.items.len * 8);` | (removed) | hostile |
| dash-zero-start | path.zig | `while (left > 0 and left >= pattern[first])` | `while (left >= pattern[first])` | resvg |
| join-step | path.zig | `@max(min_step,` | `@max(0,` | hostile |
| marker-halfway | marker.zig | `(from + to) / 2` | `from` | resvg |
| marker-clip | marker.zig | `if (cut) .{ .m = m,` | `if (cut and w < 0) .{ .m = m,` | resvg |
| marker-loop | marker.zig | `if (!try r.enter(id)) continue;` | `try r.active.append(r.gpa, id);` | hostile |
| gradient-reflect | shader.zig | `if (u > 1) 2 - u else u` | `u` | resvg |
| gradient-focus | shader.zig | `if (g.fr + t * g.dr >= 0)` | `if (t < 9)` | resvg |
| gradient-linear-light | server.zig | `if ((try r.styleAt(id, st.viewport)).linear)` | `if (false)` | resvg |
| pattern-origin | server.zig | `m.mul(.translate(b.x0, b.y0))` | `m` | resvg |
| pattern-loop | server.zig | `if (!try r.enter(source)) return .nothing;` | `try r.active.append(r.gpa, source);` | hostile |
| mask-luminance | render.zig | `[3]f32{ 0.2125, 0.7154, 0.0721 }` | `[3]f32{ 0.3333, 0.3333, 0.3333 }` | mask: |
| mask-region | render.zig | `.{ -10, -10, 120, 120 }` | `.{ 0, 0, 100, 100 }` | mask: |
| clip-rule | render.zig | `s.clip_rule, .{ .solid` | `.nonzero, .{ .solid` | resvg |
| clip-of-clip | render.zig | `if (!try r.applyClip(more, st, box, to)) return false;` | (removed) | resvg |
| use-loop | render.zig | `if (!try r.enter(to)) return;` | `try r.active.append(r.gpa, to);` | hostile |
| element-work | render.zig | `try r.visit(id); const tag = r.d.tags[id];` | `const tag = r.d.tags[id];` | hostile |
| layer-memory | render.zig | `if (bytes > r.memory.*) return error.TooComplex;` | (removed) | hostile |
| opacity | render.zig | `try r.composite(&own, canvas, opacity, mode);` | `try r.composite(&own, canvas, 1, mode);` | resvg |
| blend-soft-light | shader.zig | `b - (1 - 2 * s) * b * (1 - b)` | `b - (1 - s) * b * (1 - b)` | blend: |
| picture-nesting | picture.zig | `if (r.nesting >= r.image_limits.max_nesting)` | `if (false)` | hostile |
| picture-measured | picture.zig | `.nesting = r.nesting + 1, .depth` | `.nesting = 0, .depth` | hostile |
| picture-work | picture.zig | `const svg = Svg.parseShared(bytes, .{}, .{ .gpa = r.gpa, .work = r.work,` | `var free: @import("work.zig").Work = .{ .left = r.work.left }; const svg = Svg.parseShared(bytes, .{}, .{ .gpa = r.gpa, .work = &free,` | hostile |
| picture-unpacking | picture.zig | `try r.work.spend(most * 4);` | `try r.work.spend(most / 64);` | hostile |
| depth | render.zig | `if (st.depth >= r.max_depth)` | `if (st.depth >= r.max_depth + 60_000)` | hostile |
| clip-depth | render.zig | `const st = try r.below(up); try r.visit(id); // A clip` | `const st = up; try r.visit(id); // A clip` | hostile |
| mask-depth | render.zig | `const st = try r.below(up); try r.visit(id); if (!try r.enter(id))` | `const st = up; try r.visit(id); if (!try r.enter(id))` | hostile |
| clip-visit | render.zig | `try r.visit(id); // A clip` | `// A clip` | hostile |
| mask-visit | render.zig | `try r.visit(id); if (!try r.enter(id))` | `if (!try r.enter(id))` | hostile |
| switch-visit | render.zig | `try r.visit(c);` | (removed) | hostile |
| marker-visit | marker.zig | `try r.visit(id);` | (removed) | hostile |
| stop-visit | server.zig | `try r.visit(s);` | (removed) | hostile |
| holder-work | server.zig | `try r.work.spend(@as(u64, v.len) * 8);` | (removed) | hostile |
| text-cost | doc.zig | `cost += v.text.len * 4;` | `cost += 0;` | hostile |
| font-work | doc.zig | `d.value.len * 4 else 0` | `d.value.len * 0 else 0` | hostile |
| declaration-work | doc.zig | `try work.spend(100 + if` | `try work.spend(0 + if` | hostile |
| inherit-root | doc.zig | `if (id != 0 and isProperty` | `if (isProperty` | hostile |
| point-work | path.zig | `try l.work.spend(20);` | (removed) | hostile |
| point-count | path.zig | `if (l.points.items.len == max_points) return error.TooComplex;` | (removed) | hostile |
| css-length | css.zig | `if (list.items.len == max_compounds) return false;` | (removed) | hostile |
| css-text-work | css.zig | `try work.spend(v.len * 2);` | (removed) | hostile |
| css-search-work | css.zig | `try work.spend(@as(u64, v.len) * a.value.len);` | (removed) | hostile |
| css-attributes-work | css.zig | `try work.spend(d.nodes[id].attribute_count * @as(u64, 1 + name.len / 16));` | (removed) | hostile |
| css-sibling-work | css.zig | `try work.spend(1); if (d.nodes[at].kind` | `try work.spend(0); if (d.nodes[at].kind` | hostile |
| xml-namespaces | xml.zig | `return a.len == b.len and (a.len == 0 or a.ptr == b.ptr);` | `return a.len == b.len and (a.len == 0 or (a.ptr[a.len - 1] == b.ptr[b.len - 1] and std.mem.eql(u8, a, b) and false));` | hostile |
| css-specificity | css.zig | `return a.specificity < b.specificity;` | `return a.specificity > b.specificity;` | resvg |
| viewbox-slice | values.zig | `if (a.slice) @max(sx, sy)` | `if (a.slice) @min(sx, sy)` | resvg |
| xml-end-tag | xml.zig | `if (!std.mem.eql(u8, try p.name(), o.name)) {` | `if ((try p.name()).len > o.name.len + 9) {` | XML |
| xml-prefix | xml.zig | `return p.fail("a prefix that is not declared");` | `return p.s[0..0];` | XML |
| xml-less-than | xml.zig | `return p.fail("'<' in an attribute value");` | `{}` | XML |
