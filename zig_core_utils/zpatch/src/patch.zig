//! Reads patches and applies them to texts held in memory. No operating system, no
//! libc: the caller supplies memory and decides what the names in a patch may touch.
//!
//! A patch is untrusted input. Every count in it is checked against the lines that are
//! really there, nothing recurses, and the work spent on finding places is limited.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = @import("zdiff").Text;

pub const apply = @import("apply.zig");
pub const reject = @import("reject.zig");

pub const Format = enum { context, normal, unified };

pub const Op = enum { keep, delete, add };

pub const Line = struct {
    op: Op,
    /// With its newline, unless the patch says that there is none.
    text: []const u8,
};

pub const Hunk = struct {
    /// First line it replaces, counted from 1; for an empty range the line after which
    /// it adds, plus one.
    old: usize,
    old_count: usize,
    new: usize,
    new_count: usize,
    lines: []Line,
    /// What follows the marker that begins the hunk: a function name with the blank
    /// before it, if any.
    section: []const u8,
    /// Where in the patch it begins, counted from 1.
    at: usize,

    /// Unchanged lines before the first change and after the last.
    pub fn context(h: Hunk) [2]usize {
        var a: usize = 0;
        while (a < h.lines.len and h.lines[a].op == .keep) a += 1;
        var b: usize = 0;
        while (b < h.lines.len - a and h.lines[h.lines.len - 1 - b].op == .keep) b += 1;
        return .{ a, b };
    }

    /// The hunk that undoes this one.
    pub fn reversed(h: Hunk, a: Allocator) Allocator.Error!Hunk {
        const lines = try a.alloc(Line, h.lines.len);
        var i: usize = 0;
        while (i < lines.len) {
            if (h.lines[i].op == .keep) {
                lines[i] = h.lines[i];
                i += 1;
                continue;
            }
            // Within a group of changes the deleted lines come first.
            var end = i;
            while (end < lines.len and h.lines[end].op != .keep) end += 1;
            var k = i;
            for ([2]Op{ .add, .delete }) |op| for (h.lines[i..end]) |l| if (l.op == op) {
                lines[k] = .{ .op = if (op == .add) .delete else .add, .text = l.text };
                k += 1;
            };
            i = end;
        }
        return .{ .old = h.new, .old_count = h.new_count, .new = h.old, .new_count = h.old_count, .lines = lines, .section = h.section, .at = h.at };
    }
};

/// How sure the patch is that a file does not exist before or after.
pub const Absent = enum(u2) {
    no,
    /// The range of lines is empty: the file is empty or absent.
    maybe,
    /// /dev/null, a time at the epoch, or git's word for it.
    yes,
};

pub const Name = struct {
    /// Decoded, before any components are stripped.
    path: []const u8,
    /// Everything after the name: a tab and a time, usually.
    rest: []const u8 = "",
    /// Components that are missing compared with the names in a "---" line, as in
    /// git's "rename from".
    bare: bool = false,
};

pub const Side = enum(u1) {
    old,
    new,
    pub fn other(s: Side) Side {
        return if (s == .old) .new else .old;
    }
};

/// What a patch says about one file.
pub const File = struct {
    format: Format = .unified,
    /// From the lines with "---" and "+++", or "***" and "---".
    names: [2]?Name = .{ null, null },
    /// Whether such a line was there, even if it named /dev/null.
    headed: [2]bool = .{ false, false },
    index: ?Name = null,
    /// From "Prereq:", a word that the file must have.
    needs: ?[]const u8 = null,
    absent: [2]Absent = .{ .no, .no },
    git: ?Git = null,
    /// The line of the first hunk, or of the end of the header without one.
    at: usize = 0,
    /// The text between the last patch and the first hunk.
    lead: []const u8 = "",
    /// Blanks in front of every line, as in a quoted mail.
    indent: usize = 0,
    strip_cr: bool = false,

    pub const Git = struct {
        modes: [2]?u32 = .{ null, null },
        move: enum { none, copy, rename } = .none,
        binary: bool = false,
        /// Something in the header is a change by itself.
        meaning: bool = false,
    };
};

pub const Problem = struct {
    /// Counted from 1.
    line: usize,
    kind: Kind,
    text: []const u8 = "",

    pub const Kind = enum { malformed, mangled, unexpected_end, nul_in_name, ed_script, line_number };
};

pub const Error = error{ BadPatch, OutOfMemory };

/// Line numbers above this are refused: they fit no file and would overflow sums.
const max_number = 1 << 48;

pub const Parser = struct {
    a: Allocator,
    text: Text,
    /// The next line to read, counted from 0.
    next: usize = 0,
    file: File = .{},
    /// Hunks of this format are expected; null takes any.
    only: ?Format = null,
    /// Keep carriage returns at line ends.
    binary: bool = false,
    problem: Problem = undefined,

    pub fn init(a: Allocator, text: Text) Parser {
        return .{ .a = a, .text = text };
    }

    fn bad(p: *Parser, kind: Problem.Kind, i: usize) error{BadPatch} {
        p.problem = .{ .line = i + 1, .kind = kind, .text = if (i < p.text.count()) p.text.line(i) else "" };
        return error.BadPatch;
    }

    /// Line `i` without the indentation, or null at the end.
    fn line(p: *const Parser, i: usize) ?[]const u8 {
        if (i >= p.text.count()) return null;
        var s = p.text.line(i);
        var column: usize = 0;
        while (column < p.file.indent and s.len > 0) {
            switch (s[0]) {
                ' ' => column += 1,
                '\t' => column += 8 - column % 8,
                else => break,
            }
            s = s[1..];
        }
        return s;
    }

    fn starts(p: *const Parser, i: usize, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.line(i) orelse return false, prefix);
    }

    /// Find the next file the patch changes. Null at the end; text that is left over is
    /// then in `file.lead`.
    pub fn nextFile(p: *Parser) Error!?*const File {
        p.file = .{};
        const begin = p.next;
        var f: File = .{};
        var i = begin;
        // "--- " is the old name of a unified header but the new one of a context header.
        var dashes: ?Name = null;
        var have_dashes = false;
        var dashes_absent: Absent = .no;
        var git_names: [2]?Name = .{ null, null };
        const n = p.text.count();
        while (i < n) : (i += 1) {
            const raw = p.text.line(i);
            const s = std.mem.trimStart(u8, raw, " \t");
            const indent = columns(raw[0 .. raw.len - s.len]);
            if (std.mem.startsWith(u8, s, "diff --git ")) {
                if (f.git) |g| if (g.meaning) break;
                f = .{ .git = .{}, .indent = indent };
                dashes = null;
                have_dashes = false;
                git_names = try p.gitNames(s["diff --git ".len..], i);
                continue;
            }
            if (f.git != null and indent == f.indent and try p.gitHeader(&f, s, i)) continue;
            if (std.mem.startsWith(u8, s, "--- ")) {
                dashes_absent = .no;
                dashes = try p.name(s[4..], i, &dashes_absent);
                have_dashes = true;
                f.strip_cr = hasCr(s);
                f.indent = indent;
                if (f.headed[0] and f.format == .context) {
                    f.names[1] = dashes;
                    f.headed[1] = true;
                    f.absent[1] = dashes_absent;
                }
                continue;
            }
            if (std.mem.startsWith(u8, s, "+++ ")) {
                if (have_dashes) {
                    f.names[0] = dashes;
                    f.headed[0] = true;
                    if (f.absent[0] != .yes) f.absent[0] = dashes_absent;
                }
                var absent: Absent = .no;
                f.names[1] = try p.name(s[4..], i, &absent);
                f.headed[1] = true;
                if (f.absent[1] != .yes) f.absent[1] = absent;
                f.format = .unified;
                f.strip_cr = hasCr(s);
                f.indent = indent;
                continue;
            }
            if (std.mem.startsWith(u8, s, "*** ") and !isRange(s, "*** ", " ****")) {
                var absent: Absent = .no;
                f.names = .{ try p.name(s[4..], i, &absent), null };
                f.headed = .{ true, false };
                f.absent = .{ absent, .no };
                f.format = .context;
                f.strip_cr = hasCr(s);
                f.indent = indent;
                continue;
            }
            if (std.mem.startsWith(u8, s, "Index:")) {
                var absent: Absent = .no;
                f.index = try p.name(std.mem.trimStart(u8, s[6..], " \t"), i, &absent);
                f.strip_cr = hasCr(s);
                continue;
            }
            if (std.mem.startsWith(u8, s, "Prereq:")) {
                var it = std.mem.tokenizeAny(u8, s[7..], " \t\r\n\x0b\x0c");
                f.needs = it.next();
                continue;
            }
            const format: Format = if (p.wants(.unified) and std.mem.startsWith(u8, s, "@@ -"))
                .unified
            else if (p.wants(.context) and std.mem.startsWith(u8, s, "********") and i + 1 < n and
                std.mem.startsWith(u8, std.mem.trimStart(u8, p.text.line(i + 1), " \t"), "*** "))
                .context
            else if (p.wants(.normal) and normalCommand(s) != null and i + 1 < n and normalBody(std.mem.trimStart(u8, p.text.line(i + 1), " \t")))
                .normal
            else
                continue;
            if (format != .unified) {
                const t = p.text.line(i + 1);
                if (columns(t[0 .. t.len - std.mem.trimStart(u8, t, " \t").len]) != indent) continue;
            }
            f.format = format;
            f.indent = indent;
            if (format == .normal) {
                f.strip_cr = hasCr(s);
                f.headed = .{ false, false };
            } else if (format == .unified) {
                const h = unifiedHeader(s) orelse return p.bad(.malformed, i);
                for (0..2) |k| rangeSays(&f.absent[k], h.counts[k] == 0 and h.first[k] == 0);
            } else {
                rangeSays(&f.absent[0], firstIsZero(std.mem.trimStart(u8, p.text.line(i + 1), " \t")));
                // The new range is only known once the old half has been read.
                var j = i + 2;
                while (j < n) : (j += 1) {
                    const t = std.mem.trimStart(u8, p.text.line(j), " \t");
                    if (isRange(t, "--- ", " ----")) {
                        rangeSays(&f.absent[1], firstIsZero(t));
                        break;
                    }
                    if (std.mem.startsWith(u8, t, "********")) break;
                }
            }
            break;
        }
        if (f.git) |g| {
            for (&f.names, f.headed, git_names) |*x, headed, y| {
                if (x.* == null and !headed) x.* = y;
            }
            if (i == n and !g.meaning) {
                p.next = n;
                p.file.lead = p.text.bytes[p.text.starts[begin]..];
                return null;
            }
        } else if (i == n) {
            p.next = n;
            p.file.lead = p.text.bytes[p.text.starts[begin]..];
            return null;
        }
        f.at = i + 1;
        f.lead = p.text.bytes[p.text.starts[begin]..p.text.starts[i]];
        if (p.binary) f.strip_cr = false;
        p.file = f;
        p.next = i;
        return &p.file;
    }

    /// A time at the epoch only means that there is no file if there are no lines either.
    fn rangeSays(x: *Absent, empty: bool) void {
        x.* = if (!empty) .no else if (x.* == .no) .maybe else x.*;
    }

    fn wants(p: *const Parser, f: Format) bool {
        return p.only == null or p.only.? == f;
    }

    /// The next hunk of the current file, or null.
    pub fn nextHunk(p: *Parser) Error!?Hunk {
        if (p.file.git) |g| if (g.binary) return null;
        return switch (p.file.format) {
            .unified => p.unifiedHunk(),
            .context => p.contextHunk(),
            .normal => p.normalHunk(),
        };
    }

    /// The text of a line of a hunk, `skip` bytes in, joined with a following remark
    /// that there is no newline.
    fn body(p: *Parser, i: usize, skip: usize) Allocator.Error![]const u8 {
        const s = p.line(i).?;
        var t = s[@min(skip, s.len)..];
        if (p.file.strip_cr and std.mem.endsWith(u8, t, "\r\n")) {
            const c = try p.a.dupe(u8, t[0 .. t.len - 1]);
            c[c.len - 1] = '\n';
            t = c;
        }
        // A patch that was cut off within a line does not mean that there is no newline.
        if (!std.mem.endsWith(u8, t, "\n")) t = try std.mem.concat(p.a, u8, &.{ t, "\n" });
        if (p.starts(i + 1, "\\ ")) t = std.mem.cutSuffix(u8, t, "\n") orelse t;
        return t;
    }

    fn unifiedHunk(p: *Parser) Error!?Hunk {
        const at = p.next;
        const s = p.line(at) orelse return null;
        if (!std.mem.startsWith(u8, s, "@@ -")) return null;
        const h = unifiedHeader(s) orelse return p.bad(.malformed, at);
        var lines: std.ArrayListUnmanaged(Line) = .empty;
        var left = h.counts;
        var i = at + 1;
        while (left[0] > 0 or left[1] > 0) {
            const l = p.line(i) orelse {
                // Empty lines at the end get lost in the mail.
                if (left[0] != left[1] or left[0] > 2 or p.text.unfinished()) return p.bad(.unexpected_end, i -| 1);
                try lines.append(p.a, .{ .op = .keep, .text = "\n" });
                left[0] -= 1;
                left[1] -= 1;
                continue;
            };
            if (l.len == 0) return p.bad(.malformed, i);
            const op: Op = switch (l[0]) {
                '-' => .delete,
                '+' => .add,
                // Some programs remove blanks at line ends, also the marker.
                ' ', '\t', '\n' => .keep,
                '\r' => if (std.mem.eql(u8, l, "\r\n")) .keep else return p.bad(.malformed, i),
                '=' => .keep,
                else => return p.bad(.malformed, i),
            };
            if (op != .add) {
                if (left[0] == 0) return p.bad(.malformed, i);
                left[0] -= 1;
            }
            if (op != .delete) {
                if (left[1] == 0) return p.bad(.malformed, i);
                left[1] -= 1;
            }
            const marked = l[0] == ' ' or op != .keep or l[0] == '=';
            try lines.append(p.a, .{ .op = op, .text = try p.body(i, @intFromBool(marked)) });
            i += 1;
            if (p.starts(i, "\\ ")) i += 1;
        }
        try p.changesSomething(lines.items, i -| 1);
        p.next = i;
        return .{
            .old = h.first[0] + @intFromBool(h.counts[0] == 0),
            .old_count = h.counts[0],
            .new = h.first[1] + @intFromBool(h.counts[1] == 0),
            .new_count = h.counts[1],
            .lines = lines.items,
            .section = p.sectionOf(h.rest),
            .at = at + 1,
        };
    }

    fn changesSomething(p: *Parser, lines: []const Line, at: usize) error{BadPatch}!void {
        for (lines) |l| {
            if (l.op != .keep) return;
        }
        return p.bad(.malformed, at);
    }

    fn sectionOf(p: *const Parser, s: []const u8) []const u8 {
        const t = std.mem.cutSuffix(u8, s, "\n") orelse s;
        return if (p.file.strip_cr) std.mem.cutSuffix(u8, t, "\r") orelse t else t;
    }

    const Half = struct {
        first: usize,
        count: usize,
        /// Marker and text of each line; empty if the half was left out.
        lines: []const Entry,

        const Entry = struct { mark: u8, text: []const u8 };
    };

    fn contextHunk(p: *Parser) Error!?Hunk {
        const at = p.next;
        const s = p.line(at) orelse return null;
        if (!std.mem.startsWith(u8, s, "********")) return null;
        if (!p.starts(at + 1, "*** ")) return null;
        var i = at + 1;
        const old = try p.half(&i, "*** ", "-! ");
        const new = try p.half(&i, "--- ", "+! ");
        var a = old.lines;
        var b = new.lines;
        // A half without changes is left out: it is the unchanged lines of the other.
        if (a.len == 0 and old.count > 0) a = try p.unchanged(b, old.count, at);
        if (b.len == 0 and new.count > 0) b = try p.unchanged(a, new.count, at);

        var lines: std.ArrayListUnmanaged(Line) = .empty;
        var x: usize = 0;
        var y: usize = 0;
        while (x < a.len or y < b.len) {
            if (x < a.len and a[x].mark != ' ') {
                try lines.append(p.a, .{ .op = .delete, .text = a[x].text });
                x += 1;
            } else if (y < b.len and b[y].mark != ' ') {
                try lines.append(p.a, .{ .op = .add, .text = b[y].text });
                y += 1;
            } else {
                if (x == a.len or y == b.len) return p.bad(.mangled, at + 1);
                if (!same(a[x].text, b[y].text)) return p.bad(.mangled, at + 1);
                try lines.append(p.a, .{ .op = .keep, .text = a[x].text });
                x += 1;
                y += 1;
            }
        }
        try p.changesSomething(lines.items, i -| 1);
        p.next = i;
        const rest = std.mem.trimStart(u8, s, "*");
        return .{
            .old = old.first + @intFromBool(a.len == 0),
            .old_count = a.len,
            .new = new.first + @intFromBool(b.len == 0),
            .new_count = b.len,
            .lines = lines.items,
            .section = p.sectionOf(rest),
            .at = at + 1,
        };
    }

    /// Equal but for blanks at the end, which can get lost.
    fn same(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b) or std.mem.eql(u8, std.mem.trimEnd(u8, a, " \t\r\n"), std.mem.trimEnd(u8, b, " \t\r\n"));
    }

    fn unchanged(p: *Parser, from: []const Half.Entry, count: usize, at: usize) Error![]const Half.Entry {
        var out: std.ArrayListUnmanaged(Half.Entry) = .empty;
        for (from) |l| if (l.mark == ' ') try out.append(p.a, l) else if (l.mark == '!') return p.bad(.mangled, at + 1);
        // "1" is how both one line and none after line 1 are written.
        if (out.items.len != count and !(out.items.len == 0 and count == 1)) return p.bad(.mangled, at + 1);
        return out.items;
    }

    fn half(p: *Parser, i: *usize, comptime open: []const u8, comptime marks: []const u8) Error!Half {
        const close = if (open[0] == '*') " ****" else " ----";
        const head = p.line(i.*) orelse return p.bad(.unexpected_end, i.* -| 1);
        const r = parseRange(head, open, close) orelse return p.bad(.malformed, i.*);
        i.* += 1;
        var out: std.ArrayListUnmanaged(Half.Entry) = .empty;
        while (out.items.len < r.count) {
            const l = p.line(i.*) orelse {
                if (out.items.len == 0) break;
                if (r.count - out.items.len > 2 or p.text.unfinished()) return p.bad(.unexpected_end, i.* -| 1);
                try out.append(p.a, .{ .mark = ' ', .text = "\n" });
                continue;
            };
            if (l.len == 0) return p.bad(.malformed, i.*);
            if (out.items.len == 0) {
                // The half was left out if what follows belongs to something else.
                if (open[0] == '*' and isRange(l, "--- ", " ----")) break;
                if (open[0] == '-' and std.mem.indexOfScalar(u8, marks ++ "\t\n", l[0]) == null) break;
            }
            var mark = l[0];
            var skip: usize = 1;
            if (mark == '\t' or mark == '\n' or mark == '\r') {
                mark = ' ';
                skip = 0;
            } else if (std.mem.indexOfScalar(u8, marks, mark) == null) {
                return p.bad(.malformed, i.*);
            } else if (l.len > 1 and l[1] == ' ') {
                skip = 2;
            } else if (l.len > 1 and l[1] == '\t' and mark != ' ') {
                // diff -T
                skip = 2;
            } else if (l.len > 1 and l[1] != '\n' and l[1] != '\r' and mark != ' ') {
                return p.bad(.malformed, i.*);
            }
            try out.append(p.a, .{ .mark = mark, .text = try p.body(i.*, skip) });
            i.* += 1;
            if (p.starts(i.*, "\\ ")) i.* += 1;
        }
        return .{ .first = r.first, .count = r.count, .lines = out.items };
    }

    fn normalHunk(p: *Parser) Error!?Hunk {
        const at = p.next;
        const s = p.line(at) orelse return null;
        const c = normalCommand(s) orelse return null;
        var lines: std.ArrayListUnmanaged(Line) = .empty;
        var i = at + 1;
        for ([2]Op{ .delete, .add }, c.counts, "<>") |op, count, mark| {
            if (op == .add and c.letter == 'c') {
                if (!p.starts(i, "---")) return p.bad(.malformed, @min(i, p.text.count() -| 1));
                i += 1;
            }
            var k: usize = 0;
            while (k < count) : (k += 1) {
                const l = p.line(i) orelse return p.bad(.unexpected_end, i -| 1);
                if (!std.mem.endsWith(u8, l, "\n")) return p.bad(.unexpected_end, i);
                if (l.len < 2 or l[0] != mark or (l[1] != ' ' and l[1] != '\t' and l[1] != '\n' and l[1] != '\r')) return p.bad(.malformed, i);
                const skip: usize = if (l[1] == ' ' or l[1] == '\t') 2 else 1;
                try lines.append(p.a, .{ .op = op, .text = try p.body(i, skip) });
                i += 1;
                if (p.starts(i, "\\ ")) i += 1;
            }
        }
        p.next = i;
        return .{
            .old = c.first[0] + @intFromBool(c.counts[0] == 0),
            .old_count = c.counts[0],
            .new = c.first[1] + @intFromBool(c.counts[1] == 0),
            .new_count = c.counts[1],
            .lines = lines.items,
            .section = "",
            .at = at + 1,
        };
    }

    // ── Header lines ────────────────────────────────────────────────────────

    /// A name and what follows it. A blank ends the name, unless a tab further on shows
    /// where the time begins.
    fn name(p: *Parser, s0: []const u8, at: usize, absent: *Absent) Error!?Name {
        var s = std.mem.trimEnd(u8, s0, "\r\n");
        s = std.mem.trimStart(u8, s, " ");
        if (std.mem.indexOfScalar(u8, s, 0) != null) return p.bad(.nul_in_name, at);
        var path: []const u8 = undefined;
        var rest: []const u8 = undefined;
        if (s.len > 0 and s[0] == '"') {
            const q = (try unquote(p.a, s)) orelse return null;
            // Such a name can hold a NUL, which no file can have.
            if (std.mem.indexOfScalar(u8, q.text, 0) != null) return null;
            path = q.text;
            rest = s[q.used..];
        } else {
            const end = std.mem.indexOfScalar(u8, s, '\t') orelse std.mem.indexOfAny(u8, s, " \x0b\x0c") orelse s.len;
            path = std.mem.trimEnd(u8, s[0..end], " ");
            rest = s[path.len..];
        }
        if (path.len == 0) return null;
        if (std.mem.eql(u8, path, "/dev/null")) {
            absent.* = .yes;
            return .{ .path = path, .rest = rest };
        }
        if (isEpoch(std.mem.trim(u8, rest, " \t"))) absent.* = .yes;
        return .{ .path = path, .rest = rest };
    }

    /// The two names of a "diff --git" line. Without quotes they can hold blanks, but
    /// are then the same but for the first component.
    fn gitNames(p: *Parser, s0: []const u8, at: usize) Error![2]?Name {
        const s = std.mem.trimEnd(u8, s0, "\r\n");
        if (std.mem.indexOfScalar(u8, s, 0) != null) return p.bad(.nul_in_name, at);
        const none = [2]?Name{ null, null };
        if (s.len == 0) return none;
        if (s[0] == '"') {
            const q = (try unquote(p.a, s)) orelse return none;
            const t = std.mem.trimStart(u8, s[q.used..], " ");
            const r = if (t.len > 0 and t[0] == '"') ((try unquote(p.a, t)) orelse return none).text else t;
            return .{ .{ .path = q.text }, .{ .path = r } };
        }
        if (std.mem.endsWith(u8, s, "\"")) if (std.mem.indexOf(u8, s, " \"")) |k| {
            const q = (try unquote(p.a, s[k + 1 ..])) orelse return none;
            return .{ .{ .path = s[0..k] }, .{ .path = q.text } };
        };
        var k: usize = 0;
        while (std.mem.indexOfScalarPos(u8, s, k, ' ')) |i| : (k = i + 1) {
            const a = afterSlash(s[0..i]) orelse continue;
            const b = afterSlash(s[i + 1 ..]) orelse continue;
            if (std.mem.eql(u8, a, b)) return .{ .{ .path = s[0..i] }, .{ .path = s[i + 1 ..] } };
        }
        return none;
    }

    fn afterSlash(s: []const u8) ?[]const u8 {
        const i = std.mem.indexOfScalar(u8, s, '/') orelse return null;
        return s[i + 1 ..];
    }

    /// Take in a line of git's extended header. False if it is none.
    fn gitHeader(p: *Parser, f: *File, s0: []const u8, at: usize) Error!bool {
        const s = std.mem.trimEnd(u8, s0, "\r\n");
        const g = &f.git.?;
        if (std.mem.cutPrefix(u8, s, "old mode ")) |t| {
            g.modes[0] = mode(t) orelse return p.bad(.malformed, at);
            g.meaning = true;
        } else if (std.mem.cutPrefix(u8, s, "new mode ")) |t| {
            g.modes[1] = mode(t) orelse return p.bad(.malformed, at);
            g.meaning = true;
        } else if (std.mem.cutPrefix(u8, s, "deleted file mode ")) |t| {
            g.modes[0] = mode(t) orelse return p.bad(.malformed, at);
            f.absent[1] = .yes;
            g.meaning = true;
        } else if (std.mem.cutPrefix(u8, s, "new file mode ")) |t| {
            g.modes[1] = mode(t) orelse return p.bad(.malformed, at);
            f.absent[0] = .yes;
            g.meaning = true;
        } else if (std.mem.cutPrefix(u8, s, "index ")) |t| {
            // "index OLD..NEW MODE": the mode did not change.
            const dots = std.mem.indexOf(u8, t, "..") orelse return true;
            const end = std.mem.indexOfScalarPos(u8, t, dots, ' ') orelse t.len;
            const ids = [2][]const u8{ t[0..dots], t[dots + 2 .. end] };
            for (ids, 0..) |id, k| {
                if (id.len == 0) continue;
                if (std.mem.trim(u8, id, "0").len == 0) f.absent[k] = .yes;
                // The hash of an empty file.
                if (f.absent[k] == .no and id.len >= 7 and std.mem.startsWith(u8, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", id)) f.absent[k] = .maybe;
            }
            if (end < t.len) if (mode(t[end + 1 ..])) |m| {
                for (&g.modes) |*x| if (x.* == null) {
                    x.* = m;
                };
            };
        } else if (try p.moved(f, s, at, "rename from ", 0) or try p.moved(f, s, at, "rename to ", 1)) {
            g.move = .rename;
            g.meaning = true;
        } else if (try p.moved(f, s, at, "copy from ", 0) or try p.moved(f, s, at, "copy to ", 1)) {
            g.move = .copy;
            g.meaning = true;
        } else if (std.mem.startsWith(u8, s, "GIT binary patch") or (std.mem.startsWith(u8, s, "Binary files ") and std.mem.endsWith(u8, s, " differ"))) {
            g.binary = true;
            g.meaning = true;
        } else return std.mem.startsWith(u8, s, "similarity index ") or std.mem.startsWith(u8, s, "dissimilarity index ");
        return true;
    }

    fn moved(p: *Parser, f: *File, s: []const u8, at: usize, prefix: []const u8, side: usize) Error!bool {
        const t = std.mem.cutPrefix(u8, s, prefix) orelse return false;
        if (std.mem.indexOfScalar(u8, t, 0) != null) return p.bad(.nul_in_name, at);
        const path = if (t.len > 0 and t[0] == '"') ((try unquote(p.a, t)) orelse return true).text else t;
        if (path.len > 0) {
            f.names[side] = .{ .path = path, .bare = true };
            f.headed[side] = true;
        }
        return true;
    }
};

fn columns(blanks: []const u8) usize {
    var n: usize = 0;
    for (blanks) |c| n += if (c == '\t') 8 - n % 8 else 1;
    return n;
}

fn hasCr(s: []const u8) bool {
    return std.mem.endsWith(u8, s, "\r\n");
}

fn mode(s: []const u8) ?u32 {
    const t = std.mem.trimEnd(u8, s, " \t");
    if (t.len == 0 or t.len > 6) return null;
    return std.fmt.parseInt(u32, t, 8) catch null;
}

/// Read a number at `i.*` and step over it.
fn number(s: []const u8, i: *usize) ?usize {
    const from = i.*;
    var n: usize = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) {
        n = n * 10 + (s[i.*] - '0');
        if (n > max_number) return null;
    }
    return if (i.* == from) null else n;
}

const UnifiedHeader = struct { first: [2]usize, counts: [2]usize, rest: []const u8 };

fn unifiedHeader(s: []const u8) ?UnifiedHeader {
    var h: UnifiedHeader = .{ .first = undefined, .counts = .{ 1, 1 }, .rest = undefined };
    var i: usize = 3;
    for ("-+", 0..) |sign, k| {
        while (i < s.len and s[i] == ' ') i += 1;
        if (i >= s.len or s[i] != sign) return null;
        i += 1;
        h.first[k] = number(s, &i) orelse return null;
        if (i < s.len and s[i] == ',') {
            i += 1;
            h.counts[k] = number(s, &i) orelse return null;
        }
        // Line 0 holds nothing, so only an empty range can begin there.
        if (h.first[k] == 0 and h.counts[k] != 0) {
            if (h.counts[k] != 1) return null;
            h.first[k] = 1;
        }
    }
    while (i < s.len and s[i] == ' ') i += 1;
    if (i < s.len and s[i] == '@') i += 1 else return null;
    if (i < s.len and s[i] == '@') i += 1;
    h.rest = s[i..];
    return h;
}

const Range = struct { first: usize, count: usize };

/// "*** 3,7 ****"; blanks and tabs may stand around the numbers.
fn parseRange(s: []const u8, open: []const u8, close: []const u8) ?Range {
    if (!std.mem.startsWith(u8, s, open)) return null;
    var i = open.len;
    const blank = struct {
        fn skip(t: []const u8, k: *usize) void {
            while (k.* < t.len and (t[k.*] == ' ' or t[k.*] == '\t')) k.* += 1;
        }
    }.skip;
    blank(s, &i);
    const first = number(s, &i) orelse return null;
    blank(s, &i);
    var last = first;
    if (i < s.len and s[i] == ',') {
        i += 1;
        blank(s, &i);
        last = number(s, &i) orelse return null;
        if (last < first) {
            // "4,3" is an empty range after line 3.
            if (first - last != 1) return null;
            blank(s, &i);
            return .{ .first = last, .count = 0 };
        }
        blank(s, &i);
    }
    if (!std.mem.startsWith(u8, s[i..], close[1..])) return null;
    return .{ .first = first, .count = if (first == 0 and last == 0) 0 else last - first + 1 };
}

fn isRange(s: []const u8, open: []const u8, close: []const u8) bool {
    return parseRange(s, open, close) != null;
}

fn firstIsZero(s: []const u8) bool {
    var i: usize = 4;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return (number(s, &i) orelse 1) == 0;
}

const NormalCommand = struct { first: [2]usize, counts: [2]usize, letter: u8 };

/// "2,3c4" and the like, alone on its line.
fn normalCommand(s: []const u8) ?NormalCommand {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
    var c: NormalCommand = undefined;
    var i: usize = 0;
    for (0..2) |k| {
        c.first[k] = number(s, &i) orelse return null;
        var last = c.first[k];
        if (i < s.len and s[i] == ',') {
            i += 1;
            last = number(s, &i) orelse return null;
            if (last < c.first[k]) return null;
        }
        c.counts[k] = last - c.first[k] + 1;
        if (k == 0) {
            if (i >= s.len or std.mem.indexOfScalar(u8, "acd", s[i]) == null) return null;
            c.letter = s[i];
            i += 1;
        }
    }
    if (std.mem.trim(u8, s[i..], " \t\r\n").len != 0) return null;
    if (c.letter == 'a') c.counts[0] = if (c.counts[0] == 1) 0 else return null;
    if (c.letter == 'd') c.counts[1] = if (c.counts[1] == 1) 0 else return null;
    for (c.first, c.counts) |f, n| if (f == 0 and n != 0) return null;
    return c;
}

fn normalBody(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "< ") or std.mem.startsWith(u8, s, "> ") or std.mem.startsWith(u8, s, "<\t") or
        std.mem.startsWith(u8, s, ">\t") or std.mem.eql(u8, s, "<\n") or std.mem.eql(u8, s, ">\n") or std.mem.eql(u8, s, "<\r\n") or std.mem.eql(u8, s, ">\r\n");
}

/// Whether a header's time is the start of 1970 in some time zone.
fn isEpoch(s: []const u8) bool {
    if (s.len < 19) return false;
    // "Thu Jan  1 00:00:00 1970", as context diffs have it, says no zone: any will do.
    if (s.len == 24 and s[3] == ' ' and s[19] == ' ') {
        const eve = std.mem.eql(u8, s[4..11], "Dec 31 ") and std.mem.eql(u8, s[20..], "1969");
        const day = std.mem.eql(u8, s[4..11], "Jan  1 ") and std.mem.eql(u8, s[20..], "1970");
        return (eve or day) and std.mem.eql(u8, s[17..19], "00");
    }
    const day1 = std.mem.startsWith(u8, s, "1970-01-01 ");
    if (!day1 and !std.mem.startsWith(u8, s, "1969-12-31 ")) return false;
    const t = s[11..];
    var clock: [3]i64 = undefined;
    for (&clock, 0..) |*x, k| x.* = std.fmt.parseInt(u8, t[k * 3 ..][0..2], 10) catch return false;
    var seconds = clock[0] * 3600 + clock[1] * 60 + clock[2] - @as(i64, if (day1) 0 else 86400);
    var rest = t[8..];
    if (rest.len > 0 and rest[0] == '.') {
        rest = rest[1..];
        while (rest.len > 0 and std.ascii.isDigit(rest[0])) : (rest = rest[1..]) if (rest[0] != '0') return false;
    }
    rest = std.mem.trim(u8, rest, " ");
    if (rest.len == 0) return @abs(seconds) < 26 * 3600 and clock[2] == 0;
    if (rest.len != 5 or (rest[0] != '+' and rest[0] != '-')) return false;
    const h = std.fmt.parseInt(u8, rest[1..3], 10) catch return false;
    const m = std.fmt.parseInt(u8, rest[3..5], 10) catch return false;
    const off = (@as(i64, h) * 60 + m) * 60;
    seconds -= if (rest[0] == '+') off else -off;
    return seconds == 0;
}

const Unquoted = struct { text: []const u8, used: usize };

/// A string in double quotes with C escapes, as diff and git write unusual names.
fn unquote(a: Allocator, s: []const u8) Allocator.Error!?Unquoted {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 1;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => return .{ .text = out.items, .used = i + 1 },
        '\\' => {
            i += 1;
            if (i == s.len) return null;
            const c: u8 = switch (s[i]) {
                'a' => 7,
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                '\\', '"' => s[i],
                '0'...'3' => octal: {
                    if (i + 2 >= s.len) return null;
                    const v = std.fmt.parseInt(u8, s[i..][0..3], 8) catch return null;
                    i += 2;
                    break :octal v;
                },
                else => return null,
            };
            try out.append(a, c);
        },
        else => |c| try out.append(a, c),
    };
    return null;
}

test {
    _ = apply;
    _ = reject;
    _ = @import("tests.zig");
}
