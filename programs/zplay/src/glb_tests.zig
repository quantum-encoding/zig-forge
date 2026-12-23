//! The model reader against Khronos' samples: poses as three.js has them, pictures on both
//! renderers, then damaged and dishonest files. testdata/glb/README.md credits the models.

const std = @import("std");
const zwin = @import("zwin");
const zp = @import("root.zig");
const glb = zp.glb;
const m = zp.math;
const v3 = m.v3;
const t = std.testing;
const gpa = t.allocator;

fn load(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(t.io, try std.fmt.bufPrint(&buf, "testdata/glb/{s}", .{name}), gpa, .limited(1 << 20));
}
fn open(name: []const u8) !glb.File {
    const b = try load(name);
    defer gpa.free(b);
    return glb.read(gpa, b, .{});
}

test "clips and skins move nodes and vertices where three.js does" {
    const list = try load("anchors.txt");
    defer gpa.free(list);
    var file: ?glb.File = null;
    defer if (file) |*f| f.deinit();
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var model: ?zp.Model = null;
    defer if (model) |*q| q.deinit(gpa);
    var pose: ?zp.Pose = null;
    defer if (pose) |*q| q.deinit(gpa);
    var place: []u16 = &.{};
    defer gpa.free(place);
    var open_name: []const u8 = "";
    var checked: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        var w = std.mem.tokenizeScalar(u8, line, ' ');
        const name = w.next().?;
        if (!std.mem.eql(u8, name, open_name)) {
            open_name = name;
            var buf: [64]u8 = undefined;
            const bytes = try load(try std.fmt.bufPrint(&buf, "{s}.glb", .{name}));
            defer gpa.free(bytes);
            if (pose) |*q| q.deinit(gpa);
            pose = null;
            if (model) |*q| q.deinit(gpa);
            model = null;
            if (file) |*f| f.deinit();
            file = null;
            file = try glb.read(gpa, bytes, .{});
            model = try .init(gpa, &meshes, &file.?, .{});
            pose = try model.?.pose(gpa);
            place = try gpa.realloc(place, try order(bytes, null));
            _ = try order(bytes, place);
        }
        const clip = try std.fmt.parseInt(u16, w.next().?, 10);
        const time = try std.fmt.parseFloat(f32, w.next().?);
        const kind = std.meta.stringToEnum(enum { node, xaxis, zaxis, vertex }, w.next().?).?;
        const i = try std.fmt.parseInt(usize, w.next().?, 10);
        var want: zp.V = m.all(0);
        inline for (0..3) |k| want[k] = try std.fmt.parseFloat(f32, w.next().?);
        model.?.rest(&pose.?);
        model.?.play(&pose.?, clip, time);
        model.?.settle(&pose.?);
        const world = pose.?.world;
        const got = switch (kind) {
            .node => world[place[i]].at,
            .xaxis => world[place[i]].x,
            .zaxis => world[place[i]].z,
            .vertex => at: {
                // Vertices are numbered as in the file; those without normals are kept once a corner.
                const p = &file.?.parts[0];
                const s = &file.?.skins[0];
                var sum: zp.V = m.all(0);
                const q = v3(p.verts[i].at[0], p.verts[i].at[1], p.verts[i].at[2]);
                for (p.extras[i].joints, p.extras[i].weights) |j, x| sum += world[s.joints[j]].mul(s.inverse[j]).point(q) * m.all(@as(f32, @floatFromInt(x)) / 65535);
                break :at sum;
            },
        };
        const size = m.length(model.?.high - model.?.low);
        errdefer std.debug.print("{s}\n  got {d:.5}\n", .{ line, got });
        try t.expect(m.length(got - want) < size * 2e-5 + 1e-5);
        checked += 1;
    }
    try t.expect(checked > 1000);
}

/// Where the reader puts each of the file's nodes, worked out here from the JSON by itself.
fn order(bytes: []const u8, out: ?[]u16) !usize {
    const n = std.mem.readInt(u32, bytes[12..16], .little);
    const doc = try std.json.parseFromSlice(struct { nodes: []struct { children: []u32 = &.{} }, scenes: []struct { nodes: []u32 } }, gpa, bytes[20..][0..n], .{ .ignore_unknown_fields = true });
    defer doc.deinit();
    const o = out orelse return doc.value.nodes.len;
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);
    try queue.appendSlice(gpa, doc.value.scenes[0].nodes);
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        o[queue.items[i]] = @intCast(i);
        try queue.appendSlice(gpa, doc.value.nodes[queue.items[i]].children);
    }
    return o.len;
}

test "weights add up exactly, and mirrored nodes still show their outsides" {
    for ([_][]const u8{ "Fox.glb", "RiggedSimple.glb" }) |name| {
        var f = try open(name);
        defer f.deinit();
        for (f.parts) |p| for (p.extras) |e| {
            var sum: u32 = 0;
            for (e.weights) |w| sum += w;
            try t.expectEqual(65535, sum);
        };
    }
    var file = try open("NegativeScaleTest.glb");
    defer file.deinit();
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var model = try zp.Model.init(gpa, &meshes, &file, .{ .two_sided = false });
    defer model.deinit(gpa);
    var pose = try model.pose(gpa);
    defer pose.deinit(gpa);
    var mirrored: usize = 0;
    var piece: usize = 0;
    for (file.nodes, pose.world) |n, w| for (file.parts[n.first..][0..n.count]) |p| {
        defer piece += 1;
        mirrored += @intFromBool(w.det() < 0);
        const r = meshes.ranges.items[@intFromEnum(model.pieces[piece].mesh)];
        const sign = m.all(std.math.sign(w.det()));
        for (meshes.tris.items[r.tri..][0..r.tris]) |c| {
            var q: [3]zp.V = undefined;
            for (&q, c) |*x, i| x.* = w.point(vec(meshes.verts.items[r.vert + i].at));
            // The way the drawn triangle winds, and the normal as the shaders work it out,
            // against the file's own normal carried over properly.
            const drawn = m.cross(q[1] - q[0], q[2] - q[0]);
            const shaded = w.normal(vec(meshes.verts.items[r.vert + c[0]].normal));
            const real = w.normal(vec(p.verts[c[0]].normal)) * sign;
            try t.expect(m.dot(shaded, real) > 0.99);
            if (m.length(drawn) > 1e-7) try t.expect(m.dot(m.normalize(drawn), real) > 0);
        }
    };
    try t.expect(mirrored > 0);
}
fn vec(p: [3]f32) zp.V {
    return v3(p[0], p[1], p[2]);
}

const Show = struct {
    stage: zp.Stage,
    scene: zp.Scene,

    pub fn event(_: *Show, _: zwin.Window, _: zwin.Event) !void {}
    pub fn draw(s: *Show, _: zwin.Window, f: zwin.Frame) !void {
        try s.stage.draw(&s.scene, null, f);
    }
};

/// Both renderers' pictures of a scene, compared; false without a GPU.
fn agree(s: *Show, name: []const u8, mean: f64) !bool {
    const o = zwin.Options{ .width = 400, .height = 400 };
    var soft = try zwin.headless.run(gpa, o, .from(s), .{});
    defer soft.deinit(gpa);
    var with_gpu = o;
    with_gpu.graphics = .metal;
    var hard = zwin.headless.run(gpa, with_gpu, .from(s), .{}) catch |e| return if (e == error.NoGpu) false else e;
    defer hard.deinit(gpa);
    if (std.c.getenv("ZPLAY_KEEP")) |dir| {
        var buf: [512]u8 = undefined;
        try zwin.png.write(gpa, try std.fmt.bufPrint(&buf, "{s}/{s}-soft.png", .{ std.mem.span(dir), name }), soft);
        try zwin.png.write(gpa, try std.fmt.bufPrint(&buf, "{s}/{s}-metal.png", .{ std.mem.span(dir), name }), hard);
    }
    var sum: u64 = 0;
    var bright: u64 = 0;
    for (soft.pixels, hard.pixels) |p, q| inline for (.{ 0, 8, 16 }) |k| {
        sum += @abs(@as(i32, @intCast(p >> k & 255)) - @as(i32, @intCast(q >> k & 255)));
        bright += p >> k & 255;
    };
    const d = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(soft.pixels.len * 3));
    errdefer std.debug.print("{s}: {d:.3} levels apart\n", .{ name, d });
    try t.expect(d < mean);
    try t.expect(bright > soft.pixels.len * 3 * 20);
    return true;
}

fn look(s: *zp.Scene) void {
    s.begin();
    s.effects = .none;
    s.camera = .{ .eye = v3(2.5, 2, 7), .target = m.all(0), .near = 0.1 };
    s.light = .{ .sun = v3(0.4, 0.7, 0.8), .sun_color = v3(1.4, 1.3, 1.2), .haze = 0, .shadow_reach = 4 };
}

test "pictures, joints, wrapping and mirrored nodes look the same on both renderers" {
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    for ([_][]const u8{ "Fox", "TextureSettingsTest", "NegativeScaleTest", "TextureCoordinateTest", "BoxVertexColors", "BoxInterleaved", "RiggedSimple" }) |name| {
        var buf: [64]u8 = undefined;
        var file = try open(try std.fmt.bufPrint(&buf, "{s}.glb", .{name}));
        defer file.deinit();
        var meshes = zp.Meshes{ .gpa = gpa };
        defer meshes.deinit();
        var model = try zp.Model.init(gpa, &meshes, &file, .{});
        defer model.deinit(gpa);
        file.dropArt();
        var pose = try model.pose(gpa);
        defer pose.deinit(gpa);
        if (file.clips.len > 0) model.play(&pose, 0, 0.4);
        model.settle(&pose);
        var s = Show{ .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 64, .quads = 1 } }, .scene = try .init(gpa, &meshes, 64) };
        defer s.stage.deinit();
        defer s.scene.deinit(gpa);
        try s.scene.allowJoints(gpa, 64);
        look(&s.scene);
        const k = 4 / m.length(model.high - model.low);
        const mid = (model.low + model.high) * m.all(k / 2);
        // Twice and in two poses, so that each must find its own joints.
        model.draw(&s.scene, &pose, .{ .x = v3(k, 0, 0), .y = v3(0, k, 0), .z = v3(0, 0, k), .at = v3(-0.7, 0, 0) - mid }, .{});
        if (file.clips.len > 0) model.play(&pose, 0, 0.1);
        model.settle(&pose);
        model.draw(&s.scene, &pose, .{ .x = v3(0, 0, -k), .y = v3(0, k, 0), .z = v3(k, 0, 0), .at = v3(1.6, 0, 0) - mid }, .{ .tint = v3(1, 0.7, 0.7) });
        try t.expectEqual(0, s.scene.dropped);
        if (!try agree(&s, name, 0.8)) return;
    }
}

test "every map does its part, alike on both renderers" {
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    // A ball with all five maps, made here: checks, bumps, bands of roughness and metal.
    const side = 64;
    var px: [4][side * side]u32 = undefined;
    for (0..side) |y| for (0..side) |x| {
        const i = y * side + x;
        px[0][i] = if ((x / 8 + y / 8) % 2 == 0) 0xffd0a040 else 0xff4060a0;
        const a = std.math.tau * @as(f32, @floatFromInt(x % 16)) / 16;
        const n = m.normalize(v3(0.5 * @sin(a), 0.3 * @cos(a), 1));
        px[1][i] = 0xff000000 | level(n[0]) << 16 | level(n[1]) << 8 | level(n[2]);
        px[2][i] = 0xff000000 | @as(u32, @intCast(255 - x)) << 16 | @as(u32, @intCast(x * 4)) << 8 | @as(u32, if (y < 32) 255 else 0);
        px[3][i] = if (y % 16 == 3) 0xff20ff60 else 0xff000000;
    };
    var images: [4]glb.Image = undefined;
    for (&images, &px) |*im, *p| im.* = .{ .w = side, .h = side, .pixels = p };
    var b = zp.mesh.Builder{ .gpa = gpa };
    defer b.deinit();
    try b.ball(zp.mesh.paint(0xffffff), .{}, 24);
    const extras = try gpa.alloc(glb.Extra, b.verts.items.len);
    defer gpa.free(extras);
    for (b.verts.items, extras, 0..) |*v, *e, i| {
        v.color = 0xffffffff;
        e.* = .{ .uv = .{ @as(f32, @floatFromInt(i % 49)) / 12, @as(f32, @floatFromInt(i / 49)) / 12 } };
    }
    var parts = [_]glb.Part{.{ .verts = b.verts.items, .extras = extras, .tris = b.tris.items, .material = 0, .skinned = false }};
    var materials = [_]glb.Material{.{ .base_map = .{ .image = 0 }, .normal_map = .{ .image = 1 }, .rough_map = .{ .image = 2 }, .occlude_map = .{ .image = 2, .wrap = .{ .mirror, .clamp } }, .emissive_map = .{ .image = 3 }, .emissive = .{ 1, 1, 1 } }};
    var nodes = [_]glb.Node{.{ .name = "", .parent = null, .rest = .{}, .fixed = null, .count = 1 }};
    const file = glb.File{ .arena = undefined, .art = undefined, .parts = &parts, .materials = &materials, .images = &images, .nodes = &nodes, .skins = &.{}, .clips = &.{} };
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var model = try zp.Model.init(gpa, &meshes, &file, .{});
    defer model.deinit(gpa);
    var pose = try model.pose(gpa);
    defer pose.deinit(gpa);
    var s = Show{ .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 64, .quads = 1 } }, .scene = try .init(gpa, &meshes, 64) };
    defer s.stage.deinit();
    defer s.scene.deinit(gpa);
    look(&s.scene);
    model.draw(&s.scene, &pose, .move(v3(-1.1, 0, 0)), .{});
    model.draw(&s.scene, &pose, .move(v3(1.3, 0.2, 0.5)), .{ .blend = .glass, .alpha = 0.6 });
    _ = try agree(&s, "maps", 0.8);
    // Taking any map away changes the picture.
    const full = try zwin.headless.run(gpa, .{ .width = 200, .height = 200 }, .from(&s), .{});
    defer gpa.free(full.pixels);
    for (0..5) |k| {
        const slot = &meshes.materials.items[0].maps[k];
        const kept = slot.*;
        slot.* = null;
        const less = try zwin.headless.run(gpa, .{ .width = 200, .height = 200 }, .from(&s), .{});
        defer gpa.free(less.pixels);
        slot.* = kept;
        var changed: usize = 0;
        for (full.pixels, less.pixels) |p, q| changed += @intFromBool(p != q);
        errdefer std.debug.print("map {d} changes {d} pixels\n", .{ k, changed });
        try t.expect(changed > 1000);
    }
}
fn level(x: f32) u32 {
    return @intFromFloat(@round((x * 0.5 + 0.5) * 255));
}

// ---- files that are wrong

/// A file from JSON text and data.
fn pack(json: []const u8, bin: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(gpa);
    const jn = std.mem.alignForward(usize, json.len, 4);
    const bn = std.mem.alignForward(usize, bin.len, 4);
    var w: [4]u8 = undefined;
    try o.appendSlice(gpa, "glTF");
    for ([_]usize{ 2, 28 + jn + bn, jn }) |n| {
        std.mem.writeInt(u32, &w, @intCast(n), .little);
        try o.appendSlice(gpa, &w);
    }
    try o.appendSlice(gpa, "JSON");
    try o.appendSlice(gpa, json);
    try o.appendNTimes(gpa, ' ', jn - json.len);
    std.mem.writeInt(u32, &w, @intCast(bn), .little);
    try o.appendSlice(gpa, &w);
    try o.appendSlice(gpa, "BIN\x00");
    try o.appendSlice(gpa, bin);
    try o.appendNTimes(gpa, 0, bn - bin.len);
    return o.toOwnedSlice(gpa);
}

/// One triangle on a joint that a clip moves.
const good =
    \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,1]}],
    \\"nodes":[{"mesh":0,"skin":0},{"translation":[0,1,0],"children":[2]},{"name":"tip"}],
    \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2},"indices":3,"material":0}]}],
    \\"materials":[{"pbrMetallicRoughness":{"metallicFactor":0.5}}],
    \\"skins":[{"joints":[1,2]}],
    \\"animations":[{"channels":[{"sampler":0,"target":{"node":2,"path":"scale"}}],"samplers":[{"input":4,"output":5}]}],
    \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
    \\{"bufferView":0,"byteOffset":36,"componentType":5121,"count":3,"type":"VEC4"},
    \\{"bufferView":0,"byteOffset":48,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
    \\{"bufferView":0,"byteOffset":60,"componentType":5123,"count":3,"type":"SCALAR"},
    \\{"bufferView":0,"byteOffset":68,"componentType":5126,"count":2,"type":"SCALAR"},
    \\{"bufferView":0,"byteOffset":76,"componentType":5126,"count":2,"type":"VEC3"}],
    \\"bufferViews":[{"buffer":0,"byteLength":100}],"buffers":[{"byteLength":100}]}
;
fn goodData() [100]u8 {
    var b: [100]u8 = @splat(0);
    const put = struct {
        fn f(to: []u8, x: f32) void {
            std.mem.writeInt(u32, to[0..4], @bitCast(x), .little);
        }
    }.f;
    put(b[12..], 1);
    put(b[28..], 1);
    for (0..3) |i| {
        b[36 + i * 4 + 1] = 1;
        b[48 + i * 4] = 128;
        b[48 + i * 4 + 1] = 127;
        b[60 + i * 2] = @intCast(i);
    }
    put(b[72..], 1);
    for (0..6) |i| put(b[76 + i * 4 ..], 1);
    return b;
}
fn try_(json: []const u8, bin: []const u8) glb.Error!void {
    const b = pack(json, bin) catch return error.OutOfMemory;
    defer gpa.free(b);
    var f = try glb.read(gpa, b, .{});
    f.deinit();
}

test "each broken rule is refused, by the right name" {
    const data = goodData();
    try try_(good, &data);
    const Case = struct { []const u8, []const u8, glb.Error };
    for ([_]Case{
        .{ "\"version\":\"2.0\"", "\"version\":\"1.0\"", error.Unsupported },
        .{ "\"asset\":{\"version\":\"2.0\"},", "", error.BadFile },
        .{ "\"scene\":0", "\"scene\":7", error.BadFile },
        .{ "\"nodes\":[0,1]", "\"nodes\":[0,1,2]", error.BadFile },
        .{ "\"nodes\":[0,1]", "\"nodes\":[0]", error.BadFile },
        .{ "\"nodes\":[0,1]", "\"nodes\":[0,1,1]", error.BadFile },
        .{ "\"children\":[2]", "\"children\":[1]", error.BadFile },
        .{ "\"children\":[2]", "\"children\":[2,2]", error.BadFile },
        .{ "\"children\":[2]", "\"children\":[99]", error.BadFile },
        .{ "\"name\":\"tip\"", "\"children\":[1]", error.BadFile },
        .{ "\"mesh\":0,", "\"mesh\":1,", error.BadFile },
        .{ "\"skin\":0", "\"skin\":1", error.BadFile },
        .{ "\"mesh\":0,\"skin\":0", "\"skin\":0", error.BadFile },
        .{ "\"translation\":[0,1,0]", "\"translation\":[0,1e39,0]", error.BadFile },
        .{ "\"translation\":[0,1,0]", "\"rotation\":[0,0,0,0]", error.BadFile },
        .{ "\"translation\":[0,1,0]", "\"matrix\":[1,0,0,1,0,1,0,0,0,0,1,0,0,0,0,1]", error.BadFile },
        .{ "\"indices\":3", "\"indices\":2", error.BadFile },
        .{ "\"indices\":3", "\"indices\":9", error.BadFile },
        .{ "\"indices\":3", "\"mode\":1", error.Unsupported },
        .{ "\"indices\":3", "\"mode\":9", error.BadFile },
        .{ "\"indices\":3", "\"targets\":[{\"POSITION\":0}]", error.Unsupported },
        .{ "\"POSITION\":0,", "", error.Unsupported },
        .{ "\"JOINTS_0\":1,", "", error.BadFile },
        .{ "\"JOINTS_0\":1,", "\"JOINTS_0\":1,\"JOINTS_1\":1,", error.Unsupported },
        .{ "\"material\":0", "\"material\":1", error.BadFile },
        .{ "\"metallicFactor\":0.5", "\"metallicFactor\":1.5", error.BadFile },
        .{ "\"metallicFactor\":0.5", "\"baseColorTexture\":{\"index\":0}", error.BadFile },
        .{ "{\"metallicFactor\":0.5}", "{},\"alphaMode\":\"MASK\"", error.Unsupported },
        .{ "\"joints\":[1,2]", "\"joints\":[1]", error.BadFile },
        .{ "\"joints\":[1,2]", "\"joints\":[]", error.BadFile },
        .{ "\"joints\":[1,2]", "\"joints\":[1,5]", error.BadFile },
        .{ "\"joints\":[1,2]", "\"joints\":[1,2],\"inverseBindMatrices\":0", error.BadFile },
        .{ "\"path\":\"scale\"", "\"path\":\"weights\"", error.Unsupported },
        .{ "\"path\":\"scale\"", "\"path\":\"rotation\"", error.BadFile },
        .{ "\"sampler\":0", "\"sampler\":1", error.BadFile },
        .{ "\"input\":4", "\"input\":3", error.BadFile },
        .{ "\"output\":5}", "\"output\":5,\"interpolation\":\"CUBICSPLINE\"}", error.BadFile },
        .{ "\"componentType\":5126,\"count\":3", "\"componentType\":5130,\"count\":3", error.BadFile },
        .{ "\"count\":3,\"type\":\"VEC3\"", "\"count\":4000000000,\"type\":\"VEC3\"", error.BadFile },
        .{ "\"count\":3,\"type\":\"VEC3\"", "\"count\":18446744073709551615,\"type\":\"VEC3\"", error.BadFile },
        .{ "\"count\":3,\"type\":\"VEC3\"", "\"count\":0,\"type\":\"VEC3\"", error.BadFile },
        .{ "\"count\":3,\"type\":\"VEC3\"", "\"count\":-3,\"type\":\"VEC3\"", error.BadFile },
        .{ "\"count\":3,\"type\":\"VEC3\"", "\"count\":3,\"type\":\"VEC3\",\"sparse\":{\"count\":1}", error.Unsupported },
        .{ "\"byteOffset\":36", "\"byteOffset\":96", error.BadFile },
        .{ "\"byteOffset\":36", "\"byteOffset\":18446744073709551610", error.BadFile },
        .{ "\"byteOffset\":60", "\"byteOffset\":61", error.BadFile },
        .{ "\"byteLength\":100}],\"buffers\"", "\"byteLength\":101}],\"buffers\"", error.BadFile },
        .{ "\"byteLength\":100}],\"buffers\"", "\"byteLength\":100,\"byteStride\":2}],\"buffers\"", error.BadFile },
        .{ "\"byteLength\":100}],\"buffers\"", "\"byteLength\":100,\"byteOffset\":18446744073709551615}],\"buffers\"", error.BadFile },
        .{ "\"buffers\":[{\"byteLength\":100}]", "\"buffers\":[{\"byteLength\":104}]", error.BadFile },
        .{ "\"buffers\":[{\"byteLength\":100}]", "\"buffers\":[{\"byteLength\":100,\"uri\":\"/etc/passwd\"}]", error.Unsupported },
        .{ "\"scene\":0", "\"scene\":0,\"extensionsRequired\":[\"KHR_draco_mesh_compression\"]", error.Unsupported },
        .{ "\"scene\":0", "\"scene\":0,\"images\":[{\"uri\":\"http://example.com/a.png\"}]", error.Unsupported },
        .{ "\"scene\":0", "\"scene\":0,\"images\":[{\"bufferView\":0}]", error.Unsupported },
        .{ "\"scene\":0", "\"scene\":0,\"scene\":0", error.BadFile },
    }) |c| {
        const n = std.mem.replacementSize(u8, good, c[0], c[1]);
        const json = try gpa.alloc(u8, n);
        defer gpa.free(json);
        const times = std.mem.replace(u8, good, c[0], c[1], json);
        errdefer std.debug.print("{s} -> {s}\n", .{ c[0], c[1] });
        try t.expect(times > 0);
        try t.expectError(c[2], try_(json, &data));
    }
    // Numbers in the data that no surface can have.
    var bad = data;
    std.mem.writeInt(u32, bad[0..4], 0x7fc00000, .little);
    try t.expectError(error.BadFile, try_(good, &bad));
    bad = data;
    bad[37] = 2;
    try t.expectError(error.BadFile, try_(good, &bad));
    bad = data;
    bad[64] = 3;
    try t.expectError(error.BadFile, try_(good, &bad));
    // Times that do not go forward.
    bad = data;
    std.mem.writeInt(u32, bad[72..76], 0, .little);
    try t.expectError(error.BadFile, try_(good, &bad));
}

test "limits hold" {
    const b = try load("Fox.glb");
    defer gpa.free(b);
    inline for (.{ "bytes", "json", "vertices", "triangles", "nodes", "joints", "images", "pixels", "keys" }) |name| {
        var l = glb.Limits{};
        @field(l, name) = 0;
        try t.expectError(error.TooLarge, glb.read(gpa, b, l));
    }
}

test "damaged files are refused or load whole, and never crash" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    const data = goodData();
    const small = try pack(good, &data);
    defer gpa.free(small);
    const fox = try load("Fox.glb");
    defer gpa.free(fox);
    const settings = try load("InterpolationTest.glb");
    defer gpa.free(settings);
    var loaded: usize = 0;
    for ([_][]const u8{ small, settings, fox }, [_]usize{ 20_000, 3000, 300 }) |from, rounds| {
        const json = 20 + std.mem.readInt(u32, from[12..16], .little);
        const b = try gpa.dupe(u8, from);
        defer gpa.free(b);
        for (0..rounds) |i| {
            @memcpy(b, from);
            // Mostly in the JSON, where digits turn into other digits.
            for (0..1 + i % 4) |_| {
                const at = if (i % 5 == 0) r.uintLessThan(usize, b.len) else r.uintLessThan(usize, json);
                b[at] = if (std.ascii.isDigit(b[at]) and i % 7 != 0) '0' + r.uintLessThan(u8, 10) else if (i % 3 == 0) r.int(u8) else b[at] ^ @as(u8, 1) << r.int(u3);
            }
            var n = b.len;
            if (i % 11 == 0) {
                // Cut short, but with a length that says so.
                n = r.uintAtMost(usize, b.len);
                if (n >= 12) std.mem.writeInt(u32, b[8..12], @intCast(n), .little);
            }
            var f = glb.read(gpa, b[0..n], .{}) catch continue;
            defer f.deinit();
            loaded += 1;
            var meshes = zp.Meshes{ .gpa = gpa };
            defer meshes.deinit();
            var model = zp.Model.init(gpa, &meshes, &f, .{ .max_side = 16 }) catch |e| {
                if (e == error.NothingToDraw) continue;
                return e;
            };
            defer model.deinit(gpa);
            var pose = try model.pose(gpa);
            defer pose.deinit(gpa);
            for (0..f.clips.len) |c| for ([_]f32{ -1, 0, 0.5, 1e9, std.math.nan(f32) }) |time| {
                model.play(&pose, @intCast(c), time);
                model.settle(&pose);
            };
        }
    }
    errdefer std.debug.print("{d} loaded\n", .{loaded});
    try t.expect(loaded > 500);
}

test "running out of memory anywhere leaks nothing" {
    const data = goodData();
    const b = try pack(good, &data);
    defer gpa.free(b);
    try t.checkAllAllocationFailures(gpa, struct {
        fn go(a: std.mem.Allocator, bytes: []const u8) !void {
            var f = try glb.read(a, bytes, .{});
            defer f.deinit();
            var meshes = zp.Meshes{ .gpa = a };
            defer meshes.deinit();
            var model = try zp.Model.init(a, &meshes, &f, .{});
            defer model.deinit(a);
        }
    }.go, .{b});
}
