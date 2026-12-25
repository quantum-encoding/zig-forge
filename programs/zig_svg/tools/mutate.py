#!/usr/bin/env python3
"""Break one rule at a time and see that a test turns red.

usage: mutate.py ZIG PROGRAMS WORKDIR [NAME...]

PROGRAMS is the folder that holds zig_svg and its dependencies; WORKDIR must not exist. Each
mutation is made in a copy of zig_svg. "survived" means that no test noticed.
"""
import concurrent.futures as cf, os, re, resource, shutil, signal, subprocess, sys

R, X, H, T = "resvg", "XML", "hostile", "text"
M = [
    # name, file, what, instead, tests
    ("none", "xml.zig", "const std", "const std", ""),
    ("raster-winding", "raster.zig", "if (rule == .nonzero) winding", "if (rule == .evenodd) winding", R),
    ("raster-partial-pixel", "raster.zig", "acc[ia + 1] += fa;", "acc[ia] += fa;", "whole-pixel"),
    ("raster-crisp-tie", "raster.zig", "@floor(start + 0.5)", "@ceil(start - 1.5)", R),
    ("raster-work", "raster.zig", "try work.spend(active.items.len * 8);", "", H),
    ("dash-zero-start", "path.zig", "while (left > 0 and left >= pattern[first])", "while (left >= pattern[first])", R),
    ("join-step", "path.zig", "@max(min_step, ", "@max(0, ", H),
    ("marker-halfway", "marker.zig", "(from + to) / 2", "from", R),
    ("marker-clip", "marker.zig", 'if (cut) .{ .m = m,', "if (cut and w < 0) .{ .m = m,", R),
    ("marker-loop", "marker.zig", "if (!try r.enter(id)) continue;", "try r.active.append(r.gpa, id);", H),
    ("gradient-reflect", "shader.zig", "if (u > 1) 2 - u else u", "u", R),
    ("gradient-focus", "shader.zig", "if (g.fr + t * g.dr >= 0)", "if (t < 9)", R),
    ("gradient-linear-light", "server.zig", "if ((try r.styleAt(id, st.viewport)).linear)", "if (false)", R),
    ("pattern-origin", "server.zig", "m.mul(.translate(b.x0, b.y0))", "m", R),
    ("pattern-loop", "server.zig", "if (!try r.enter(source)) return .nothing;", "try r.active.append(r.gpa, source);", H),
    ("mask-luminance", "render.zig", "[3]f32{ 0.2125, 0.7154, 0.0721 }", "[3]f32{ 0.3333, 0.3333, 0.3333 }", "mask:"),
    ("mask-region", "render.zig", ".{ -10, -10, 120, 120 }", ".{ 0, 0, 100, 100 }", "mask:"),
    ("clip-rule", "render.zig", "s.clip_rule, .{ .solid", ".nonzero, .{ .solid", R),
    ("clip-of-clip", "render.zig", "if (!try r.applyClip(more, st, box, to)) return false;", "", R),
    ("use-loop", "render.zig", "if (!try r.enter(to)) return;", "try r.active.append(r.gpa, to);", H),
    ("element-work", "render.zig", "        try r.visit(id);\n        const tag = r.d.tags[id];", "const tag = r.d.tags[id];", H),
    ("layer-memory", "render.zig", "if (bytes > r.memory.*) return error.TooComplex;", "", H),
    ("opacity", "render.zig", "try r.composite(own, canvas, opacity, mode);", "try r.composite(own, canvas, @max(1, opacity), mode);", R),
    ("blend-soft-light", "shader.zig", "b - (1 - 2 * s) * b * (1 - b)", "b - (1 - s) * b * (1 - b)", "blend:"),
    ("picture-nesting", "picture.zig", "if (r.nesting >= r.image_limits.max_nesting)", "if (false)", H),
    ("picture-measured", "picture.zig", ".nesting = r.nesting + 1,\n        .depth", ".nesting = 0,\n        .depth", H),
    ("picture-work", "picture.zig", "    const svg = Svg.parseShared(bytes, .{ .fonts = r.fonts }, .{\n        .gpa = r.gpa,\n        .work = r.work,", "    var free: @import(\"work.zig\").Work = .{ .left = r.work.left };\n    const svg = Svg.parseShared(bytes, .{ .fonts = r.fonts }, .{\n        .gpa = r.gpa,\n        .work = &free,", H),
    ("picture-unpacking", "picture.zig", "try r.work.spend(most * 4);", "try r.work.spend(most / 64);", H),
    ("depth", "render.zig", "if (st.depth >= r.max_depth)", "if (st.depth >= r.max_depth + 60_000)", H),
    ("clip-depth", "render.zig", "const st = try r.below(up);\n        try r.visit(id);\n        // A clip", "const st = up;\n        try r.visit(id);\n        // A clip", H),
    ("mask-depth", "render.zig", "const st = try r.below(up);\n        try r.visit(id);\n        if (!try r.enter(id))", "const st = up;\n        try r.visit(id);\n        if (!try r.enter(id))", H),
    ("clip-visit", "render.zig", "try r.visit(id);\n        // A clip", "// A clip", H),
    ("mask-visit", "render.zig", "try r.visit(id);\n        if (!try r.enter(id))", "if (!try r.enter(id))", H),
    ("switch-visit", "render.zig", "try r.visit(c);", "", H),
    ("marker-visit", "marker.zig", "try r.visit(id);", "", H),
    ("stop-visit", "server.zig", "try r.visit(s);", "", H),
    ("holder-work", "server.zig", "try r.work.spend(@as(u64, v.len) * 8);", "", H),
    ("text-cost", "doc.zig", "cost += v.text.len * 4;", "cost += 0;", H),
    ("font-work", "doc.zig", "d.value.len * 4 else 0", "d.value.len * 0 else 0", H),
    ("declaration-work", "doc.zig", "try work.spend(100 + if", "try work.spend(0 + if", H),
    ("inherit-root", "doc.zig", "if (id != 0 and isProperty", "if (isProperty", H),
    ("point-work", "path.zig", "try l.work.spend(20);", "", H),
    ("point-count", "path.zig", "if (l.points.items.len == max_points) return error.TooComplex;", "", H),
    ("css-length", "css.zig", "if (list.items.len == max_compounds) return false;", "", H),
    ("css-text-work", "css.zig", "try work.spend(v.len * 2);", "", H),
    ("css-search-work", "css.zig", "try work.spend(@as(u64, v.len) * a.value.len);", "", H),
    ("css-attributes-work", "css.zig", "try work.spend(d.nodes[id].attribute_count * @as(u64, 1 + name.len / 16));", "", H),
    ("css-sibling-work", "css.zig", "        try work.spend(1);\n        if (d.nodes[at].kind", "        try work.spend(0);\n        if (d.nodes[at].kind", H),
    ("xml-namespaces", "xml.zig", "return a.len == b.len and (a.len == 0 or a.ptr == b.ptr);", "return a.len == b.len and (a.len == 0 or (a.ptr[a.len - 1] == b.ptr[b.len - 1] and std.mem.eql(u8, a, b) and false));", H),
    ("text-white-space", "text.zig", "b.to -= 1;\n                    };", "p.from += 1;\n                    };", None),
    ("text-ends", "text.zig", "if (!keeps(l, b) and l.last(b)) {\n            b.to -= 1;", "if (!keeps(l, b) and l.last(b)) {\n            b.to -= 0;", None),
    ("text-anchor", "text.zig", ".middle => -width / 2,", ".middle => -width / 3,", T),
    ("text-hidden-places", "text.zig", "if (std.mem.eql(u8, v, \"none\")) continue;", "if (std.mem.eql(u8, v, \"no\")) continue;", T),
    ("text-rotate-last", "text.zig", "v.* = angle orelse break;", "v.* = angle orelse break;\n                angle = 0;", R),
    ("text-ligature-span", "text.zig", "k.element = c.elementAt(k.start);", "k.element = c.elementAt(k.end - 1);", T),
    ("text-right-to-left", "text.zig", "if (rtl) b.start < a.start else", "if (rtl) a.start < b.start else", R),
    ("text-next-cluster", "text.zig", "const next = if (item.rtl()) before else", "const next = if (!item.rtl()) before else", R),
    ("text-other-font", "text.zig", "break :blk l.set.instead(c.text[x.start], used[0..tries]);", "break :blk if (tries == 0) l.set.instead(0, used[0..tries]) else null;", R),
    ("text-upright", "text.zig", "if (upright(c.text[k.start])) {", "if (!upright(c.text[k.start])) {", R),
    ("text-shifts", "text.zig", "s.y = -right;", "s.y = right;", T),
    ("text-length", "text.zig", "/ (s.count - 1) else 0;", "/ s.count else 0;", R),
    ("text-baseline-super", "text.zig", "- e.shift.super * f.superscript * k", "+ e.shift.super * f.superscript * k", R),
    ("text-hanging", "text.zig", ".hanging => f.ascent * 0.8,", ".hanging => f.ascent,", R),
    ("text-underline", "text.zig", "else -f.underline * k, f", "else f.underline * k, f", None),
    ("text-lines-paint", "text.zig", "l.line(s, style, if (vertical) tall / 2", "l.line(s, if (vertical) style else e.style, if (vertical) tall / 2", T),
    ("text-box", "text.zig", "try r.paintIn(e.id, &p, l.box, l.within(e.style), t);\n            if (e.lines[2])", "try r.paintIn(e.id, &p, p.bounds(.identity), l.within(e.style), t);\n            if (e.lines[2])", R),
    ("text-no-point-on-curve", "text.zig", "for (@intFromBool(pts[begin].on)..pts.len)", "for (1..pts.len)", None),
    ("text-path-direction", "text.zig", "mul(2 * u * v)", "mul(u * v)", T),
    ("text-path-length", "text.zig", "if (c > 0) f.start *= total / c", "if (c > 0) f.start *= 1", T),
    ("text-path-end", "text.zig", "if (!(along >= 0 and along <= f.total)) return null;", "if (!(along >= 0)) return null;", T),
    ("text-letters", "text.zig", "if (n == max_chars) return error.TooComplex;", "", H),
    ("text-memory", "text.zig", "if (bytes > l.r.memory.*) return error.TooComplex;\n        l.r.memory.* -= bytes;\n        l.taken += bytes;", "_ = .{ l, bytes };", H),
    ("text-depth", "text.zig", "const st = try r.below(st_up);", "const st = st_up;", H),
    ("text-chunk-work", "text.zig", "try l.r.work.spend(c.text.len * 300 + 2000);", "", H),
    ("text-shaping-work", "text.zig", "try r.work.spend(2000 + (end - start) * 400);", "", H),
    ("text-glyph-work", "text.zig", "try r.work.spend(3000);", "", H),
    ("font-family", "fonts.zig", "if (std.ascii.eqlIgnoreCase(n, name)) break;", "if (std.mem.eql(u8, n, name)) break;", T),
    ("font-slant", "fonts.zig", ".italic => .{ .italic, .oblique, .normal },", ".italic => .{ .normal, .oblique, .italic },", R),
    ("font-weight-order", "fonts.zig", "return sided(want, have, want <= 500);", "return sided(want, have, want <= 900);", "weights"),
    ("font-bolder", "style.zig", "if (parent < 350) 400", "if (parent < 250) 400", T),
    ("font-instead-trait", "fonts.zig", "if (p.slant != first.slant and p.weight != first.weight and p.stretch != first.stretch) continue;", "if (p.slant != first.slant or p.weight != first.weight) continue;", T),
    ("pictures-fonts", "picture.zig", ".{ .fonts = r.fonts }", ".{}", T),
    ("css-specificity", "css.zig", "return a.specificity < b.specificity;", "return a.specificity > b.specificity;", R),
    ("viewbox-slice", "values.zig", "if (a.slice) @max(sx, sy)", "if (a.slice) @min(sx, sy)", R),
    ("filter-linear-light", "effect.zig", "} else if (s.linear != s.want) convert(out[a..b], s.want);", "}", R),
    ("filter-last-linear", "filter.zig", "if (s.steps[made.len - 1].leaves) {", "if (false) {", R),
    ("filter-colours-divided", "effect.zig", "const c = straight(p.*);\n            switch (op) {", "const c = [4]u8{ zr.color.red(p.*), zr.color.green(p.*), zr.color.blue(p.*), zr.color.alpha(p.*) };\n            switch (op) {", "filters"),
    ("filter-table", "filter.zig", "break :blk from + (next - from) * rest;", "break :blk from + (next - from) * @floor(rest);", "filters"),
    ("filter-arithmetic", "effect.zig", "@as(F4, @splat(k[0])) * x * y", "@as(F4, @splat(k[0])) * x", "filters"),
    ("filter-atop", "effect.zig", "sum(zr.color.scale(s, da), zr.color.scale(d, 255 - sa))", "zr.color.scale(s, da)", "filters"),
    ("filter-kernel-turned", "filter.zig", "std.mem.reverse(f32, v);", "", "filters"),
    ("filter-kernel-target", "effect.zig", "@as(i64, @intCast(i)) - c.target[0], within.width()", "@as(i64, @intCast(i)), within.width()", "filters"),
    ("filter-edge-mirror", "effect.zig", "2 * @as(i64, size) - 1 - k", "2 * @as(i64, size) - 2 - k", "convolution"),
    ("filter-displace-middle", "effect.zig", "/ 255 - 0.5)));", "/ 255)));", "filters"),
    ("filter-displace-straight", "effect.zig", "const c = straight(p.*);\n            var by", "const c = [4]u8{ zr.color.red(p.*), zr.color.green(p.*), zr.color.blue(p.*), zr.color.alpha(p.*) };\n            var by", R),
    ("filter-tile-origin", "effect.zig", "@as(i64, @intCast(i)) - cell.x0, cell.width()", "@as(i64, @intCast(i)), cell.width()", "filters"),
    ("filter-light-edges", "effect.zig", "if (y > within.y0) 1 else 0, 2,", "1, 2,", "filters"),
    ("filter-light-half", "effect.zig", "unit(towards + V3{ 0, 0, 1 })", "towards", "filters"),
    ("filter-light-cone", "effect.zig", "if (s.limit) |edge| {", "if (if (s.at[0] > 1e9) s.limit else null) |edge| {", R),
    ("filter-noise-generator", "effect.zig", "16807 * @rem(v, 127773)", "16806 * @rem(v, 127773)", "noise"),
    ("filter-stitch", "filter.zig", "and !step.cell.isEmpty()) step.cell", "and step.cell.x0 == -9) step.cell", "filters"),
    ("filter-boxes", "effect.zig", "const e = d | 1;\n        return", "const e = d + 1;\n        return", "blur"),
    ("filter-boxes-past-end", "effect.zig", "k *% (k + 1) / 2", "k *% k / 2", "blur"),
    ("filter-window-blocks", "effect.zig", "if (i % w == 0) v else best(ahead[i - 1], v)", "best(if (i == 0) v else ahead[i - 1], v)", "morphology"),
    ("filter-subregion-tile", "filter.zig", "if (t == .feTile or inputs.len == 0) from = region;", "if ((t == .feTile and inner) or inputs.len == 0) from = region;", R),
    ("filter-units", "filter.zig", "const inner = try server.byBox(r, id, .primitiveUnits, false);", "const inner = false;", R),
    ("filter-chain", "filter.zig", "if (d.first[at] != doc.none) break at;", "break at;", R),
    ("filter-hidden", "filter.zig", "} else bad = true;", "} else bad = false;", "filters"),
    ("filter-backwards-blur", "filter.zig", ".lines => |l| effect.grow(need, .{ l[0].reach(), l[1].reach() }),", ".lines => need,", "filters"),
    ("filter-backwards-tile", "filter.zig", "const part = effect.repeated(need, cell);", "const part = if (cell.isEmpty()) cell else need;", "filters"),
    ("filter-backwards-shadow", "filter.zig", "if (q.op == .shadow) {", "if (q.op == .shadow and q.uses > 9) {", "filters"),
    ("filter-reach", "filter.zig", "const c = need.intersect(limit).intersect(area);", "const c = need.intersect(area);", H),
    ("filter-far-parts", "filter.zig", "if (!w.need.isEmpty() and (all.width() > most or all.height() > most)) return;", "if (most == 0) return;", H),
    ("filter-loop", "filter.zig", "if (std.mem.indexOfScalar(Id, r.active.items, k) != null) return .nothing;", "if (k == doc.none) return .nothing;", "filters"),
    ("filter-window-limit", "effect.zig", ".most, .least => |*n| n.* = @min(n.*, all),", ".most, .least => |*n| n.* = @min(n.*, all * 4096),", H),
    ("filter-line-work", "effect.zig", "try r.work.spend((area(from) + (width + across.more()) * from.height()) * across.cost() + (from.height() + height + down.more()) * width * down.cost());", "", H),
    ("filter-kernel-work", "effect.zig", "try r.work.spend((area(out.clip) + @as(u64, wide - width) * out.clip.height()) *| c.cost());", "", H),
    ("filter-octaves", "effect.zig", "n.octaves = @min(n.octaves, Noise.max_octaves);\n    try r.work.spend(area(out.clip) * n.cost() + 10_000);", "n.octaves = @min(n.octaves, Noise.max_octaves);\n    try r.work.spend(1);", H),
    ("filter-light-work", "effect.zig", "try r.work.spend(area(out.clip) * l.cost());", "", H),
    ("filter-pair-work", "effect.zig", "try r.work.spend(area(out.clip) * 30);", "", H),
    ("filter-point-work", "effect.zig", "try r.work.spend(area(out.clip) * 25);\n    var y = out.clip.y0;\n    while (y < out.clip.y1) : (y += 1) {\n        const row = out.row(y, out.clip.x0, out.clip.x1);\n        if", "try r.work.spend(1);\n    var y = out.clip.y0;\n    while (y < out.clip.y1) : (y += 1) {\n        const row = out.row(y, out.clip.x0, out.clip.x1);\n        if", H),
    ("filter-displace-work", "effect.zig", "try r.work.spend(area(out.clip) * 25);\n    var y = out.clip.y0;\n    while (y < out.clip.y1) : (y += 1) {\n        const row = out.row(y, out.clip.x0, out.clip.x1);\n        map", "try r.work.spend(1);\n    var y = out.clip.y0;\n    while (y < out.clip.y1) : (y += 1) {\n        const row = out.row(y, out.clip.x0, out.clip.x1);\n        map", H),
    ("filter-merge-work", "effect.zig", "try r.work.spend(area(out.clip) * 8);\n    const line", "const line", H),
    ("filter-tile-work", "effect.zig", "try r.work.spend(area(out.clip) * 8 + @as(u64, out.clip.height()) * (out.clip.width() / cell.width() + 1) * 20);", "try r.work.spend(1);", H),
    ("filter-step-work", "filter.zig", "            try r.visit(k);\n            try r.work.spend(500);\n", "", H),
    ("filter-table-work", "filter.zig", "try q.r.work.spend(256 * 40);", "", H),
    ("filter-entry-work", "filter.zig", "        try r.work.spend(500);\n        try reader.take(", "        try reader.take(", H),
    ("filter-plan-memory", "filter.zig", "const n = @as(u64, bytes) * 3;", "const n = @as(u64, bytes) * 0;", H),
    ("xml-end-tag", "xml.zig", "if (!std.mem.eql(u8, try p.name(), o.name)) {", "if ((try p.name()).len > o.name.len + 9) {", X),
    ("xml-prefix", "xml.zig", 'return p.fail("a prefix that is not declared");', "return p.s[0..0];", X),
    ("xml-less-than", "xml.zig", "return p.fail(\"'<' in an attribute value\");", "{}", X),
]


def limit():
    # A mutation that takes away a limit may otherwise take all memory.
    resource.setrlimit(resource.RLIMIT_AS, (3 << 30, 3 << 30))


def run(m, zig, programs, work):
    name, file, a, b, only = m
    copy = os.path.join(work, name, "zig_svg")
    shutil.copytree(os.path.join(programs, "zig_svg"), copy, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    for d in os.listdir(programs):
        if d != "zig_svg":
            os.symlink(os.path.join(programs, d), os.path.join(work, name, d))
    path = os.path.join(copy, "src", file)
    s = open(path).read()
    if s.count(a) != 1:
        return name, "NOT APPLIED (%d)" % s.count(a)
    open(path, "w").write(s.replace(a, b))
    args = [zig, "build", "unit", "-Ddebug-tests", "--cache-dir", os.path.join(work, name, "cache")]
    if only:
        args.append("-Dfilter=" + only)
    try:
        return name, verdict(args, copy)
    finally:
        # A cache is 200 MB, and there are more than a hundred.
        shutil.rmtree(os.path.join(work, name, "cache"), ignore_errors=True)


def verdict(args, copy):
    p = subprocess.Popen(args, cwd=copy, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, preexec_fn=limit, start_new_session=True)
    try:
        err = p.communicate(timeout=240)[1]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        return "red (does not end)"
    if p.returncode == 0:
        return "survived"
    if "compile test" in err and "errors" in err and "run test" in err and "transitive" in err:
        return "DOES NOT COMPILE " + "".join(re.findall(r"error: .*", err)[:1])
    return "red"


zig, programs, work = [os.path.abspath(a) for a in sys.argv[1:4]]
names = sys.argv[4:]
os.makedirs(work)
with cf.ThreadPoolExecutor(4) as pool:
    for name, result in pool.map(lambda m: run(m, zig, programs, work), [m for m in M if not names or m[0] in names]):
        print("%-24s %s" % (name, result), flush=True)
