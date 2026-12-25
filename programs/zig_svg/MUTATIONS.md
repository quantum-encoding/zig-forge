# Mutation tests

Each mutation breaks one rule in a copy of the sources and runs the tests that should notice.
Reproduce, from this folder (WORKDIR must not exist):

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig .. WORKDIR [NAME...]
```

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 130 mutations, 130 red; the unchanged copy (`none`)
passes. A test that no longer ends within four minutes or 3 GiB counts as red.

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
- `text-ligature-span`, `text-shifts`, `text-no-point-on-curve`, `text-letters`, `text-chunk-work`,
  `text-shaping-work`, `text-glyph-work`, `font-bolder`, `text-lines-paint`, `pictures-fonts`: none of
  the stored pictures depends on them, or another limit came first. Each has a case of its own.
- Of the filters, `filter-colours-divided`, `filter-atop`, `filter-kernel-target`, `filter-light-edges`,
  `filter-hidden`, `filter-loop`, `filter-stitch`, `filter-step-work`, `filter-table-work`, `filter-entry-work`
  and `filter-far-parts` survived the pictures or stopped at another limit first. Each has a value or a
  document of its own. The level that `feImage` adds to the depth is not in the list: the element it
  shows adds one as well.
- `font-instead-trait` was first recorded as red because all tests, run without a filter, took longer than
  allowed. It has a test, and the time allowed is twice as long.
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
| opacity | render.zig | `try r.composite(own, canvas, opacity, mode);` | `try r.composite(own, canvas, @max(1, opacity), mode);` | resvg |
| blend-soft-light | shader.zig | `b - (1 - 2 * s) * b * (1 - b)` | `b - (1 - s) * b * (1 - b)` | blend: |
| picture-nesting | picture.zig | `if (r.nesting >= r.image_limits.max_nesting)` | `if (false)` | hostile |
| picture-measured | picture.zig | `.nesting = r.nesting + 1, .depth` | `.nesting = 0, .depth` | hostile |
| picture-work | picture.zig | `const svg = Svg.parseShared(bytes, .{ .fonts = r.fonts }, .{ .gpa = r.gpa, .work = r.work,` | `var free: @import("work.zig").Work = .{ .left = r.work.left }; const svg = Svg.parseShared(bytes, .{ .fonts = r.fonts }, .{ .gpa = r.gpa, .work = &free,` | hostile |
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
| text-white-space | text.zig | `b.to -= 1; };` | `p.from += 1; };` | None |
| text-ends | text.zig | `if (!keeps(l, b) and l.last(b)) { b.to -= 1;` | `if (!keeps(l, b) and l.last(b)) { b.to -= 0;` | None |
| text-anchor | text.zig | `.middle => -width / 2,` | `.middle => -width / 3,` | text |
| text-hidden-places | text.zig | `if (std.mem.eql(u8, v, "none")) continue;` | `if (std.mem.eql(u8, v, "no")) continue;` | text |
| text-rotate-last | text.zig | `v.* = angle orelse break;` | `v.* = angle orelse break; angle = 0;` | resvg |
| text-ligature-span | text.zig | `k.element = c.elementAt(k.start);` | `k.element = c.elementAt(k.end - 1);` | text |
| text-right-to-left | text.zig | `if (rtl) b.start < a.start else` | `if (rtl) a.start < b.start else` | resvg |
| text-next-cluster | text.zig | `const next = if (item.rtl()) before else` | `const next = if (!item.rtl()) before else` | resvg |
| text-other-font | text.zig | `break :blk l.set.instead(c.text[x.start], used[0..tries]);` | `break :blk if (tries == 0) l.set.instead(0, used[0..tries]) else null;` | resvg |
| text-upright | text.zig | `if (upright(c.text[k.start])) {` | `if (!upright(c.text[k.start])) {` | resvg |
| text-shifts | text.zig | `s.y = -right;` | `s.y = right;` | text |
| text-length | text.zig | `/ (s.count - 1) else 0;` | `/ s.count else 0;` | resvg |
| text-baseline-super | text.zig | `- e.shift.super * f.superscript * k` | `+ e.shift.super * f.superscript * k` | resvg |
| text-hanging | text.zig | `.hanging => f.ascent * 0.8,` | `.hanging => f.ascent,` | resvg |
| text-underline | text.zig | `else -f.underline * k, f` | `else f.underline * k, f` | None |
| text-lines-paint | text.zig | `l.line(s, style, if (vertical) tall / 2` | `l.line(s, if (vertical) style else e.style, if (vertical) tall / 2` | text |
| text-box | text.zig | `try r.paintIn(e.id, &p, l.box, l.within(e.style), t); if (e.lines[2])` | `try r.paintIn(e.id, &p, p.bounds(.identity), l.within(e.style), t); if (e.lines[2])` | resvg |
| text-no-point-on-curve | text.zig | `for (@intFromBool(pts[begin].on)..pts.len)` | `for (1..pts.len)` | None |
| text-path-direction | text.zig | `mul(2 * u * v)` | `mul(u * v)` | text |
| text-path-length | text.zig | `if (c > 0) f.start *= total / c` | `if (c > 0) f.start *= 1` | text |
| text-path-end | text.zig | `if (!(along >= 0 and along <= f.total)) return null;` | `if (!(along >= 0)) return null;` | text |
| text-letters | text.zig | `if (n == max_chars) return error.TooComplex;` | (removed) | hostile |
| text-memory | text.zig | `if (bytes > l.r.memory.*) return error.TooComplex; l.r.memory.* -= bytes; l.taken += bytes;` | `_ = .{ l, bytes };` | hostile |
| text-depth | text.zig | `const st = try r.below(st_up);` | `const st = st_up;` | hostile |
| text-chunk-work | text.zig | `try l.r.work.spend(c.text.len * 300 + 2000);` | (removed) | hostile |
| text-shaping-work | text.zig | `try r.work.spend(2000 + (end - start) * 400);` | (removed) | hostile |
| text-glyph-work | text.zig | `try r.work.spend(3000);` | (removed) | hostile |
| font-family | fonts.zig | `if (std.ascii.eqlIgnoreCase(n, name)) break;` | `if (std.mem.eql(u8, n, name)) break;` | text |
| font-slant | fonts.zig | `.italic => .{ .italic, .oblique, .normal },` | `.italic => .{ .normal, .oblique, .italic },` | resvg |
| font-weight-order | fonts.zig | `return sided(want, have, want <= 500);` | `return sided(want, have, want <= 900);` | weights |
| font-bolder | style.zig | `if (parent < 350) 400` | `if (parent < 250) 400` | text |
| font-instead-trait | fonts.zig | `if (p.slant != first.slant and p.weight != first.weight and p.stretch != first.stretch) continue;` | `if (p.slant != first.slant or p.weight != first.weight) continue;` | text |
| pictures-fonts | picture.zig | `.{ .fonts = r.fonts }` | `.{}` | text |
| css-specificity | css.zig | `return a.specificity < b.specificity;` | `return a.specificity > b.specificity;` | resvg |
| viewbox-slice | values.zig | `if (a.slice) @max(sx, sy)` | `if (a.slice) @min(sx, sy)` | resvg |
| filter-linear-light | effect.zig | `} else if (s.linear != s.want) convert(out[a..b], s.want);` | `}` | resvg |
| filter-last-linear | filter.zig | `if (s.steps[made.len - 1].leaves) {` | `if (false) {` | resvg |
| filter-colours-divided | effect.zig | `const c = straight(p.*); switch (op) {` | `const c = [4]u8{ zr.color.red(p.*), zr.color.green(p.*), zr.color.blue(p.*), zr.color.alpha(p.*) }; switch (op) {` | filters |
| filter-table | filter.zig | `break :blk from + (next - from) * rest;` | `break :blk from + (next - from) * @floor(rest);` | filters |
| filter-arithmetic | effect.zig | `@as(F4, @splat(k[0])) * x * y` | `@as(F4, @splat(k[0])) * x` | filters |
| filter-atop | effect.zig | `sum(zr.color.scale(s, da), zr.color.scale(d, 255 - sa))` | `zr.color.scale(s, da)` | filters |
| filter-kernel-turned | filter.zig | `std.mem.reverse(f32, v);` | (removed) | filters |
| filter-kernel-target | effect.zig | `@as(i64, @intCast(i)) - c.target[0], within.width()` | `@as(i64, @intCast(i)), within.width()` | filters |
| filter-edge-mirror | effect.zig | `2 * @as(i64, size) - 1 - k` | `2 * @as(i64, size) - 2 - k` | convolution |
| filter-displace-middle | effect.zig | `/ 255 - 0.5)));` | `/ 255)));` | filters |
| filter-displace-straight | effect.zig | `const c = straight(p.*); var by` | `const c = [4]u8{ zr.color.red(p.*), zr.color.green(p.*), zr.color.blue(p.*), zr.color.alpha(p.*) }; var by` | resvg |
| filter-tile-origin | effect.zig | `@as(i64, @intCast(i)) - cell.x0, cell.width()` | `@as(i64, @intCast(i)), cell.width()` | filters |
| filter-light-edges | effect.zig | `if (y > within.y0) 1 else 0, 2,` | `1, 2,` | filters |
| filter-light-half | effect.zig | `unit(towards + V3{ 0, 0, 1 })` | `towards` | filters |
| filter-light-cone | effect.zig | `if (s.limit) \|edge\| {` | `if (if (s.at[0] > 1e9) s.limit else null) \|edge\| {` | resvg |
| filter-noise-generator | effect.zig | `16807 * @rem(v, 127773)` | `16806 * @rem(v, 127773)` | noise |
| filter-stitch | filter.zig | `and !step.cell.isEmpty()) step.cell` | `and step.cell.x0 == -9) step.cell` | filters |
| filter-boxes | effect.zig | `const e = d \| 1; return` | `const e = d + 1; return` | blur |
| filter-boxes-past-end | effect.zig | `k *% (k + 1) / 2` | `k *% k / 2` | blur |
| filter-window-blocks | effect.zig | `if (i % w == 0) v else best(ahead[i - 1], v)` | `best(if (i == 0) v else ahead[i - 1], v)` | morphology |
| filter-subregion-tile | filter.zig | `if (t == .feTile or inputs.len == 0) from = region;` | `if ((t == .feTile and inner) or inputs.len == 0) from = region;` | resvg |
| filter-units | filter.zig | `const inner = try server.byBox(r, id, .primitiveUnits, false);` | `const inner = false;` | resvg |
| filter-chain | filter.zig | `if (d.first[at] != doc.none) break at;` | `break at;` | resvg |
| filter-hidden | filter.zig | `} else bad = true;` | `} else bad = false;` | filters |
| filter-backwards-blur | filter.zig | `.lines => \|l\| effect.grow(need, .{ l[0].reach(), l[1].reach() }),` | `.lines => need,` | filters |
| filter-backwards-tile | filter.zig | `const part = effect.repeated(need, cell);` | `const part = if (cell.isEmpty()) cell else need;` | filters |
| filter-backwards-shadow | filter.zig | `if (q.op == .shadow) {` | `if (q.op == .shadow and q.uses > 9) {` | filters |
| filter-reach | filter.zig | `const c = need.intersect(limit).intersect(area);` | `const c = need.intersect(area);` | hostile |
| filter-far-parts | filter.zig | `if (!w.need.isEmpty() and (all.width() > most or all.height() > most)) return;` | `if (most == 0) return;` | hostile |
| filter-loop | filter.zig | `if (std.mem.indexOfScalar(Id, r.active.items, k) != null) return .nothing;` | `if (k == doc.none) return .nothing;` | filters |
| filter-window-limit | effect.zig | `.most, .least => \|*n\| n.* = @min(n.*, all),` | `.most, .least => \|*n\| n.* = @min(n.*, all * 4096),` | hostile |
| filter-line-work | effect.zig | `try r.work.spend((area(from) + (width + across.more()) * from.height()) * across.cost() + (from.height() + height + down.more()) * width * down.cost());` | (removed) | hostile |
| filter-kernel-work | effect.zig | `try r.work.spend((area(out.clip) + @as(u64, wide - width) * out.clip.height()) *\| c.cost());` | (removed) | hostile |
| filter-octaves | effect.zig | `n.octaves = @min(n.octaves, Noise.max_octaves); try r.work.spend(area(out.clip) * n.cost() + 10_000);` | `n.octaves = @min(n.octaves, Noise.max_octaves); try r.work.spend(1);` | hostile |
| filter-light-work | effect.zig | `try r.work.spend(area(out.clip) * l.cost());` | (removed) | hostile |
| filter-pair-work | effect.zig | `try r.work.spend(area(out.clip) * 30);` | (removed) | hostile |
| filter-point-work | effect.zig | `try r.work.spend(area(out.clip) * 25); var y = out.clip.y0; while (y < out.clip.y1) : (y += 1) { const row = out.row(y, out.clip.x0, out.clip.x1); if` | `try r.work.spend(1); var y = out.clip.y0; while (y < out.clip.y1) : (y += 1) { const row = out.row(y, out.clip.x0, out.clip.x1); if` | hostile |
| filter-displace-work | effect.zig | `try r.work.spend(area(out.clip) * 25); var y = out.clip.y0; while (y < out.clip.y1) : (y += 1) { const row = out.row(y, out.clip.x0, out.clip.x1); map` | `try r.work.spend(1); var y = out.clip.y0; while (y < out.clip.y1) : (y += 1) { const row = out.row(y, out.clip.x0, out.clip.x1); map` | hostile |
| filter-merge-work | effect.zig | `try r.work.spend(area(out.clip) * 8); const line` | `const line` | hostile |
| filter-tile-work | effect.zig | `try r.work.spend(area(out.clip) * 8 + @as(u64, out.clip.height()) * (out.clip.width() / cell.width() + 1) * 20);` | `try r.work.spend(1);` | hostile |
| filter-step-work | filter.zig | `try r.visit(k); try r.work.spend(500);` | (removed) | hostile |
| filter-table-work | filter.zig | `try q.r.work.spend(256 * 40);` | (removed) | hostile |
| filter-entry-work | filter.zig | `try r.work.spend(500); try reader.take(` | `try reader.take(` | hostile |
| filter-plan-memory | filter.zig | `const n = @as(u64, bytes) * 3;` | `const n = @as(u64, bytes) * 0;` | hostile |
| xml-end-tag | xml.zig | `if (!std.mem.eql(u8, try p.name(), o.name)) {` | `if ((try p.name()).len > o.name.len + 9) {` | XML |
| xml-prefix | xml.zig | `return p.fail("a prefix that is not declared");` | `return p.s[0..0];` | XML |
| xml-less-than | xml.zig | `return p.fail("'<' in an attribute value");` | `{}` | XML |
