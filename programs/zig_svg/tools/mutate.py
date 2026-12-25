#!/usr/bin/env python3
"""Break one rule at a time and see that a test turns red.

usage: mutate.py ZIG PROGRAMS WORKDIR [NAME...]

PROGRAMS is the folder that holds zig_svg and its dependencies; WORKDIR must not exist. Each
mutation is made in a copy of zig_svg. "survived" means that no test noticed.
"""
import concurrent.futures as cf, os, re, resource, shutil, signal, subprocess, sys

R, X, H = "resvg", "XML", "hostile"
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
    ("opacity", "render.zig", "try r.composite(&own, canvas, opacity, mode);", "try r.composite(&own, canvas, 1, mode);", R),
    ("blend-soft-light", "shader.zig", "b - (1 - 2 * s) * b * (1 - b)", "b - (1 - s) * b * (1 - b)", "blend:"),
    ("picture-nesting", "picture.zig", "if (r.nesting >= r.image_limits.max_nesting)", "if (false)", H),
    ("picture-measured", "picture.zig", ".nesting = r.nesting + 1,\n        .depth", ".nesting = 0,\n        .depth", H),
    ("picture-work", "picture.zig", "    const svg = Svg.parseShared(bytes, .{}, .{\n        .gpa = r.gpa,\n        .work = r.work,", "    var free: @import(\"work.zig\").Work = .{ .left = r.work.left };\n    const svg = Svg.parseShared(bytes, .{}, .{\n        .gpa = r.gpa,\n        .work = &free,", H),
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
    ("css-specificity", "css.zig", "return a.specificity < b.specificity;", "return a.specificity > b.specificity;", R),
    ("viewbox-slice", "values.zig", "if (a.slice) @max(sx, sy)", "if (a.slice) @min(sx, sy)", R),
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
    p = subprocess.Popen(args, cwd=copy, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, preexec_fn=limit, start_new_session=True)
    try:
        err = p.communicate(timeout=120)[1]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        return name, "red (does not end)"
    if p.returncode == 0:
        return name, "survived"
    if "compile test" in err and "errors" in err and "run test" in err and "transitive" in err:
        return name, "DOES NOT COMPILE " + "".join(re.findall(r"error: .*", err)[:1])
    return name, "red"


zig, programs, work = [os.path.abspath(a) for a in sys.argv[1:4]]
names = sys.argv[4:]
os.makedirs(work)
with cf.ThreadPoolExecutor(4) as pool:
    for name, result in pool.map(lambda m: run(m, zig, programs, work), [m for m in M if not names or m[0] in names]):
        print("%-24s %s" % (name, result), flush=True)
