//! Making a patch. Both files are in memory, with four bytes more for each of the old one.

const std = @import("std");
const zstd = @import("zstd");
const differences = @import("differences.zig");
const format = @import("format.zig");
const match = @import("match.zig");
const suffix = @import("suffix.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Of the compression, 1 to 22.
    level: i32 = 19,
    /// The logarithm of the window, 10 to 23. The applier needs as much memory.
    window_log: u5 = format.window_log_max,
};

pub const Error = error{
    OutOfMemory,
    /// The old file has 4 GiB or more.
    TooLarge,
    /// `window_log` is out of its range.
    WindowInvalid,
};

/// The patch that makes `new` out of `old`.
pub fn diff(gpa: Allocator, old: []const u8, new: []const u8, options: Options) Error![]u8 {
    if (options.window_log < 10 or options.window_log > format.window_log_max) return error.WindowInvalid;
    var index: suffix.Index = try .init(gpa, old);
    defer index.deinit(gpa);

    var w: Writer = try .init(gpa, old, new, options);
    defer w.deinit();
    const header: format.Header = .{
        .source_size = old.len,
        .source_hash = format.hashOf(old),
        .result_size = new.len,
        .result_hash = format.hashOf(new),
    };
    try w.out.appendSlice(gpa, &header.write());
    var f: match.Finder = .{ .index = &index, .new = new };
    while (f.next()) |p| try w.add(p);
    try w.segment();
    try w.compress("", .end);
    return w.out.toOwnedSlice(gpa);
}

const Writer = struct {
    gpa: Allocator,
    old: []const u8,
    new: []const u8,
    encoder: zstd.Encoder,
    model: *differences.Model,
    coder: differences.Coder(.encode),
    out: std.ArrayList(u8) = .empty,
    /// Of the segment that is being collected.
    pieces: u32 = 0,
    columns: [3]std.ArrayList(u8) = @splat(.empty),
    extra: std.ArrayList(u8) = .empty,
    copied: bool = false,
    /// Where the last copy ended in the old file.
    at: usize = 0,

    /// Differences are coded so many at a time. No bit puts out more than four bytes; a
    /// difference has nine, and one more goes before every `quiet`.
    const chunk = 32 * differences.quiet;
    const room_min = 4 * (9 * chunk + 32) + 3 * format.number_max + 4;

    fn init(gpa: Allocator, old: []const u8, new: []const u8, o: Options) Error!Writer {
        const model = try differences.Model.create(gpa);
        errdefer model.destroy(gpa);
        const encoder = zstd.Encoder.init(gpa, .{ .level = o.level, .window_log = o.window_log, .checksum = false }) catch |e| return known(e);
        return .{ .gpa = gpa, .old = old, .new = new, .encoder = encoder, .model = model, .coder = .{ .gpa = gpa } };
    }

    fn deinit(w: *Writer) void {
        w.encoder.deinit();
        w.model.destroy(w.gpa);
        w.coder.out.deinit(w.gpa);
        w.out.deinit(w.gpa);
        w.extra.deinit(w.gpa);
        for (&w.columns) |*c| c.deinit(w.gpa);
    }

    /// What the segment can still take, less than which nothing is begun with.
    fn room(w: *const Writer) usize {
        var n = w.extra.items.len + w.coder.out.items.len;
        for (w.columns) |c| n += c.items.len;
        return if (w.pieces == format.pieces_max) 0 else (format.segment_max - n) -| room_min;
    }

    /// Parts of it if it does not fit one segment.
    fn add(w: *Writer, whole: match.Piece) Error!void {
        var p = whole;
        while (p.copy > 0 or p.extra > 0) {
            if (w.room() == 0) try w.segment();
            const copy = try w.copyPart(p);
            const extra = if (copy == p.copy) @min(p.extra, w.room()) else 0;
            // The copy may have used up the room, but it is a piece without extra bytes too.
            try w.extra.appendSlice(w.gpa, w.new[p.new + copy ..][0..extra]);
            const seek = if (copy == 0) 0 else @as(i64, @intCast(p.old)) - @as(i64, @intCast(w.at));
            if (copy > 0) w.at = p.old + copy;
            var b: [format.number_max]u8 = undefined;
            for (&w.columns, [3]u64{ copy, extra, format.fold(seek) }) |*c, v| try c.appendSlice(w.gpa, format.putNumber(&b, v));
            w.pieces += 1;
            p = .{ .old = p.old + copy, .new = p.new + copy + extra, .copy = p.copy - copy, .extra = p.extra - extra };
        }
    }

    /// Code the differences of `p` as far as there is room, and say how many.
    fn copyPart(w: *Writer, p: match.Piece) Error!usize {
        if (p.copy == 0) return 0;
        w.copied = true;
        w.model.piece(@truncate(@as(u64, p.old) -% p.new));
        var i: usize = 0;
        while (i < p.copy and w.room() > 0) {
            const n = @min(chunk, p.copy - i);
            var d: [chunk]u8 = undefined;
            var o: [chunk + 2 * differences.margin]u8 = undefined;
            differences.around(&o, w.old, p.old + i, n);
            for (d[0..n], w.new[p.new + i ..][0..n], o[differences.margin..][0..n]) |*x, a, b| x.* = a -% b;
            w.model.code(.encode, &w.coder, o[0 .. n + 2 * differences.margin], p.old + i, d[0..n]);
            if (w.coder.failed) return error.OutOfMemory;
            i += n;
        }
        return i;
    }

    fn segment(w: *Writer) Error!void {
        if (w.pieces == 0) return;
        if (w.copied) w.coder.end();
        if (w.coder.failed) return error.OutOfMemory;
        const head: format.Segment = .{
            .pieces = w.pieces,
            .controls = @intCast(w.columns[0].items.len + w.columns[1].items.len + w.columns[2].items.len),
            .extra = @intCast(w.extra.items.len),
            .differences = @intCast(w.coder.out.items.len),
        };
        std.debug.assert(head.len() <= format.segment_max);
        try w.compress(&head.write(), .run);
        for ([_]*std.ArrayList(u8){ &w.columns[0], &w.columns[1], &w.columns[2], &w.extra, &w.coder.out }) |c| {
            try w.compress(c.items, .run);
            c.clearRetainingCapacity();
        }
        w.pieces = 0;
        w.copied = false;
    }

    fn compress(w: *Writer, b: []const u8, mode: zstd.Encoder.Mode) Error!void {
        var from: usize = 0;
        while (true) {
            try w.out.ensureUnusedCapacity(w.gpa, 4096);
            const s = w.encoder.encode(b[from..], w.out.unusedCapacitySlice(), mode) catch |e| return known(e);
            from += s.in;
            w.out.items.len += s.out;
            if (s.done) return;
        }
    }

    fn known(e: zstd.Encoder.Error) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.WindowInvalid => error.WindowInvalid,
            // Only for a frame whose size was announced.
            error.SizeMismatch => unreachable,
        };
    }
};
