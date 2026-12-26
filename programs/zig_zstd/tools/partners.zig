//! Damaged frames and .xz files, read here and by libzstd and liblzma: partners SECONDS SEED FILE...
//!
//! What is taken here the partner has to take as well, with the same bytes. What only the
//! partner takes is counted by the error it has here; each kind is explained in AUDIT.md.
//! Of what both refuse, the bytes before the damage have to agree as far as both give some.
//!
//! usage: partners SECONDS SEED FILE...   one thread for each CPU
//!        partners --case SEED NUMBER FILE...

const std = @import("std");
const zstd = @import("zstd");
const Allocator = std.mem.Allocator;

const c = struct {
    const Buffer = extern struct { ptr: ?*anyopaque, size: usize, pos: usize = 0 };
    extern "c" fn ZSTD_versionString() [*:0]const u8;
    extern "c" fn ZSTD_createDCtx() ?*anyopaque;
    extern "c" fn ZSTD_freeDCtx(?*anyopaque) usize;
    extern "c" fn ZSTD_DCtx_reset(?*anyopaque, c_int) usize;
    extern "c" fn ZSTD_DCtx_setParameter(?*anyopaque, c_int, c_int) usize;
    extern "c" fn ZSTD_decompressStream(?*anyopaque, *Buffer, *Buffer) usize;
    extern "c" fn ZSTD_isError(usize) c_uint;
    extern "c" fn ZSTD_getErrorName(usize) [*:0]const u8;

    const Lzma = extern struct {
        next_in: ?[*]const u8 = null,
        avail_in: usize = 0,
        total_in: u64 = 0,
        next_out: ?[*]u8 = null,
        avail_out: usize = 0,
        total_out: u64 = 0,
        allocator: ?*const anyopaque = null,
        internal: ?*anyopaque = null,
        reserved_ptr: [4]?*anyopaque = @splat(null),
        seek_pos: u64 = 0,
        reserved_int2: u64 = 0,
        reserved_int3: usize = 0,
        reserved_int4: usize = 0,
        reserved_enum1: c_int = 0,
        reserved_enum2: c_int = 0,
    };
    extern "c" fn lzma_version_string() [*:0]const u8;
    extern "c" fn lzma_stream_decoder(*Lzma, u64, u32) c_int;
    extern "c" fn lzma_code(*Lzma, c_int) c_int;
    extern "c" fn lzma_end(*Lzma) void;
};

const out_max = 1 << 21;
const window_log = 21;

/// `why` is null for a whole file.
const Result = struct { out: []const u8, why: ?[]const u8, long: bool = false };

fn libzstd(d: ?*anyopaque, in: []const u8, out: []u8, verify: bool) Result {
    _ = c.ZSTD_DCtx_reset(d, 3);
    _ = c.ZSTD_DCtx_setParameter(d, 100, window_log);
    // ZSTD_d_forceIgnoreChecksum
    if (c.ZSTD_isError(c.ZSTD_DCtx_setParameter(d, 1002, @intFromBool(!verify))) != 0) @panic("parameter");
    var i: c.Buffer = .{ .ptr = @constCast(in.ptr), .size = in.len };
    var o: c.Buffer = .{ .ptr = out.ptr, .size = out.len };
    var last: usize = 0;
    while (true) {
        const before = .{ i.pos, o.pos };
        last = c.ZSTD_decompressStream(d, &o, &i);
        if (c.ZSTD_isError(last) != 0) return .{ .out = out[0..o.pos], .why = std.mem.span(c.ZSTD_getErrorName(last)) };
        if (o.pos == o.size) return .{ .out = out, .why = null, .long = true };
        if (i.pos == i.size and (last == 0 or std.meta.eql(before, .{ i.pos, o.pos }))) break;
    }
    return .{ .out = out[0..o.pos], .why = if (last == 0) null else "cut" };
}

fn liblzma(in: []const u8, out: []u8, verify: bool) Result {
    var s: c.Lzma = .{ .next_in = in.ptr, .avail_in = in.len, .next_out = out.ptr, .avail_out = out.len };
    // LZMA_CONCATENATED, LZMA_IGNORE_CHECK
    if (c.lzma_stream_decoder(&s, 1 << 30, if (verify) 0x08 else 0x18) != 0) @panic("lzma_stream_decoder");
    defer c.lzma_end(&s);
    while (true) {
        const r = c.lzma_code(&s, 3);
        const n = out.len - s.avail_out;
        if (r == 1) return .{ .out = out[0..n], .why = null };
        if (s.avail_out == 0) return .{ .out = out, .why = null, .long = true };
        if (r != 0) return .{ .out = out[0..n], .why = switch (r) {
            6 => "memory limit",
            7 => "format",
            8 => "options",
            9 => "data",
            10 => "cut",
            else => "other",
        } };
    }
}

fn ours(d: anytype, r: std.Random, in: []const u8, out: []u8) Result {
    const pieces = r.boolean();
    var from: usize = 0;
    var n: usize = 0;
    while (true) {
        const k = if (pieces) @min(in.len - from, r.uintAtMost(usize, 2000)) else in.len - from;
        const room = if (pieces) @min(out.len - n, r.uintAtMost(usize, 9000)) else out.len - n;
        const s = d.decode(in[from..][0..k], out[n..][0..room]) catch |e| return .{ .out = out[0..n], .why = @errorName(e) };
        from += s.in;
        n += s.out;
        if (n == out.len) return .{ .out = out, .why = null, .long = true };
        if (from == in.len and k == 0 and s.out == 0 and room > 0 and !s.frame_end) break;
    }
    d.finish() catch |e| return .{ .out = out[0..n], .why = @errorName(e) };
    return .{ .out = out[0..n], .why = null };
}

fn seal(b: []u8) void {
    std.mem.writeInt(u32, b[b.len - 4 ..][0..4], std.hash.Crc32.hash(b[0 .. b.len - 4]), .little);
}

fn mutate(r: std.Random, gpa: Allocator, b: *std.ArrayList(u8), other: []const u8, xz: bool) !void {
    const some = [_]u8{ 0, 1, 2, 0x7f, 0x80, 0xfe, 0xff };
    // One place mostly, as the first error hides the rest.
    const times = @as(usize, 1) << (if (r.boolean()) 0 else r.uintAtMost(u3, 4));
    for (0..times) |_| {
        if (b.items.len == 0) return;
        const at = r.uintLessThan(usize, if (r.boolean()) @min(b.items.len, 80) else b.items.len);
        switch (r.uintLessThan(u8, 9)) {
            0, 1, 2 => b.items[at] ^= @as(u8, 1) << r.int(u3),
            3 => b.items[at] = r.int(u8),
            4 => b.items[at] = some[r.uintLessThan(usize, some.len)],
            5 => b.items[at] +%= if (r.boolean()) 1 else 255,
            6 => b.replaceRangeAssumeCapacity(at, @min(b.items.len - at, r.uintAtMost(usize, 20)), &.{}),
            7 => if (r.uintLessThan(u8, 6) == 0) {
                b.items.len = at;
            },
            else => {
                const n = @min(other.len, r.uintAtMost(usize, 60));
                const o = r.uintAtMost(usize, other.len - n);
                if (r.boolean()) try b.insertSlice(gpa, at, other[o..][0..n]) else @memcpy(b.items[at..][0..@min(n, b.items.len - at)], other[o..][0..@min(n, b.items.len - at)]);
            },
        }
    }
    if (xz and b.items.len > 24 and r.uintLessThan(u8, 5) > 0) {
        seal(b.items[0..12][6..]);
        const n = (@as(usize, b.items[12]) + 1) * 4;
        if (n > 4 and b.items.len >= 12 + n) seal(b.items[12..][0..n]);
        // The footer, and the index if it says where that is.
        const f = b.items[b.items.len - 12 ..];
        const size = (@as(u64, std.mem.readInt(u32, f[4..8], .little)) + 1) * 4;
        if (size >= 8 and size + 24 <= b.items.len) seal(b.items[b.items.len - 12 - @as(usize, @intCast(size)) ..][0..@intCast(size)]);
        std.mem.writeInt(u32, f[0..4], std.hash.Crc32.hash(f[4..10]), .little);
    }
}

const State = struct {
    gpa: Allocator,
    dctx: ?*anyopaque,
    a: []u8,
    b: []u8,
    zst: zstd.Decoder,
    xz: zstd.Xz,
    tally: std.StringHashMapUnmanaged(struct { n: u64, first: u64 }) = .empty,
    both: u64 = 0,
    neither: u64 = 0,
    long: u64 = 0,

    fn note(s: *State, what: []const u8, number: u64) !void {
        const g = try s.tally.getOrPut(s.gpa, what);
        if (!g.found_existing) g.value_ptr.* = .{ .n = 0, .first = number };
        g.value_ptr.n += 1;
    }

    fn init(gpa: Allocator) !State {
        return .{
            .gpa = gpa,
            .dctx = c.ZSTD_createDCtx(),
            .a = try gpa.alloc(u8, out_max),
            .b = try gpa.alloc(u8, out_max),
            .zst = try .init(gpa, .{ .window_max = 1 << window_log }),
            .xz = try .init(gpa, .{ .memory_max = 1 << 30 }),
        };
    }
};

fn case(s: *State, seed: u64, number: u64, names: []const []const u8, files: []const []const u8, tell: bool) !void {
    var prng: std.Random.DefaultPrng = .init(seed ^ number *% 0x9e3779b97f4a7c15);
    const r = prng.random();
    const which = r.uintLessThan(usize, files.len);
    const xz = std.mem.endsWith(u8, names[which], ".xz");
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(s.gpa);
    try b.appendSlice(s.gpa, files[which]);
    var joined = false;
    if (r.uintLessThan(u8, 8) == 0) {
        joined = true;
        // Another file behind it.
        var o = r.uintLessThan(usize, files.len);
        while (std.mem.endsWith(u8, names[o], ".xz") != xz) o = (o + 1) % files.len;
        if (xz) try b.appendNTimes(s.gpa, 0, r.uintAtMost(usize, 9));
        try b.appendSlice(s.gpa, files[o]);
    }
    if (r.uintLessThan(u8, 50) > 0) try mutate(r, s.gpa, &b, files[r.uintLessThan(usize, files.len)], xz);
    // Nothing at all is no frame here, and one that was cut off for the partners.
    if (b.items.len == 0) return;
    const verify = r.uintLessThan(u8, 4) == 0;
    const x = if (xz) liblzma(b.items, s.a, verify) else libzstd(s.dctx, b.items, s.a, verify);
    const y = if (xz) y: {
        s.xz.reset();
        s.xz.options.checksum = if (verify) .verify else .ignore;
        break :y ours(&s.xz, r, b.items, s.b);
    } else y: {
        s.zst.reset();
        s.zst.options.checksum = if (verify) .verify else .ignore;
        break :y ours(&s.zst, r, b.items, s.b);
    };
    if (tell) std.debug.print("{s}, {d} bytes, checksum {}: partner {?s} {d}, here {?s} {d}\n", .{ names[which], b.items.len, verify, x.why, x.out.len, y.why, y.out.len });
    const n = @min(x.out.len, y.out.len);
    // At an error liblzma leaves bytes in the output that its filters did not see yet.
    const filtered = xz and (joined or b.items.len > 13 and b.items[13] & 3 != 0);
    if (tell) std.debug.print("filters: {}\n", .{filtered});
    if (!(filtered and x.why != null) and !std.mem.eql(u8, x.out[0..n], y.out[0..n])) return error.BytesDiffer;
    if (x.long or y.long) {
        s.long += 1;
        return;
    }
    if (y.why == null) {
        if (x.why) |w| {
            // The filter for RISC-V, which liblzma has since 5.6, and a dictionary larger than the
            // block, of which only the size of the block is needed here.
            for ([_][]const u8{ "options", "memory limit" }) |k| if (std.mem.eql(u8, w, k)) return s.note(if (k[0] == 'o') "taken here, liblzma: options" else "taken here, liblzma: memory limit", number);
            std.debug.print("only here: {s}, partner {s}\n", .{ names[which], w });
            return error.OnlyHere;
        }
        if (x.out.len != y.out.len) return error.LengthsDiffer;
        s.both += 1;
    } else if (x.why == null) {
        try s.note(try std.fmt.allocPrint(s.gpa, "taken by {s}, here: {s}", .{ if (xz) "liblzma" else "libzstd", y.why.? }), number);
    } else s.neither += 1;
}

const Shared = struct { io: std.Io, end: i96, seed: u64, next: std.atomic.Value(u64) = .init(0), names: []const []const u8, files: []const []const u8 };

fn work(q: *Shared, s: *State) void {
    while (std.Io.Timestamp.now(q.io, .awake).nanoseconds < q.end) for (0..20) |_| {
        const n = q.next.fetchAdd(1, .monotonic);
        case(s, q.seed, n, q.names, q.files, false) catch |e| std.debug.panic("--case {d} {d}: {t}", .{ q.seed, n, e });
    };
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 5) return error.Usage;
    const one = std.mem.eql(u8, args[1], "--case");
    const names = args[if (one) 4 else 3..];
    const files = try a.alloc([]const u8, names.len);
    for (files, names) |*f, n| f.* = try std.Io.Dir.cwd().readFileAlloc(init.io, n, a, .limited(1 << 26));
    if (one) {
        var s: State = try .init(gpa);
        return case(&s, try std.fmt.parseInt(u64, args[2], 10), try std.fmt.parseInt(u64, args[3], 10), names, files, true);
    }
    var q: Shared = .{ .io = init.io, .seed = try std.fmt.parseInt(u64, args[2], 10), .names = names, .files = files, .end = std.Io.Timestamp.now(init.io, .awake).nanoseconds + try std.fmt.parseInt(i96, args[1], 10) * std.time.ns_per_s };
    const threads = try a.alloc(std.Thread, std.Thread.getCpuCount() catch 1);
    const states = try a.alloc(State, threads.len);
    for (states) |*s| s.* = try .init(gpa);
    for (threads, states) |*t, *s| t.* = try std.Thread.spawn(.{}, work, .{ &q, s });
    for (threads) |t| t.join();
    var both: u64 = 0;
    var neither: u64 = 0;
    var long: u64 = 0;
    for (states) |s| {
        both += s.both;
        neither += s.neither;
        long += s.long;
    }
    std.debug.print("zstd {s}, xz {s}; {d} files: {d} taken by both, {d} by neither, {d} longer than looked at\n", .{ c.ZSTD_versionString(), c.lzma_version_string(), files.len, both, neither, long });
    for (states[1..]) |s| {
        var it = s.tally.iterator();
        while (it.next()) |e| {
            const g = try states[0].tally.getOrPut(gpa, e.key_ptr.*);
            if (!g.found_existing) g.value_ptr.* = e.value_ptr.* else g.value_ptr.n += e.value_ptr.n;
        }
    }
    var it = states[0].tally.iterator();
    while (it.next()) |e| std.debug.print("  {d} {s}, such as --case {d} {d}\n", .{ e.value_ptr.n, e.key_ptr.*, q.seed, e.value_ptr.first });
}
