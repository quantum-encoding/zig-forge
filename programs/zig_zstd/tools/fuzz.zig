//! Damaged and made-up input for all that reads: fuzz SECONDS SEED FILE...
//!
//! FILEs are .zst, .xz and dictionaries, and content for the encoder. The build has to
//! have safety checks: a crash is the failure looked for, besides these. Decoding in one
//! piece, in pieces, and straight into memory has to agree, no more memory than allowed
//! is taken, and what the encoder writes from the same data decodes to it.
//!
//! All memory, of the input, the output, dictionaries and the library's own, ends directly
//! before a page that faults when touched, or begins directly after one.

const std = @import("std");
const zstd = @import("zstd");
const guard = @import("guard");

const window_max = 1 << 23;
const out_max = 1 << 24;

/// Counts what is allocated, and refuses more than `max`.
const Limited = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    max: usize,

    fn allocator(l: *Limited) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, r: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(p));
        if (l.used + n > l.max) @panic("more memory than allowed");
        l.used += n;
        return l.child.rawAlloc(n, a, r);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn free(p: *anyopaque, b: []u8, a: std.mem.Alignment, r: usize) void {
        const l: *Limited = @ptrCast(@alignCast(p));
        l.used -= b.len;
        l.child.rawFree(b, a, r);
    }
};

/// Buffers for the pieces, of which the part beside the guard is used.
const Edge = struct {
    place: guard.Place,
    in: []u8,
    out: []u8,

    fn init(comptime p: guard.Place) !Edge {
        return .{ .place = p, .in = try p.allocator().alloc(u8, 3000), .out = try p.allocator().alloc(u8, out_max + 1) };
    }
    fn part(e: *const Edge, b: []u8, n: usize) []u8 {
        return if (e.place == .end) b[b.len - n ..] else b[0..n];
    }
};

const Result = struct { bytes: usize, hash: u64, failure: ?anyerror };

fn drive(d: anytype, in: []const u8, r: ?std.Random, edge: *const Edge) Result {
    var hash: std.hash.XxHash64 = .init(0);
    var from: usize = 0;
    var total: usize = 0;
    const failure: ?anyerror = while (true) {
        const n = if (r) |x| @min(in.len - from, x.uintAtMost(usize, if (x.boolean()) 5 else 3000)) else in.len - from;
        const room = if (r) |x| x.uintAtMost(usize, if (x.boolean()) 5 else 3000) else edge.out.len;
        const out = edge.part(edge.out, room);
        const piece = if (r == null) in[from..] else piece: {
            const p = edge.part(edge.in, n);
            @memcpy(p, in[from..][0..n]);
            break :piece p;
        };
        const s = d.decode(piece, out) catch |e| break e;
        if (s.in > n or s.out > room) @panic("more than there was");
        hash.update(out[0..s.out]);
        from += s.in;
        total += s.out;
        if (total > out_max) break null;
        if (from == in.len and n == 0 and s.out == 0 and room > 0 and !s.frame_end) {
            d.finish() catch |e| break e;
            break null;
        }
    };
    return .{ .bytes = total, .hash = hash.final(), .failure = failure };
}

fn mutate(r: std.Random, b: *std.ArrayList(u8), gpa: std.mem.Allocator, other: []const u8) !void {
    const some = [_]u8{ 0, 1, 2, 0x7f, 0x80, 0xfe, 0xff };
    for (0..@as(usize, 1) << r.uintAtMost(u3, 4)) |_| {
        if (b.items.len == 0) return;
        // Headers are at the start, and matter most.
        const at = r.uintLessThan(usize, if (r.boolean()) @min(b.items.len, 40) else b.items.len);
        switch (r.uintLessThan(u8, 8)) {
            0, 1 => b.items[at] ^= @as(u8, 1) << r.int(u3),
            2 => b.items[at] = r.int(u8),
            3 => b.items[at] = some[r.uintLessThan(usize, some.len)],
            4 => b.items[at] +%= if (r.boolean()) 1 else 255,
            5 => b.replaceRangeAssumeCapacity(at, @min(b.items.len - at, r.uintAtMost(usize, 20)), &.{}),
            6 => if (r.uintLessThan(u8, 4) == 0) {
                b.items.len = at;
            },
            else => {
                const n = @min(other.len, r.uintAtMost(usize, 60));
                if (n == 0) continue;
                const o = r.uintAtMost(usize, other.len - n);
                try b.insertSlice(gpa, at, other[o..][0..n]);
            },
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const r = prng.random();
    const files = args[3..];
    const data = try init.arena.allocator().alloc([]u8, files.len);
    for (data, files) |*d, f| d.* = try std.Io.Dir.cwd().readFileAlloc(io, f, gpa, .limited(1 << 26));

    const edges = [_]Edge{ try .init(.end), try .init(.start) };
    // The window, what the state needs, and a dictionary.
    var limited: Limited = .{ .child = undefined, .max = window_max + (1 << 20) };
    const la = limited.allocator();
    var b: std.ArrayList(u8) = .empty;
    try b.ensureTotalCapacity(gpa, 1 << 22);
    var counts: struct { all: u64 = 0, good: u64 = 0, xz: u64 = 0, dictionaries: u64 = 0, encoded: u64 = 0 } = .{};
    const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
    while (std.Io.Timestamp.now(io, .awake).nanoseconds - start < seconds * std.time.ns_per_s) {
        for (0..20) |_| {
            const which = r.uintLessThan(usize, data.len);
            const seed = prng.s;
            errdefer std.debug.print("seed {any}, file {s}\n", .{ seed, files[which] });
            const edge = &edges[r.uintLessThan(usize, 2)];
            limited.child = switch (edge.place) {
                inline else => |p| comptime p.allocator(),
            };
            const ga = limited.child;
            b.clearRetainingCapacity();
            const whole = data[which];
            const cut = whole[0..@min(whole.len, 1 << 18)];
            try b.appendSlice(gpa, cut);
            if (r.uintLessThan(u8, 20) > 0) try mutate(r, &b, gpa, data[r.uintLessThan(usize, data.len)]);
            if (std.mem.endsWith(u8, files[which], ".xz")) {
                // CRCs of the headers made right let more of the damage through.
                if (b.items.len > 12 and r.uintLessThan(u8, 4) > 0) {
                    seal(b.items[6..12]);
                    const n = (@as(usize, b.items[12]) + 1) * 4;
                    if (n > 4 and b.items.len >= 12 + n) seal(b.items[12..][0..n]);
                }
                const in = try ga.dupe(u8, b.items);
                defer ga.free(in);
                const check = r.boolean();
                var one: zstd.Xz = try .init(la, .{ .memory_max = limited.max, .checksum = if (check) .verify else .ignore });
                const x = drive(&one, in, null, edge);
                one.reset();
                const y = drive(&one, in, r, edge);
                one.deinit();
                try agree(x, y);
                counts.xz += 1;
                if (x.failure == null) counts.good += 1;
            } else {
                // Any file can be a dictionary.
                const d_from = data[r.uintLessThan(usize, data.len)];
                var dict: ?zstd.Dictionary = null;
                var db: std.ArrayList(u8) = .empty;
                defer db.deinit(gpa);
                var dg: []u8 = &.{};
                defer ga.free(dg);
                if (r.uintLessThan(u8, 3) == 0) {
                    try db.appendSlice(gpa, d_from[0..@min(d_from.len, 1 << 17)]);
                    if (r.boolean()) try mutate(r, &db, gpa, whole);
                    dg = try ga.dupe(u8, db.items);
                    dict = zstd.Dictionary.init(la, dg) catch null;
                    if (dict != null) counts.dictionaries += 1;
                }
                defer if (dict) |*d| d.deinit(la);
                const dicts = [_]*const zstd.Dictionary{if (dict) |*d| d else undefined};
                const options: zstd.Decoder.Options = .{
                    .window_max = window_max,
                    .dictionaries = if (dict != null) &dicts else &.{},
                    .checksum = if (r.uintLessThan(u8, 4) == 0) .verify else .ignore,
                };
                const in = try ga.dupe(u8, b.items);
                defer ga.free(in);
                var one: zstd.Decoder = try .init(la, options);
                const x = drive(&one, in, null, edge);
                one.reset();
                const y = drive(&one, in, r, edge);
                try agree(x, y);
                one.reset();
                const room = if (x.failure == null and r.boolean()) x.bytes else r.uintAtMost(usize, 1 << 20);
                const buf = edge.part(edge.out, room);
                if (one.decodeAll(in, buf)) |n| {
                    if (x.failure == null and (n != x.bytes or std.hash.XxHash64.hash(0, buf[0..n]) != x.hash)) return error.WholeDiffers;
                } else |_| if (x.failure == null and x.bytes <= room) return error.WholeFails;
                one.deinit();
                if (x.failure == null) counts.good += 1;

                // The same bytes as content. With a dictionary that was accepted, too.
                if (r.uintLessThan(u8, 3) == 0) {
                    counts.encoded += 1;
                    const content = try ga.dupe(u8, in[0..@min(in.len, 1 << 16)]);
                    defer ga.free(content);
                    try roundtrip(ga, r, content, if (dict) |*d| d else null, edge);
                }
            }
            counts.all += 1;
        }
    }
    std.debug.print("{d} inputs, {d} of them good, {d} .xz, {d} dictionaries accepted, {d} encoded and decoded\n", .{ counts.all, counts.good, counts.xz, counts.dictionaries, counts.encoded });
}

fn seal(b: []u8) void {
    std.mem.writeInt(u32, b[b.len - 4 ..][0..4], std.hash.Crc32.hash(b[0 .. b.len - 4]), .little);
}

fn agree(x: Result, y: Result) !void {
    const cut = x.bytes > out_max or y.bytes > out_max;
    if (cut) return;
    if ((x.failure == null) != (y.failure == null)) return error.PiecesDiffer;
    if (x.failure) |e| {
        if (e != y.failure.?) {
            std.debug.print("{s} and in pieces {s}\n", .{ @errorName(e), @errorName(y.failure.?) });
            return error.PiecesDiffer;
        }
    } else if (x.bytes != y.bytes or x.hash != y.hash) return error.PiecesDiffer;
}

fn roundtrip(gpa: std.mem.Allocator, r: std.Random, content: []const u8, dict: ?*const zstd.Dictionary, edge: *const Edge) !void {
    const levels = [_]i32{ -100, -5, -1, 1, 2, 3, 4, 5, 6, 7, 9, 12, 13, 15, 16, 18, 19, 22 };
    const level = levels[r.uintLessThan(usize, levels.len)];
    var e: zstd.Encoder = try .init(gpa, .{
        .level = level,
        .long = r.uintLessThan(u8, 4) == 0,
        .window_log = if (r.boolean()) r.intRangeAtMost(u5, 10, 20) else null,
        .checksum = r.boolean(),
        .content_size = if (r.boolean()) content.len else null,
        .dictionary = dict,
    });
    defer e.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    var from: usize = 0;
    while (true) {
        const n = @min(content.len - from, r.uintAtMost(usize, 40000));
        const last = from + n == content.len;
        const mode: zstd.Encoder.Mode = if (last) .end else if (r.uintLessThan(u8, 4) == 0) .flush else .run;
        const room = edge.part(edge.out, r.uintAtMost(usize, 5000));
        const s = try e.encode(content[from..][0..n], room, mode);
        try out.appendSlice(std.heap.page_allocator, room[0..s.out]);
        from += s.in;
        if (mode == .end and s.done) break;
    }
    const dicts = [_]*const zstd.Dictionary{dict orelse undefined};
    var d: zstd.Decoder = try .init(gpa, .{ .window_max = 1 << 27, .dictionaries = if (dict != null) &dicts else &.{} });
    defer d.deinit();
    const x = drive(&d, out.items, null, edge);
    if (x.failure != null or x.bytes != content.len or x.hash != std.hash.XxHash64.hash(0, content)) {
        std.debug.print("level {d}: {any}\n", .{ level, x });
        return error.RoundtripDiffers;
    }
}
