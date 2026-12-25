//! Text to terms: UAX #29 words that hold a letter or a number, each one normalised with
//! NFKC_Casefold. No dictionary: Han and kana outside Katakana are one term per character, and
//! so is Thai.
const std = @import("std");
const shape = @import("zig_shape");
const unicode = @import("unicode.zig");

/// Longer terms keep their first bytes, cut between code points.
pub const max_term = 128;

pub const Config = struct {
    /// Remove accents, so that "café" and "cafe" are one term.
    strip_marks: bool = false,
};

pub const Token = struct {
    /// Valid until the next call. Never empty, never holds a zero byte.
    term: []const u8,
    /// Which word of the text this is.
    position: u32,
    /// Where it stands in the text.
    start: usize,
    end: usize,
};

pub const Analyzer = struct {
    gpa: std.mem.Allocator,
    config: Config,
    text: []const u8 = "",
    /// Where the next line starts.
    at: usize = 0,
    line: std.ArrayList(u32) = .empty,
    words: shape.segment.Words = .{ .text = &.{} },
    cp: usize = 0,
    byte: usize = 0,
    position: u32 = 0,
    term: [max_term]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, config: Config) Analyzer {
        return .{ .gpa = gpa, .config = config };
    }

    pub fn deinit(a: *Analyzer) void {
        a.line.deinit(a.gpa);
    }

    pub fn start(a: *Analyzer, text: []const u8) void {
        a.text = text;
        a.at = 0;
        a.byte = 0;
        a.cp = 0;
        a.position = 0;
        a.words = .{ .text = &.{} };
    }

    /// There is always a word boundary on both sides of a line feed (WB3a, WB3b), except after
    /// a carriage return, and neither is part of a word: so lines can be cut one at a time.
    fn nextLine(a: *Analyzer) !bool {
        if (a.at >= a.text.len) return false;
        const rest = a.text[a.at..];
        const n = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        a.line.clearRetainingCapacity();
        try a.line.ensureTotalCapacity(a.gpa, n);
        var i: usize = 0;
        while (i < n) {
            const d = unicode.decode(rest[0..n], i);
            // zig-lens-ignore: ASSUME-CAPACITY each character takes a byte of the n at least
            a.line.appendAssumeCapacity(d.cp);
            i += d.len;
        }
        a.byte = a.at;
        a.cp = 0;
        a.words = .{ .text = a.line.items };
        a.at += n;
        return true;
    }

    pub fn next(a: *Analyzer) error{OutOfMemory}!?Token {
        while (true) {
            const end = a.words.next() orelse {
                if (!try a.nextLine()) return null;
                continue;
            };
            const cps = a.line.items[a.cp..end];
            const from = a.byte;
            a.cp = end;
            var word = false;
            for (cps) |c| {
                if (c == 0xFFFD) {
                    a.byte += unicode.decode(a.text, a.byte).len;
                } else a.byte += unicode.encodedLen(c);
                word = word or unicode.isWordChar(c);
            }
            if (!word) continue;
            const term = a.normalise(cps);
            if (term.len == 0) continue;
            defer a.position += 1;
            return .{ .term = term, .position = a.position, .start = from, .end = a.byte };
        }
    }

    fn normalise(a: *Analyzer, cps: []const u32) []const u8 {
        ascii: {
            if (cps.len > max_term) break :ascii;
            for (cps, a.term[0..cps.len]) |c, *o| {
                if (c >= 0x80) break :ascii;
                o.* = std.ascii.toLower(@intCast(c));
            }
            return a.term[0..cps.len];
        }
        var plain: unicode.Work = .{};
        for (cps) |c| if (!plain.add(c)) break;
        var w: unicode.Work = .{};
        w.foldFrom(&plain);
        if (a.config.strip_marks) w.stripMarks();
        var n: usize = 0;
        for (w.compose()) |c| {
            const len = unicode.encodedLen(c);
            if (c == 0 or n + len > max_term) break;
            n += unicode.encode(c, a.term[n..]);
        }
        return a.term[0..n];
    }
};
