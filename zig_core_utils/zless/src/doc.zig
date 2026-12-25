//! A text of any size, read a piece at a time: where its lines begin, before and after
//! any place. Holds a fixed number of blocks and one line in memory.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, ReadFailed, Interrupted };

/// Where the bytes come from.
pub const Source = struct {
    ctx: *anyopaque,
    /// Fill `buf` from `offset`. Fewer than `need` bytes mean that the text ends there; a
    /// slow pipe may give any number from `need` on, and is waited for until then. Gives
    /// up with Interrupted when the user asks for that.
    read: *const fn (ctx: *anyopaque, offset: u64, buf: []u8, need: usize) Error!usize,
    /// The whole length if it is known without reading further.
    size: *const fn (ctx: *anyopaque) ?u64,

    pub fn length(s: Source) ?u64 {
        return s.size(s.ctx);
    }
};

const block_size = 16384;
const block_count = 64;

/// A stretch without a newline this long is taken as several lines, so that no single
/// line can take all memory or time. Every offset has one line, however it is reached: a
/// multiple of this begins a line if there is no newline in as many bytes before it.
pub const longest = 1 << 20;

pub const Doc = struct {
    a: Allocator,
    src: Source,
    blocks: [block_count]Block = @splat(.{}),
    clock: u64 = 0,
    /// Runs of empty lines count as one.
    squeeze: bool = false,
    /// Offsets with the number of newlines before them, one for each step passed.
    counted: std.ArrayListUnmanaged(Mark) = .empty,

    const Block = struct { index: u64 = std.math.maxInt(u64), used: u64 = 0, len: usize = 0, bytes: []u8 = &.{}, final: bool = false };
    const Mark = struct { offset: u64, lines: u64 };
    const step = 1 << 20;

    pub fn init(a: Allocator, src: Source) Doc {
        return .{ .a = a, .src = src };
    }

    pub fn deinit(d: *Doc) void {
        for (d.blocks) |b| d.a.free(b.bytes);
        d.counted.deinit(d.a);
        d.* = undefined;
    }

    /// Forget what may have changed in a file that grew or was written anew.
    pub fn refresh(d: *Doc, all: bool) void {
        for (&d.blocks) |*b| if (all or b.len < block_size) {
            b.index = std.math.maxInt(u64);
        };
        if (all) d.counted.clearRetainingCapacity();
    }

    /// At least `need` bytes of a block, unless the text ends before.
    fn block(d: *Doc, index: u64, need: usize) Error![]const u8 {
        d.clock += 1;
        var oldest: *Block = &d.blocks[0];
        for (&d.blocks) |*b| {
            if (b.index == index) {
                b.used = d.clock;
                if (b.len >= need or b.final) return b.bytes[0..b.len];
                oldest = b;
                break;
            }
            if (b.used < oldest.used) oldest = b;
        }
        if (oldest.bytes.len == 0) oldest.bytes = try d.a.alloc(u8, block_size);
        oldest.index = std.math.maxInt(u64);
        oldest.len = try d.src.read(d.src.ctx, index * block_size, oldest.bytes, need);
        oldest.used = d.clock;
        oldest.index = index;
        oldest.final = oldest.len == block_size or oldest.len < need or d.src.length() != null;
        return oldest.bytes[0..oldest.len];
    }

    /// Some bytes from `offset` on, up to the end of a block. Empty at the end.
    pub fn bytesAt(d: *Doc, offset: u64) Error![]const u8 {
        const b = try d.block(offset / block_size, @as(usize, @intCast(offset % block_size)) + 1);
        return b[@min(b.len, offset % block_size)..];
    }

    pub fn atEnd(d: *Doc, offset: u64) Error!bool {
        return (try d.bytesAt(offset)).len == 0;
    }

    /// The newline before `offset`, not before `floor`.
    fn newlineBefore(d: *Doc, offset: u64, floor: u64) Error!?u64 {
        var to = offset;
        while (to > floor) {
            const index = (to - 1) / block_size;
            const from = @max(index * block_size, floor);
            const b = try d.block(index, @intCast(to - index * block_size));
            const s = b[@min(b.len, from - index * block_size)..@min(b.len, to - index * block_size)];
            if (std.mem.lastIndexOfScalar(u8, s, '\n')) |i| return from + i;
            to = from;
        }
        return null;
    }

    /// The beginning of the line that holds the byte at `offset`.
    pub fn lineStart(d: *Doc, offset: u64) Error!u64 {
        const edge = offset / longest * longest;
        if (try d.newlineBefore(offset, edge)) |i| return i + 1;
        if (edge == 0) return 0;
        return if (try d.newlineBefore(edge, edge - longest)) |i| i + 1 else edge;
    }

    pub const End = struct {
        /// Without the newline.
        text: u64,
        /// Where the next line begins; the end of the text if there is none.
        next: u64,
    };

    pub fn lineEnd(d: *Doc, start: u64) Error!End {
        // The first multiple with no newline in the stretch before it.
        const edge = std.mem.alignForward(u64, start + longest, longest);
        var at = start;
        while (at < edge) {
            const s = try d.bytesAt(at);
            if (s.len == 0) break;
            const t = s[0..@intCast(@min(s.len, edge - at))];
            if (std.mem.indexOfScalar(u8, t, '\n')) |i| return .{ .text = at + i, .next = at + i + 1 };
            at += t.len;
        }
        return .{ .text = at, .next = at };
    }

    fn isEmpty(d: *Doc, start: u64) Error!bool {
        const s = try d.bytesAt(start);
        if (s.len == 0) return false;
        if (s[0] == '\n') return true;
        return s[0] == '\r' and std.mem.startsWith(u8, if (s.len > 1) s[1..] else try d.bytesAt(start + 1), "\n");
    }

    /// The line after the one at `start`, or null if that is the last.
    pub fn next(d: *Doc, start: u64) Error!?u64 {
        var at = (try d.lineEnd(start)).next;
        if (d.squeeze and at > start and try d.isEmpty(start)) {
            while (try d.isEmpty(at)) at = (try d.lineEnd(at)).next;
        }
        return if (try d.atEnd(at)) null else at;
    }

    /// The line before the one at `start`, or null if that is the first.
    pub fn previous(d: *Doc, start: u64) Error!?u64 {
        if (start == 0) return null;
        var at = try d.lineStart(start - 1);
        if (d.squeeze and try d.isEmpty(at)) {
            while (at > 0) {
                const p = try d.lineStart(at - 1);
                if (!try d.isEmpty(p)) break;
                at = p;
            }
        }
        return at;
    }

    /// The beginning of the last line. Reads a pipe to its end.
    pub fn lastLine(d: *Doc) Error!u64 {
        const n = try d.length();
        return if (n == 0) 0 else (try d.previous(n)).?;
    }

    /// The length, found by reading if need be.
    pub fn length(d: *Doc) Error!u64 {
        var i: u64 = 0;
        for (d.blocks) |b| if (b.index != std.math.maxInt(u64)) {
            i = @max(i, b.index);
        };
        while (true) {
            if (d.src.length()) |n| return n;
            const b = try d.block(i, block_size);
            if (b.len < block_size) return i * block_size + b.len;
            i += 1;
        }
    }

    /// How many newlines there are before `offset`.
    pub fn linesBefore(d: *Doc, offset: u64) Error!u64 {
        var m = d.nearest(offset);
        while (m.offset < offset) {
            const s = try d.bytesAt(m.offset);
            if (s.len == 0) break;
            const t = s[0..@intCast(@min(s.len, offset - m.offset))];
            m.lines += std.mem.countScalar(u8, t, '\n');
            m.offset += t.len;
            try d.remember(m);
        }
        return m.lines;
    }

    /// The beginning of line `n`, counted from 1; null if there are fewer.
    pub fn lineNumbered(d: *Doc, n: u64) Error!?u64 {
        const want = n -| 1;
        var m: Mark = .{ .offset = 0, .lines = 0 };
        for (d.counted.items) |x| {
            if (x.lines > want) break;
            m = x;
        }
        // A mark can stand within the line that is wanted.
        if (m.lines == want) return if (m.offset == 0) (if (try d.atEnd(0)) null else 0) else try d.lineBegin(m.offset);
        while (true) {
            const s = try d.bytesAt(m.offset);
            if (s.len == 0) return null;
            const here = std.mem.countScalar(u8, s, '\n');
            if (m.lines + here >= want) {
                var i: usize = 0;
                while (m.lines < want) : (m.lines += 1) i = std.mem.indexOfScalarPos(u8, s, i, '\n').? + 1;
                const at = m.offset + i;
                return if (try d.atEnd(at)) null else at;
            }
            m.lines += here;
            m.offset += s.len;
            try d.remember(m);
        }
    }

    /// The byte after the last newline before `offset`, however far that is.
    fn lineBegin(d: *Doc, offset: u64) Error!u64 {
        return if (try d.newlineBefore(offset, 0)) |i| i + 1 else 0;
    }

    fn nearest(d: *const Doc, offset: u64) Mark {
        var m: Mark = .{ .offset = 0, .lines = 0 };
        for (d.counted.items) |x| {
            if (x.offset > offset) break;
            m = x;
        }
        return m;
    }

    fn remember(d: *Doc, m: Mark) Error!void {
        const last: u64 = if (d.counted.getLastOrNull()) |x| x.offset else 0;
        if (m.offset >= last + step) try d.counted.append(d.a, m);
    }
};
