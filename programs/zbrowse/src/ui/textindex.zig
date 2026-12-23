//! The text of a laid-out page as one string, for finding and copying, with the way back to
//! the pieces on screen.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zbrowse_core");
const list = core.list;
const render = core.render;
const unicode = core.unicode;
const Color = core.values.Color;

/// A place in the page's text: a display item and a byte in it.
pub const Place = struct {
    item: u32,
    at: u32,

    pub fn before(a: Place, b: Place) bool {
        return if (a.item != b.item) a.item < b.item else a.at < b.at;
    }
};

pub const Index = struct {
    text: std.ArrayList(u8) = .empty,
    /// Lower case, byte for byte in step with `text`.
    lower: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,

    const Piece = struct { item: u32, start: u32, len: u32 };

    pub fn deinit(x: *Index, gpa: Allocator) void {
        x.text.deinit(gpa);
        x.lower.deinit(gpa);
        x.pieces.deinit(gpa);
    }

    pub fn build(gpa: Allocator, l: *const list.List) !Index {
        var x: Index = .{};
        errdefer x.deinit(gpa);
        for (l.items, 0..) |*i, n| {
            if (i.kind != .text or i.kind.text.generated) continue;
            const t = &i.kind.text;
            try x.pieces.append(gpa, .{ .item = @intCast(n), .start = @intCast(x.text.items.len), .len = @intCast(t.s.len) });
            try x.text.appendSlice(gpa, t.s);
            if (t.ends_block or t.ends_line) try x.text.append(gpa, '\n') else if (t.space_after) try x.text.append(gpa, ' ');
        }
        try x.lower.ensureTotalCapacity(gpa, x.text.items.len);
        var i: usize = 0;
        const s = x.text.items;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(s.len, i + n);
            var b: [4]u8 = undefined;
            const low = lowerInto(s[i..end], &b);
            x.lower.appendSliceAssumeCapacity(low);
            i = end;
        }
        return x;
    }

    fn lowerInto(s: []const u8, b: *[4]u8) []const u8 {
        const cp = std.unicode.utf8Decode(s) catch return s;
        const n = std.unicode.utf8Encode(unicode.toLower(cp), b) catch return s;
        // A letter whose lower case is longer or shorter stays, to keep the two in step.
        return if (n == s.len) b[0..n] else s;
    }

    /// Byte ranges in `text` that match `query`, without regard to case. At most 5000.
    pub fn find(x: *const Index, gpa: Allocator, query: []const u8) ![][2]u32 {
        var out: std.ArrayList([2]u32) = .empty;
        errdefer out.deinit(gpa);
        const q = try gpa.alloc(u8, query.len);
        defer gpa.free(q);
        var i: usize = 0;
        while (i < query.len) {
            const n = std.unicode.utf8ByteSequenceLength(query[i]) catch 1;
            const end = @min(query.len, i + n);
            var b: [4]u8 = undefined;
            @memcpy(q[i..end], lowerInto(query[i..end], &b));
            i = end;
        }
        if (q.len > 0) {
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, x.lower.items, at, q)) |k| {
                try out.append(gpa, .{ @intCast(k), @intCast(k + q.len) });
                if (out.items.len >= 5000) break;
                at = k + q.len;
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Where a byte of `text` is on screen.
    pub fn place(x: *const Index, at: u32) ?Place {
        const p = x.pieceAt(at) orelse return null;
        const q = x.pieces.items[p];
        return .{ .item = q.item, .at = @min(at -| q.start, q.len) };
    }

    fn pieceAt(x: *const Index, at: u32) ?usize {
        if (x.pieces.items.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = x.pieces.items.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (x.pieces.items[mid].start <= at) lo = mid else hi = mid;
        }
        return lo;
    }

    /// The byte of `text` for a place on screen.
    pub fn offset(x: *const Index, p: Place) ?u32 {
        var lo: usize = 0;
        var hi: usize = x.pieces.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (x.pieces.items[mid].item < p.item) lo = mid + 1 else hi = mid;
        }
        if (lo == x.pieces.items.len) return null;
        const q = x.pieces.items[lo];
        return if (q.item == p.item) q.start + @min(p.at, q.len) else q.start;
    }

    /// Append the marks that show the range `r` of `text`.
    pub fn marks(x: *const Index, gpa: Allocator, r: [2]u32, color: Color, out: *std.ArrayList(render.Mark)) !void {
        var i = x.pieceAt(r[0]) orelse return;
        while (i < x.pieces.items.len) : (i += 1) {
            const p = x.pieces.items[i];
            if (p.start >= r[1]) break;
            const a = @max(r[0], p.start) - p.start;
            const b = @min(r[1], p.start + p.len) -| p.start;
            if (a < b) try out.append(gpa, .{ .item = p.item, .start = a, .end = b, .color = color });
        }
    }

    /// The word around byte `at`.
    pub fn word(x: *const Index, at: u32) [2]u32 {
        const s = x.text.items;
        const in = struct {
            fn f(c: u8) bool {
                return std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '_' or c == '\'';
            }
        }.f;
        var a: usize = @min(at, s.len);
        var b = a;
        while (a > 0 and in(s[a - 1])) a -= 1;
        while (b < s.len and in(s[b])) b += 1;
        if (a == b and b < s.len) b += std.unicode.utf8ByteSequenceLength(s[b]) catch 1;
        return .{ @intCast(a), @intCast(@min(b, s.len)) };
    }

    /// The paragraph around byte `at`.
    pub fn paragraph(x: *const Index, at: u32) [2]u32 {
        const s = x.text.items;
        const k = @min(at, s.len);
        const a = if (std.mem.lastIndexOfScalar(u8, s[0..k], '\n')) |i| i + 1 else 0;
        const b = std.mem.indexOfScalarPos(u8, s, k, '\n') orelse s.len;
        return .{ @intCast(a), @intCast(b) };
    }
};
