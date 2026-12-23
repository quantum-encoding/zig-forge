//! The pieces run headless with fixed seeds: against golden pictures, against themselves on
//! another number of threads and lanes, and the CPU against the GPU.
//!
//! A golden is a drift lock: it says the picture is still the one that was looked at, within a
//! small tolerance, since the last bits of floating point differ between processors.

const std = @import("std");
const zwin = @import("zwin");
const Pool = @import("pool.zig").Pool;
const Marbles = @import("marbles/main.zig").Marbles;
const Ink = @import("ink/main.zig").Ink;
const Island = @import("island/main.zig").Island;
const Mycelium = @import("mycelium/main.zig").Mycelium;
const options = @import("build_options");
const t = std.testing;
const gpa = t.allocator;

test {
    _ = @import("pool.zig");
    _ = @import("simd.zig");
    _ = @import("marbles/scene.zig");
    _ = @import("ink/fluid.zig");
    _ = @import("island/raster.zig");
    _ = @import("island/world.zig");
    _ = @import("island/light.zig");
}

const w = 220;
const h = 144;
const size = zwin.Options{ .width = w, .height = h };
const Surface = @typeInfo(@typeInfo(@TypeOf(zwin.headless.run)).@"fn".return_type.?).error_union.payload;

/// Mean difference of a colour channel, in levels of 255.
fn difference(a: []const u32, b: []const u32) f64 {
    var sum: u64 = 0;
    for (a, b) |p, q| inline for (.{ 0, 8, 16 }) |s| {
        sum += @abs(@as(i32, @intCast(p >> s & 255)) - @as(i32, @intCast(q >> s & 255)));
    };
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(a.len * 3));
}

/// Compare with goldens/NAME.ppm, or write it with `-Dupdate-goldens=true`.
fn golden(comptime name: []const u8, s: Surface, tolerance: f64) !void {
    const path = "goldens/" ++ name ++ ".ppm";
    const header = std.fmt.comptimePrint("P6\n{d} {d}\n255\n", .{ w, h });
    var bytes: [header.len + w * h * 3]u8 = undefined;
    if (options.update_goldens) {
        @memcpy(bytes[0..header.len], header);
        for (s.pixels, 0..) |p, i| bytes[header.len + i * 3 ..][0..3].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
        const f = std.c.fopen(path, "wb") orelse return error.OpenFailed;
        defer _ = std.c.fclose(f);
        if (std.c.fwrite(&bytes, 1, bytes.len, f) != bytes.len) return error.WriteFailed;
        return;
    }
    const f = std.c.fopen(path, "rb") orelse return error.NoGolden;
    defer _ = std.c.fclose(f);
    if (std.c.fread(&bytes, 1, bytes.len, f) != bytes.len or !std.mem.startsWith(u8, &bytes, header)) return error.BadGolden;
    const want = try gpa.alloc(u32, w * h);
    defer gpa.free(want);
    for (want, 0..) |*p, i| {
        const c = bytes[header.len + i * 3 ..][0..3];
        p.* = @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
    }
    const d = difference(s.pixels, want);
    if (d > tolerance) {
        std.debug.print("{s} differs by {d:.2} levels; {d:.2} allowed\n", .{ path, d, tolerance });
        return error.GoldenMismatch;
    }
}

fn marbles(threads: usize, engine: anytype, samples: u32, seed: u32) !Surface {
    var pool: Pool = undefined;
    try pool.init(gpa, threads);
    defer pool.deinit();
    var m = Marbles.init(gpa, &pool, seed, engine);
    defer m.deinit();
    m.samples = samples;
    var o = size;
    if (engine == .gpu) o.graphics = .metal;
    return zwin.headless.run(gpa, o, .from(&m), .{ .frames = 1 });
}

test "marbles: golden, threads, lanes, GPU" {
    var a = try marbles(1, .vector, 24, 1);
    defer a.deinit(gpa);
    try golden("marbles", a, 1.5);
    var b = try marbles(3, .vector, 24, 1);
    defer b.deinit(gpa);
    try t.expectEqualSlices(u32, a.pixels, b.pixels);
    var c = try marbles(2, .scalar, 24, 1);
    defer c.deinit(gpa);
    try t.expect(difference(a.pixels, c.pixels) < 1);
    // Rounding sends some paths elsewhere on the GPU, but far fewer than another seed does.
    var g = marbles(1, .gpu, 24, 1) catch |e| return if (e == error.NoGpu) {} else e;
    defer g.deinit(gpa);
    try t.expect(difference(a.pixels, g.pixels) < 2);
}

test "marbles: clicking focuses, dragging turns, space rearranges" {
    var pool: Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    var m = Marbles.init(gpa, &pool, 1, .vector);
    defer m.deinit();
    const before = m.aim;
    var s = try zwin.headless.run(gpa, size, .from(&m), .{ .frames = 6, .steps = &.{
        .{ .frame = 1, .event = .{ .button = .{ .x = 70, .y = 105, .pressed = true } } },
        .{ .frame = 1, .event = .{ .button = .{ .x = 70, .y = 105, .pressed = false } } },
        .{ .frame = 2, .event = .{ .button = .{ .x = 10, .y = 10, .pressed = true } } },
        .{ .frame = 2, .event = .{ .motion = .{ .x = 60, .y = 10 } } },
        .{ .frame = 2, .event = .{ .button = .{ .x = 60, .y = 10, .pressed = false } } },
        .{ .frame = 3, .event = .press(' ') },
    } });
    defer s.deinit(gpa);
    try t.expect(m.aim.focus != before.focus);
    try t.expectApproxEqAbs(before.yaw - 0.3, m.aim.yaw, 1e-5);
    try t.expectEqual(@as(u32, 2), m.seed);
}

fn ink(threads: usize) !Surface {
    var pool: Pool = undefined;
    try pool.init(gpa, threads);
    defer pool.deinit();
    var s = Ink.init(gpa, &pool, 1);
    defer s.deinit();
    return zwin.headless.run(gpa, size, .from(&s), .{ .frames = 150 });
}

test "ink: golden, threads" {
    var a = try ink(1);
    defer a.deinit(gpa);
    try golden("ink", a, 2.5);
    var b = try ink(3);
    defer b.deinit(gpa);
    try t.expectEqualSlices(u32, a.pixels, b.pixels);
}

test "ink: a press pours where it is, a resize keeps it, C clears it" {
    var pool: Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    var s = Ink.init(gpa, &pool, 1);
    defer s.deinit();
    s.alone = 0;
    var last = try zwin.headless.run(gpa, size, .from(&s), .{ .frames = 12, .steps = &.{
        .{ .frame = 0, .event = .{ .button = .{ .x = 50, .y = 40, .pressed = true } } },
        .{ .frame = 9, .event = .{ .button = .{ .x = 50, .y = 40, .pressed = false } } },
        .{ .frame = 11, .event = .{ .resize = .{ .width = w * 2, .height = h * 2, .scale = 1 } } },
    } });
    defer last.deinit(gpa);
    const f = &s.fluid.?;
    errdefer std.debug.print("poured {d}, elsewhere {d}\n", .{ f.dye[80 * f.dw + 100][0], f.dye[240 * f.dw + 400][0] });
    try t.expect(f.dw == w * 2);
    try t.expect(f.dye[80 * f.dw + 100][0] > 0.2);
    try t.expect(f.dye[240 * f.dw + 400][0] < 1e-3);
    var again = try zwin.headless.run(gpa, .{ .width = w * 2, .height = h * 2 }, .from(&s), .{ .frames = 1, .steps = &.{.{ .frame = 0, .event = .press('c') }} });
    defer again.deinit(gpa);
    for (s.fluid.?.dye) |d| try t.expect(d[0] < 1e-6);
}

fn island(threads: usize, one_lane: bool) !Surface {
    var pool: Pool = undefined;
    try pool.init(gpa, threads);
    defer pool.deinit();
    const s = try gpa.create(Island);
    defer gpa.destroy(s);
    try s.init(gpa, &pool, 1);
    defer s.deinit();
    if (one_lane) {
        s.screen.lanes = .one;
        s.shadow.lanes = .one;
    }
    return zwin.headless.run(gpa, size, .from(s), .{ .frames = 2 });
}

test "island: golden, threads, lanes" {
    var a = try island(1, false);
    defer a.deinit(gpa);
    try golden("island", a, 1.5);
    var b = try island(3, false);
    defer b.deinit(gpa);
    try t.expectEqualSlices(u32, a.pixels, b.pixels);
    var c = try island(2, true);
    defer c.deinit(gpa);
    try t.expect(difference(a.pixels, c.pixels) < 0.5);
}

test "island: a click plants a tree, on land" {
    var pool: Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    const s = try gpa.create(Island);
    defer gpa.destroy(s);
    try s.init(gpa, &pool, 1);
    defer s.deinit();
    s.turning = false;
    var steps: [2 * 60]zwin.headless.Step = undefined;
    // Sixty clicks over the picture: some on land, some at sea.
    for (0..60) |i| {
        const x: f32 = @floatFromInt(12 + (i % 10) * 21);
        const y: f32 = @floatFromInt(20 + (i / 10) * 20);
        steps[2 * i] = .{ .frame = 1, .event = .{ .button = .{ .x = x, .y = y, .pressed = true } } };
        steps[2 * i + 1] = .{ .frame = 1, .event = .{ .button = .{ .x = x, .y = y, .pressed = false } } };
    }
    var last = try zwin.headless.run(gpa, size, .from(s), .{ .frames = 3, .steps = &steps });
    defer last.deinit(gpa);
    try t.expect(s.world.trees > 0 and s.world.trees < 60);
}

fn mycelium(threads: usize, gpu: bool, frames: u64) !Surface {
    var pool: Pool = undefined;
    try pool.init(gpa, threads);
    defer pool.deinit();
    var m = Mycelium.init(gpa, &pool, 3, gpu, 30_000);
    defer m.deinit();
    var o = size;
    if (gpu) o.graphics = .metal;
    return zwin.headless.run(gpa, o, .from(&m), .{ .frames = frames });
}

test "mycelium: golden, threads, GPU" {
    var a = try mycelium(1, false, 90);
    defer a.deinit(gpa);
    try golden("mycelium", a, 3);
    var b = try mycelium(3, false, 90);
    defer b.deinit(gpa);
    try t.expectEqualSlices(u32, a.pixels, b.pixels);
    // Each step feeds the next, so the processors agree closely only at first.
    var c = try mycelium(2, false, 8);
    defer c.deinit(gpa);
    var g = mycelium(1, true, 8) catch |e| return if (e == error.NoGpu) {} else e;
    defer g.deinit(gpa);
    const d = difference(c.pixels, g.pixels);
    if (d > 3) std.debug.print("CPU and GPU differ by {d:.2} levels\n", .{d});
    try t.expect(d <= 3);
}
