#!/usr/bin/env python3
"""Break one rule at a time and see that a test turns red.

usage: mutate.py ZIG WORKDIR [NAME...]        (from programs/zig_image; WORKDIR must not exist)

Each mutation is made in a copy of the package, whose tests are built in Debug and run with the
filter given here. "survived" means that no test noticed.
"""
import concurrent.futures as cf, os, shutil, subprocess, sys, time

M = [
    # name, file, what, instead, tests
    ("limit-pixels", "types.zig", "if (w * h > @min(l.max_pixels, 1 << 40)) return error.TooLarge;", "", "limits"),
    ("limit-side", "types.zig", "if (w > @min(l.max_side, 1 << 24) or h > @min(l.max_side, 1 << 24)) return error.TooLarge;", "", "limits"),
    ("limit-memory", "types.zig", "if (n > b.left) {", "if (false) {", "limits"),
    ("limit-gif-frames", "gif.zig", "if (n > p.c.limits.max_frames) return error.TooLarge;", "", "limits"),
    ("limit-gif-played-frames", "gif.zig", "if (p.index >= p.c.limits.max_frames) return error.TooLarge;", "", "limits"),
    ("limit-animation-pixels", "root.zig", "if (a.drawn > 0 and a.drawn + size > a.options.limits.max_animation_pixels) return error.TooLarge;", "", "limits"),
    ("damage-refused", "types.zig", "if (c.damage == .refuse) return error.Damaged;", "if (c.limits.max_side == 0) return error.Damaged;", "damaged"),
    ("jpeg-second-frame", "jpeg.zig", "                try s.frame(b);\n                s.progressive = m == 0xc2;", "                s.progressive = m == 0xc2;\n                try s.frame(b);", "damaged"),
    ("png-tail-of-cut-file", "png.zig", "z.decoder.reader.buffered() };", "z.decoder.reader.buffered()[0..0] };", "damaged"),
    ("png-crc", "png.zig", ".intact = std.hash.Crc32.hash(body) == crc", ".intact = crc == crc", "PngSuite"),
    ("png-paeth-tie", "png.zig", "else if (pb <= pc) up else corner", "else if (pb < pc) up else corner", "PngSuite"),
    ("png-average", "png.zig", "@intCast((l + u) / 2)", "@intCast((l + u + 1) / 2)", "PngSuite"),
    ("apng-previous", "png.zig", "if (f.dispose == 2) {", "if (f.dispose == 7) {", "APNG"),
    ("blend-over", "types.zig", "const v = (255 - @as(u32, src[3])) * dst[3];", "const v = (256 - @as(u32, src[3])) * dst[3];", "APNG"),
    ("jpeg-chroma-rounding", "jpeg.zig", "(a * 3 + b + 8 - x % 2) >> 4", "(a * 3 + b + 8) >> 4", "djpeg"),
    ("jpeg-ycck", "jpeg.zig", "for (&p) |*v| v.* = 255 - v.*;", "", "djpeg"),
    ("jpeg-red", "jpeg.zig", "91881 * cr", "91882 * cr + 400", "djpeg"),
    ("jpeg-restart", "jpeg.zig", "for (&s.comps) |*c| c.pred = 0;", "", "djpeg"),
    ("gif-previous", "gif.zig", "if (f.dispose == 3) {", "if (f.dispose == 9) {", "GIF"),
    ("vp8-filter-limit", "vp8.zig", ".limit = @intCast(2 * v + in)", ".limit = @intCast(2 * v + in + 1)", "dwebp"),
    ("vp8-calm", "vp8.zig", "near(e, o + 3 * s, o + 2 * s, limit)", "near(e, o + 3 * s, o + 3 * s, limit)", "dwebp"),
    ("vp8l-select", "vp8l.zig", "if (d < 0) left else top", "if (d <= 0) left else top", "dwebp"),
    ("vp8l-alpha-hint", "webp.zig", "@truncate(p >> 24) };", "255 };", "dwebp"),
    ("webp-key-frame", "webp.zig", "(l.clear and (l.key or (l.w == p.s.w and l.h == p.s.h)))", "(l.clear and l.key)", "dwebp"),
    ("avif-far-chroma", "avif.zig", "(at(chroma, plane, far + f) * (1.0 / 16.0))", "(at(chroma, plane, near + n) * (1.0 / 16.0))", "avifdec"),
    ("avif-limited-range", "avif.zig", "219 * unit);", "220 * unit);", "avifdec"),
    ("avif-depth-is-not-alpha", "avif.zig", "if (x.is(\"auxi\")) h.alpha = try namesAlpha(x.body);", "", "avifdec"),
    ("avif-turn", "avif.zig", "{ .normal, .rotate270, .rotate180, .rotate90 }", "{ .normal, .rotate90, .rotate180, .rotate270 }", "avifdec"),
    ("avif-crop", "avif.zig", "(side - length) * od + 2 * on", "(side - length) * od + 0 * on", "avifdec"),
    ("avif-premultiplied", "avif.zig", "if (premultiplied and alpha != null and o[3] < 255)", "if (premultiplied and alpha == null)", "avifdec"),
    ("avif-extent", "avif.zig", "if (n > from.len - at) return error.Damaged;", "", "damaged"),
    ("avif-references", "avif.zig", "if (references.items.len == limits.max_references) return error.TooLarge;", "", "limits: AVIF"),
    ("avif-listed-twice", "avif.zig", "if (i > 0 and associations.items[i - 1].id == x.id) return error.Damaged;", "if (i > 0 and associations.items[i - 1].id > x.id) return error.Damaged;", "limits: AVIF"),
    ("avif-frames", "avif.zig", "if (n > limits.max_frames) return error.TooLarge;", "", "limits: AV1"),
    ("avif-work", "avif.zig", "l.max_pixels *| 8", "l.max_pixels *| 9", "limits: AV1"),
    ("avif-animation-work", "avif.zig", "l.max_animation_pixels *| 4", "l.max_animation_pixels / 2", "limits: an AVIF"),
    ("avif-frame-headers", "avif.zig", ".frame, .frame_header => {", ".frame => {", "limits: AV1"),
    ("exif-turn", "types.zig", ".rotate90 => .{ y, h - 1 - x },", ".rotate90 => .{ w - 1 - y, x },", "EXIF"),
    ("icc-tetrahedra", "icc.zig", "if (part[order[1]] < part[order[2]]) std.mem.swap(u8, &order[1], &order[2]);", "", "Little CMS"),
    ("icc-lab-scale", "icc.zig", "if (l.legacy) for (&v)", "if (!l.legacy) for (&v)", "Little CMS"),
    ("icc-parametric", "icc.zig", "if (x < p[4]) return unit(p[3] * x + p[6]);", "", "Little CMS"),
    ("icc-adaptation", "icc.zig", "scale[i][i] = goal[i] / white[i];", "scale[i][i] = 1 + 0 * goal[i];", "gamma"),
    ("icc-cmyk-on-rgb", "icc.zig", "if (cmyk != (space == .cmyk) or (gray and space != .gray)) return error.Unusable;", "if (gray and space != .gray) return error.Unusable;", "gamma"),
    ("encode-quantize", "encode_jpeg.zig", "@divFloor(d, 2), d)", "@divFloor(d, 2) - 1, d)", "cjpeg"),
    ("encode-table-ties", "encode_jpeg.zig", "if (c1 == none or f <= freq[c1])", "if (c1 == none or f < freq[c1])", "cjpeg"),
    ("encode-dummy-blocks", "encode_jpeg.zig", "block[0] = @intCast(c.last);", "block[0] = 0;", "cjpeg"),
    ("encode-stuffing", "encode_jpeg.zig", "if (v == 0xff) try b.w.writeByte(0);\n                }", "}", "encoders give"),
    ("encode-png-alpha", "encode_png.zig", "if (clear > 0) try chunk(w, \"tRNS\", alpha[0..clear]);", "", "encoders give"),
    ("encode-webp-place", "encode_webp.zig", "return @intCast(distance + 120);", "return @intCast(distance + 119);", "encoders give"),
    ("encode-webp-code-limit", "encode_webp.zig", "if (deepest <= limit) break;", "break;", "encoders give"),
]

zig, work = sys.argv[1:3]
names = sys.argv[3:]
os.makedirs(work)
base = ["test", "-ODebug", "--dep", "zig_inflate", "--dep", "zig_video", "-Mroot=src/root.zig", "-Mzig_inflate=../zig_inflate/src/lib.zig", "-Mzig_video=../zig_video/src/root.zig"]


def one(m):
    name, file, old, new, filt = m
    home = f"{work}/{name}"
    os.makedirs(home)
    for p in ("zig_inflate", "zig_video"):
        os.symlink(os.path.abspath(f"../{p}"), f"{home}/{p}")
    os.makedirs(f"{home}/zig_image")
    shutil.copytree("src", f"{home}/zig_image/src")
    os.symlink(os.path.abspath("testdata"), f"{home}/zig_image/testdata")
    path = f"{home}/zig_image/src/{file}"
    s = open(path).read()
    if old and s.count(old) != 1:
        return name, f"BAD MUTATION: found {s.count(old)} times", 0
    open(path, "w").write(s.replace(old, new) if old else s)
    t = time.time()
    try:
        r = subprocess.run([zig, *base, "--test-filter", filt, "--cache-dir", f"{home}/cache"], cwd=f"{home}/zig_image", capture_output=True, text=True, timeout=400)
        text = r.stderr
        if r.returncode == 0:
            what = "survived"
        elif "error: " in text and ".zig:" in text and "passed" not in text and "panic" not in text and "FAIL" not in text:
            what = "DOES NOT COMPILE: " + next(l for l in text.splitlines() if "error: " in l)
        else:
            what = "red: " + next((l.strip() for l in text.splitlines() if "panic" in l), next((l.split("...")[0].strip() for l in text.splitlines() if "FAIL" in l), text.strip().splitlines()[0]))[:110]
    except subprocess.TimeoutExpired:
        what = "red: timeout"
    shutil.rmtree(f"{home}/cache", ignore_errors=True)
    return name, what, time.time() - t


todo = [m for m in [("none", "root.zig", "", "", "")] + M if not names or m[0] in names]
with cf.ThreadPoolExecutor(max(1, os.cpu_count() - 1)) as pool:
    for name, what, took in pool.map(one, todo):
        print(f"{name:26} {took:4.0f} s  {what}", flush=True)
