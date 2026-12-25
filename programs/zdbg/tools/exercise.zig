//! Runs everything that reads a file over one file, which may be damaged. What counts is
//! that it comes back, and in time.

const std = @import("std");
const zdbg = @import("zdbg");
const Allocator = std.mem.Allocator;

pub fn all(gpa: Allocator, file: []const u8, debug: ?[]const u8, random: std.Random) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const im = zdbg.parse(arena, file, null) catch |e| return only(e);
    const d = if (debug) |x| zdbg.parse(arena, x, null) catch |e| return only(e) else im;
    var pcs: [48]u64 = undefined;
    for (&pcs) |*p| p.* = address(&im, random);
    for (pcs) |pc| if (im.symbolAt(pc)) |s| std.mem.doNotOptimizeAway(im.symbolName(s).len);

    lookups: {
        var s = zdbg.Symbolizer.init(gpa, arena, im, d, .{ .unpacked_max = 16 << 20 }) catch |e| {
            try only(e);
            break :lookups;
        };
        defer s.deinit();
        for (pcs) |pc| {
            const r = s.lookup(pc, arena) catch |e| {
                try only(e);
                continue;
            };
            for (r.locations) |l| if (l.file) |f| {
                var none: std.Io.Writer.Discarding = .init(&.{});
                f.format(&none.writer) catch {};
            };
        }
    }

    const modules = [_]zdbg.unwind.Module{zdbg.unwind.Module.init(arena, gpa, &im, &d, 0) catch |e| return only(e)};
    var without = modules;
    without[0].eh_frame = null;
    without[0].debug_frame = null;
    const memory: zdbg.machine.Memory = .{ .ctx = @constCast(&im), .readFn = struct {
        fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
            const x: *const zdbg.Image = @ptrCast(@alignCast(ctx));
            return x.memory(addr, out);
        }
    }.read };
    for (pcs) |pc| for ([_][]const zdbg.unwind.Module{ &modules, &without }) |m| {
        var r: zdbg.machine.Registers = .{ .arch = im.arch };
        for (0..zdbg.machine.register_count) |i| r.set(@intCast(i), address(&im, random));
        r.set(zdbg.machine.pcNumber(im.arch), pc);
        var w: zdbg.unwind.Walker = .init(m, memory, r);
        for (0..64) |_| _ = w.next() orelse break;
    };
}

/// Running out of memory is for the caller to see, all other errors are answers.
fn only(e: anyerror) Allocator.Error!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
}

fn address(im: *const zdbg.Image, random: std.Random) u64 {
    for (0..8) |_| {
        if (im.segments.len == 0) break;
        const s = im.segments[random.uintLessThan(usize, im.segments.len)];
        if (s.mem_size != 0) return s.addr +% random.uintLessThan(u64, s.mem_size);
    }
    return random.int(u64);
}

/// Damages a copy of a file: some bytes at random places, small numbers and large ones where
/// lengths tend to be, or a cut.
pub fn damage(b: []u8, random: std.Random) []u8 {
    if (b.len < 16) return b;
    if (random.uintLessThan(u8, 16) == 0) return b[0..random.uintLessThan(usize, b.len)];
    for (0..random.uintAtMost(u8, 24) + 1) |_| {
        // Headers are few and matter much.
        const at = if (random.uintLessThan(u8, 4) == 0) random.uintLessThan(usize, @min(b.len, 1024)) else random.uintLessThan(usize, b.len);
        switch (random.uintLessThan(u8, 5)) {
            0 => b[at] = random.int(u8),
            1 => b[at] ^= @as(u8, 1) << random.int(u3),
            2 => b[at] = ([_]u8{ 0, 1, 0x7f, 0x80, 0xff })[random.uintLessThan(usize, 5)],
            3 => @memset(b[at..@min(at + 8, b.len)], 0xff),
            else => {
                const n = @min(random.uintAtMost(usize, 32), b.len - at);
                const from = random.uintAtMost(usize, b.len - n);
                std.mem.copyForwards(u8, b[at..][0..n], b[from..][0..n]);
            },
        }
    }
    return b;
}
