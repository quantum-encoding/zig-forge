//! Finding every match in turn, the previous match, and replacing, in steps small enough to
//! stay responsive on any file.

const std = @import("std");
const regex = @import("regex.zig");
const text_mod = @import("text.zig");
const document = @import("document.zig");

const Allocator = std.mem.Allocator;
const Text = text_mod.Text;
const Regex = regex.Regex;
const Match = regex.Match;

/// Every match from the start of the text, as `sed s///g` counts them: matches do not
/// overlap, and an empty match right after another match is not one.
pub const Matches = struct {
    re: *const Regex,
    from: u64 = 0,
    last_end: ?u64 = null,

    /// For tests and small texts: finds the next match however long it takes.
    pub fn next(it: *Matches, gpa: Allocator, t: *const Text) !?Match {
        var s = try regex.Search.init(gpa, it.re, it.from);
        defer s.deinit();
        while (true) switch (s.run(t, 1 << 20, t.len())) {
            .none => return null,
            .paused => {},
            .found => |m| if (it.accept(t, m)) return m else s.restart(it.from),
        };
    }

    /// Take a match found from `from`: says whether it counts, and moves on either way.
    pub fn accept(it: *Matches, t: *const Text, m: Match) bool {
        const counts = m.end > m.start or it.last_end != m.start;
        if (m.end > m.start) {
            it.from = m.end;
        } else {
            it.from = stepOver(t, m.end);
        }
        if (counts) it.last_end = m.end;
        return counts;
    }
};

/// Past the character at `off`, a whole line ending counting as one; past the end of the text
/// at the end, which ends a search.
fn stepOver(t: *const Text, off: u64) u64 {
    var r = t.reader(off);
    const u = r.next() orelse return t.len() + 1;
    if (u.is('\r')) {
        if (r.peek()) |n| if (n.is('\n')) {
            _ = r.next();
        };
    }
    return r.off;
}

pub const Direction = enum { forward, backward };

/// Looks for one match from a place in the text, going round at the end.
pub const Finder = struct {
    search: regex.Search,
    re: *const Regex,
    from: u64,
    direction: Direction,
    /// The search has gone round the end of the text.
    wrapped: bool = false,
    /// Backwards: matches are looked for in [lo, hi), and the last one kept.
    lo: u64 = 0,
    hi: u64 = 0,
    matches: Matches,
    last: ?Match = null,

    const block = 1 << 16;

    /// Forwards, matches starting at `from` count; backwards, only those before it.
    pub fn init(gpa: Allocator, re: *const Regex, t: *const Text, from: u64, direction: Direction) !Finder {
        var f: Finder = .{
            .search = try regex.Search.init(gpa, re, from),
            .re = re,
            .from = from,
            .direction = direction,
            .matches = .{ .re = re, .from = from },
        };
        if (direction == .backward) f.blockBefore(t, from);
        return f;
    }

    pub fn deinit(f: *Finder) void {
        f.search.deinit();
        f.* = undefined;
    }

    fn blockBefore(f: *Finder, t: *const Text, hi: u64) void {
        f.hi = hi;
        f.lo = t.startOfLine(hi -| block);
        f.last = null;
        f.matches = .{ .re = f.re, .from = f.lo };
        f.search.restart(f.lo);
    }

    /// `found`, `none` (nowhere in the text), or `paused` after about `budget` bytes.
    pub fn run(f: *Finder, t: *const Text, budget: u64) regex.Search.Outcome {
        const stop = f.search.pos +| budget;
        var blocks: u64 = 0;
        while (true) switch (f.direction) {
            .forward => {
                const limit = if (f.wrapped) f.from else t.len();
                if (f.wrapped and f.from == 0) return .none;
                switch (f.search.run(t, budget, limit)) {
                    .found => |m| if (!f.wrapped or m.start < f.from) return .{ .found = m } else return .none,
                    .paused => return .paused,
                    .none => {
                        if (f.wrapped) return .none;
                        f.wrapped = true;
                        f.search.restart(0);
                    },
                }
            },
            .backward => switch (f.search.run(t, budget, t.len())) {
                .paused => return .paused,
                .found => |m| if (m.start < f.hi) {
                    if (f.matches.accept(t, m)) f.last = m;
                    f.search.restart(f.matches.from);
                    if (f.search.pos >= stop) return .paused;
                } else {
                    if (f.endBlock(t)) |o| return o;
                },
                .none => {
                    if (f.endBlock(t)) |o| return o;
                    blocks += block;
                    if (blocks >= budget) return .paused;
                },
            },
        };
    }

    /// The block is done: the answer, or null after moving to the block before.
    fn endBlock(f: *Finder, t: *const Text) ?regex.Search.Outcome {
        if (f.last) |m| return .{ .found = m };
        if (f.lo > 0 and (!f.wrapped or f.lo > f.from)) {
            f.blockBefore(t, f.lo);
            return null;
        }
        if (f.wrapped) return .none;
        f.wrapped = true;
        // One past the end, so that an empty match there counts.
        f.blockBefore(t, t.len() + 1);
        return null;
    }
};

/// Replace every match, as one undo step. First all matches are found and their
/// replacements written; the text changes only then, from the end to the start.
pub const Replacer = struct {
    gpa: Allocator,
    search: regex.Search,
    matches: Matches,
    template: regex.Template,
    edits: std.ArrayListUnmanaged(Edit) = .empty,
    /// The replacements, one after another.
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    /// Edits not yet applied, once all are found.
    left: ?usize = null,
    begun: bool = false,

    const Edit = struct { m: Match, at: usize };

    pub const Progress = union(enum) { working, done: usize };
    pub const Error = regex.CaptureError || document.Error;

    pub fn init(gpa: Allocator, re: *const Regex, template: regex.Template) !Replacer {
        return .{
            .gpa = gpa,
            .search = try regex.Search.init(gpa, re, 0),
            .matches = .{ .re = re },
            .template = template,
        };
    }

    pub fn deinit(r: *Replacer) void {
        r.search.deinit();
        r.edits.deinit(r.gpa);
        r.bytes.deinit(r.gpa);
        r.* = undefined;
    }

    /// Do some of the work. On an error the document is as it was.
    pub fn run(r: *Replacer, d: *document.Document, budget: u64, cursor: document.Selection) Error!Progress {
        if (r.left == null) {
            const stop = r.search.pos +| budget;
            const groups = r.template.needsGroups();
            while (r.search.pos < stop) switch (r.search.run(&d.text, budget, d.len())) {
                .paused => return .working,
                .none => {
                    r.left = r.edits.items.len;
                    break;
                },
                .found => |m| {
                    if (r.matches.accept(&d.text, m)) {
                        const caps = if (groups) try regex.captures(r.gpa, r.matches.re, &d.text, m) else regex.Captures{};
                        try r.edits.append(r.gpa, .{ .m = m, .at = r.bytes.items.len });
                        try r.template.write(r.gpa, &r.bytes, &d.text, m, &caps, d.newline.bytes());
                    }
                    r.search.restart(r.matches.from);
                },
            };
            if (r.left == null) return .working;
        }
        var some: usize = 4096;
        while (r.left.? > 0 and some > 0) : (some -= 1) {
            const i = r.left.? - 1;
            const e = r.edits.items[i];
            const end = if (i + 1 < r.edits.items.len) r.edits.items[i + 1].at else r.bytes.items.len;
            const ins = r.bytes.items[e.at..end];
            const n = e.m.end - e.m.start;
            const after: document.Selection = .at(e.m.start + ins.len);
            if (r.begun) {
                d.replaceMore(e.m.start, n, ins, after) catch |err| {
                    r.cancel(d);
                    return err;
                };
            } else {
                d.closeGroup();
                r.begun = try d.replace(e.m.start, n, ins, .other, cursor, after);
            }
            r.left = i;
        }
        if (r.left.? > 0) return .working;
        d.closeGroup();
        return .{ .done = r.edits.items.len };
    }

    /// Give up, putting back what was already replaced.
    pub fn cancel(r: *Replacer, d: *document.Document) void {
        if (r.begun) _ = d.undo() catch {};
        r.begun = false;
    }
};
