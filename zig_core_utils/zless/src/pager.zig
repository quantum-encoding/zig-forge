//! A pager without a terminal: it takes keys and draws a screen into a writer. It uses
//! no operating system; text, regular expressions and the wish to stop come from the
//! caller.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const doc = @import("doc.zig");
pub const layout = @import("layout.zig");
pub const Doc = doc.Doc;
pub const Source = doc.Source;
pub const Error = doc.Error;

pub const Span = struct { start: usize, end: usize };

/// A compiled pattern.
pub const Matcher = struct {
    ctx: *anyopaque,
    find: *const fn (ctx: *anyopaque, text: []const u8, from: usize) ?Span,
};

pub const Host = struct {
    ctx: *anyopaque,
    /// Compile a pattern; on failure the reason.
    compile: *const fn (ctx: *anyopaque, pattern: []const u8, literal: bool, ignore_case: bool) union(enum) { matcher: Matcher, wrong: []const u8 },
    /// Whether the user wants the search or count that is going on to end.
    stop: *const fn (ctx: *anyopaque) bool,
};

pub const Settings = struct {
    numbers: bool = false,
    /// Say which lines are shown; off, no lines are ever counted.
    count: bool = true,
    chop: bool = false,
    colour: bool = false,
    highlight: bool = true,
    case: enum { exact, smart, ignore } = .exact,
    tab: usize = 8,
    /// Which of three prompts.
    prompt: enum { short, medium, long } = .short,
    tildes: bool = true,
    utf8: bool = true,
    columns: layout.Width,
};

/// What the caller has to do after a key.
pub const Action = union(enum) { none, quit, follow, repaint, go_file: File };
pub const File = struct { by: enum { next, previous, number }, count: usize };

const Place = struct { line: u64, row: usize };

const Laid = struct { start: u64 = std.math.maxInt(u64), end: Doc.End = undefined, used: u64 = 0, rows: []layout.Row = &.{} };

pub const View = struct {
    a: Allocator,
    d: *Doc,
    host: Host,
    set: Settings,
    /// Rows for text, one less than the screen has, and columns.
    height: usize = 23,
    width: usize = 80,
    top: Place = .{ .line = 0, .row = 0 },
    /// Rows above the first line, when a text shorter than the screen ends at its foot.
    pad: usize = 0,
    /// Those rows were never drawn on.
    pad_blank: bool = false,
    shift: usize = 0,
    shift_step: ?usize = null,
    half: ?usize = null,
    page: ?usize = null,

    name: []const u8 = "",
    /// Number of the file and how many there are, and the name of the next.
    file: usize = 1,
    files: usize = 1,
    next_name: ?[]const u8 = null,
    /// The prompt shows the name until the first command.
    fresh: bool = true,
    following: bool = false,

    message: std.ArrayListUnmanaged(u8) = .empty,
    /// The number typed before a command.
    count: ?usize = null,
    pending: std.ArrayListUnmanaged(u8) = .empty,
    typing: ?Typing = null,
    typed: std.ArrayListUnmanaged(u8) = .empty,

    pattern: std.ArrayListUnmanaged(u8) = .empty,
    matcher: ?Matcher = null,
    backward: bool = false,
    inverted: bool = false,
    literal: bool = false,
    /// Marks are off until the next search.
    highlight_off: bool = false,
    marks: [52]?Place = @splat(null),
    /// Where the view was before the last jump.
    before: ?Place = null,

    laid: [32]Laid = @splat(.{}),
    clock: u64 = 0,
    drawn: std.ArrayListUnmanaged(u64) = .empty,
    scratch: std.heap.ArenaAllocator,

    const Typing = enum { forward, backward };

    pub fn init(a: Allocator, d: *Doc, host: Host, set: Settings) View {
        return .{ .a = a, .d = d, .host = host, .set = set, .scratch = .init(a) };
    }

    pub fn deinit(v: *View) void {
        v.forget();
        v.message.deinit(v.a);
        v.pending.deinit(v.a);
        v.typed.deinit(v.a);
        v.pattern.deinit(v.a);
        v.drawn.deinit(v.a);
        v.scratch.deinit();
    }

    // ── Rows ────────────────────────────────────────────────────────────────

    fn textWidth(v: *const View) usize {
        return if (v.numbered()) v.width - 8 else v.width;
    }

    /// Numbers are left out where nothing else would fit.
    fn numbered(v: *const View) bool {
        return v.set.numbers and v.width > 8;
    }

    fn options(v: *const View) layout.Options {
        return .{
            .width = v.textWidth(),
            .utf8 = v.set.utf8,
            .columns = v.set.columns,
            .colour = v.set.colour,
            .chop = v.set.chop or v.shift > 0,
            .shift = v.shift,
            .tab = v.set.tab,
        };
    }

    /// Forget how lines are laid out, after a change of size or settings.
    pub fn forget(v: *View) void {
        for (&v.laid) |*l| {
            v.a.free(l.rows);
            l.* = .{};
        }
        v.redraw();
    }

    /// Draw everything anew next time.
    pub fn redraw(v: *View) void {
        v.drawn.clearRetainingCapacity();
    }

    /// The bytes of a line, valid until `scratch` is reset.
    fn bytes(v: *View, start: u64, end: u64) Error![]const u8 {
        const b = try v.scratch.allocator().alloc(u8, @intCast(end - start));
        var n: usize = 0;
        while (n < b.len) {
            const s = try v.d.bytesAt(start + n);
            if (s.len == 0) break;
            const k = @min(s.len, b.len - n);
            @memcpy(b[n..][0..k], s[0..k]);
            n += k;
        }
        return b[0..n];
    }

    fn lay(v: *View, start: u64) Error!*const Laid {
        v.clock += 1;
        var oldest = &v.laid[0];
        for (&v.laid) |*l| {
            if (l.start == start) {
                l.used = v.clock;
                return l;
            }
            if (l.used < oldest.used) oldest = l;
        }
        const end = try v.d.lineEnd(start);
        _ = v.scratch.reset(.{ .retain_with_limit = 4 << 20 });
        const r = try layout.rows(v.scratch.allocator(), try v.bytes(start, end.text), v.options());
        const kept = try v.a.dupe(layout.Row, r);
        v.a.free(oldest.rows);
        oldest.* = .{ .start = start, .end = end, .used = v.clock, .rows = kept };
        return oldest;
    }

    fn after(v: *View, p: Place) Error!?Place {
        if (p.row + 1 < (try v.lay(p.line)).rows.len) return .{ .line = p.line, .row = p.row + 1 };
        return .{ .line = (try v.d.next(p.line)) orelse return null, .row = 0 };
    }

    fn above(v: *View, p: Place) Error!?Place {
        if (p.row > 0) return .{ .line = p.line, .row = p.row - 1 };
        const line = (try v.d.previous(p.line)) orelse return null;
        return .{ .line = line, .row = (try v.lay(line)).rows.len - 1 };
    }

    /// The place `n` rows below, or the last one there is.
    fn below(v: *View, p: Place, n: usize) Error!struct { place: Place, moved: usize } {
        var at = p;
        for (0..n) |i| at = (try v.after(at)) orelse return .{ .place = at, .moved = i };
        return .{ .place = at, .moved = n };
    }

    /// Whether the last row of the text is on the screen.
    pub fn atEnd(v: *View) Error!bool {
        if (try v.d.atEnd(0)) return true;
        if (v.pad >= v.height) return false;
        const last = try v.below(v.top, v.height - v.pad - 1);
        return (try v.after(last.place)) == null;
    }

    // ── Moving ──────────────────────────────────────────────────────────────

    fn checkStop(v: *View) Error!void {
        if (v.host.stop(v.host.ctx)) return error.Interrupted;
    }

    fn forward(v: *View, n: usize, past_end: bool) Error!void {
        if (try v.d.atEnd(0)) return;
        // The row below the screen, if any; kept so that each step costs one row.
        var foot: ?Place = null;
        if (!past_end) {
            if (v.pad >= v.height) return;
            const last = try v.below(v.top, v.height - v.pad - 1);
            if (last.moved < v.height - v.pad - 1) return;
            foot = try v.after(last.place);
        }
        for (0..n) |i| {
            if (i % 1024 == 1023) try v.checkStop();
            if (!past_end) foot = try v.after(foot orelse return);
            if (v.pad > 0) {
                v.pad -= 1;
            } else v.top = (try v.after(v.top)) orelse return;
        }
    }

    fn back(v: *View, n: usize) Error!void {
        // A short text is all there is to see, wherever it stands.
        if (v.pad > 0) return v.toHead();
        for (0..n) |i| {
            if (i % 1024 == 1023) try v.checkStop();
            v.top = (try v.above(v.top)) orelse return;
        }
    }

    /// Remember this place before going to a line, unless that is on the screen or within
    /// a screen above it.
    fn note(v: *View, to: u64) Error!void {
        if (try v.d.atEnd(0)) return;
        var p: Place = if (to >= v.top.line) v.top else .{ .line = to, .row = 0 };
        const goal: Place = if (to >= v.top.line) .{ .line = to, .row = 0 } else v.top;
        for (0..v.height) |_| {
            if (p.line > goal.line or (p.line == goal.line and p.row >= goal.row)) return;
            p = (try v.after(p)) orelse break;
        }
        v.before = v.top;
    }

    fn goTo(v: *View, line: u64) void {
        v.top = .{ .line = line, .row = 0 };
        v.pad = 0;
    }

    /// Show the end of the text, with its last row at the foot.
    pub fn goEnd(v: *View) Error!void {
        v.pad = 0;
        const line = try v.d.lastLine();
        if (try v.d.atEnd(0)) return;
        v.top = .{ .line = line, .row = (try v.lay(line)).rows.len - 1 };
        for (1..v.height) |i| v.top = (try v.above(v.top)) orelse {
            v.pad = v.height - i;
            v.pad_blank = false;
            return;
        };
    }

    /// The first screen: a short text is at the foot, below rows never drawn on.
    pub fn open(v: *View) Error!void {
        v.goTo(0);
        if (try v.d.atEnd(0)) {
            v.pad = v.height;
        } else {
            const last = try v.below(v.top, v.height - 1);
            v.pad = v.height - 1 - last.moved;
        }
        v.pad_blank = true;
    }

    /// Take a new size, and keep the first line of the screen where it is.
    pub fn resize(v: *View, height: usize, width: usize) Error!void {
        const at: u32 = if (v.top.row > 0) (try v.lay(v.top.line)).rows[v.top.row].at else 0;
        v.height = @max(height, 1);
        v.width = @max(width, 1);
        v.forget();
        try v.settle(at);
        if (v.pad > 0) {
            if (try v.d.atEnd(0)) v.pad = v.height else {
                const last = try v.below(v.top, v.height - 1);
                v.pad = v.height - 1 - last.moved;
            }
        }
    }

    /// Find the row that holds byte `at` of the first line, after a new layout.
    fn settle(v: *View, at: u32) Error!void {
        const r = (try v.lay(v.top.line)).rows;
        v.top.row = 0;
        while (v.top.row + 1 < r.len and r[v.top.row + 1].at <= at) v.top.row += 1;
    }

    // ── Searching ───────────────────────────────────────────────────────────

    /// Whether a line matches between two of its rows.
    fn matches(v: *View, line: u64, row: usize, to_row: ?usize) Error!bool {
        const m = v.matcher orelse return false;
        const end = try v.d.lineEnd(line);
        const from = line + if (row > 0) (try v.lay(line)).rows[row].at else 0;
        const to = if (to_row) |t| line + (try v.lay(line)).rows[t].at else end.text;
        _ = v.scratch.reset(.{ .retain_with_limit = 4 << 20 });
        const text = try layout.plain(v.scratch.allocator(), try v.bytes(from, to), v.options());
        return (m.find(m.ctx, text, 0) != null) != v.inverted;
    }

    /// Go to the `n`th line that matches.
    fn search(v: *View, n: usize, backwards: bool, repeated: bool) Error!void {
        // Nothing was found yet in the first line if it is not at the top.
        const again = repeated and (backwards or v.pad == 0);
        v.markAgain();
        if (v.matcher == null) return v.say("No previous regular expression", .{});
        if (repeated and backwards and v.pad > 0) return v.say("Nothing to search", .{});
        var left = @max(n, 1);
        var at: ?u64 = v.top.line;
        if (try v.d.atEnd(0)) at = null;
        if (backwards) {
            // A new search starts at the foot of the screen.
            if (at) |x| at = if (again) (if (v.top.row > 0) x else try v.d.previous(x)) else foot: {
                // Of a line that goes on below the screen only what is seen counts.
                const last = (try v.below(v.top, v.height -| v.pad -| 1)).place;
                const more = last.row + 1 < (try v.lay(last.line)).rows.len;
                if (!more or try v.matches(last.line, 0, last.row + 1)) break :foot last.line;
                break :foot try v.d.previous(last.line);
            };
        } else if (at) |x| {
            // Of a line that begins above the screen only the rest counts.
            if (!again and v.top.row > 0 and try v.matches(x, v.top.row, null)) left -= 1;
            if (left == 0) return;
            if (again or v.top.row > 0) at = try v.d.next(x);
        }
        var seen: usize = 0;
        while (at) |line| {
            seen += 1;
            if (seen % 256 == 0) try v.checkStop();
            if (try v.matches(line, 0, null)) {
                left -= 1;
                if (left == 0) {
                    try v.note(line);
                    v.goTo(line);
                    return;
                }
            }
            at = if (backwards) try v.d.previous(line) else try v.d.next(line);
        }
        try v.say("Pattern not found: {s}", .{v.pattern.items});
    }

    /// Undo ESC-u.
    fn markAgain(v: *View) void {
        if (!v.highlight_off) return;
        v.set.highlight = true;
        v.highlight_off = false;
        v.redraw();
    }

    /// Whether the pattern is one; if not, that has been said.
    fn compile(v: *View, text: []const u8, literal: bool) Error!bool {
        const ignore = switch (v.set.case) {
            .exact => false,
            .ignore => true,
            .smart => for (text) |c| {
                if (std.ascii.isUpper(c)) break false;
            } else true,
        };
        switch (v.host.compile(v.host.ctx, text, literal, ignore)) {
            .matcher => |m| {
                v.matcher = m;
                v.literal = literal;
                return true;
            },
            .wrong => |why| {
                try v.say("{s}", .{why});
                return false;
            },
        }
    }

    /// Search for what was typed, or again for the last pattern if that is nothing.
    pub fn searchFor(v: *View, typed: []const u8, backwards: bool, n: usize) Error!void {
        var text = typed;
        var invert = false;
        var literal = false;
        while (text.len > 0) : (text = text[1..]) switch (text[0]) {
            '!', 14 => invert = true,
            18 => literal = true,
            else => break,
        };
        if (text.len > 0) {
            if (!try v.compile(text, literal)) return;
            v.pattern.clearRetainingCapacity();
            try v.pattern.appendSlice(v.a, text);
            v.inverted = invert;
        }
        v.backward = backwards;
        v.redraw();
        try v.search(n, backwards, text.len == 0);
    }

    // ── Keys ────────────────────────────────────────────────────────────────

    pub fn say(v: *View, comptime fmt: []const u8, args: anytype) Error!void {
        v.message.clearRetainingCapacity();
        try v.message.print(v.a, fmt, args);
        v.toHead();
    }

    /// A short text at the foot of the first screen goes to its head once all is drawn
    /// again.
    pub fn toHead(v: *View) void {
        if (!v.pad_blank) return;
        v.pad = 0;
        v.pad_blank = false;
    }

    /// Whether the next byte is for a line being typed or belongs to an unfinished key.
    pub fn midway(v: *const View) bool {
        return v.typing != null or v.pending.items.len > 0;
    }

    pub fn key(v: *View, c: u8) Error!Action {
        return v.take(c) catch |e| switch (e) {
            error.Interrupted, error.ReadFailed => {
                v.pending.clearRetainingCapacity();
                v.count = null;
                v.fresh = false;
                try v.say("{s}", .{if (e == error.Interrupted) "Interrupted" else "Read error"});
                return .none;
            },
            else => return e,
        };
    }

    fn take(v: *View, c: u8) Error!Action {
        if (v.typing) |t| return v.type_(t, c);
        if (v.message.items.len > 0) {
            v.message.clearRetainingCapacity();
            v.fresh = false;
            // Return and the space bar only take the message away.
            if (c == '\r' or c == '\n' or c == ' ') return .none;
        }
        if (v.pending.items.len == 0 and std.ascii.isDigit(c)) {
            v.count = (v.count orelse 0) *| 10 +| (c - '0');
            return .none;
        }
        try v.pending.append(v.a, c);
        const done = try v.command(v.pending.items) orelse return .none;
        v.pending.clearRetainingCapacity();
        if (v.typing == null) {
            // Nothing was drawn for an empty text; the first command does it.
            if (v.pad_blank and try v.d.atEnd(0)) v.toHead();
            v.count = null;
            if (v.message.items.len == 0) v.fresh = false;
        }
        return done;
    }

    fn type_(v: *View, t: Typing, c: u8) Error!Action {
        switch (c) {
            '\r', '\n' => {
                v.typing = null;
                v.fresh = false;
                const n = v.count orelse 1;
                v.count = null;
                try v.searchFor(v.typed.items, t == .backward, n);
            },
            8, 0x7f => {
                if (v.typed.items.len == 0) v.giveUp() else {
                    // A whole character.
                    while (v.typed.pop()) |x| if (x & 0xc0 != 0x80) break;
                }
            },
            21 => v.typed.clearRetainingCapacity(),
            23 => {
                while (v.typed.getLastOrNull() == ' ') _ = v.typed.pop();
                while (v.typed.items.len > 0 and v.typed.getLast() != ' ') _ = v.typed.pop();
            },
            3, 7 => v.giveUp(),
            else => if (v.typed.items.len < 4096) try v.typed.append(v.a, c),
        }
        return .none;
    }

    fn giveUp(v: *View) void {
        v.typing = null;
        v.count = null;
        v.fresh = false;
    }

    const Command = enum { forward, forward_line, forward_past, back, back_line, half_down, half_up, window_down, window_up, first, last, percent, right, left, far_left, repaint, reload, follow, find, find_back, again, other_way, highlight, status, quit, next_file, previous_file, first_file, mark, go_mark, option, help };

    /// Keys in the order in which they are tried. A key that is the beginning of a
    /// longer one waits for the rest.
    const table = [_]struct { []const u8, Command }{
        .{ " ", .forward },           .{ "f", .forward },           .{ "\x06", .forward },      .{ "\x16", .forward },
        .{ "\x1b[6~", .forward },     .{ "\x1b ", .forward },       .{ "j", .forward_line },    .{ "e", .forward_line },
        .{ "\r", .forward_line },     .{ "\n", .forward_line },     .{ "\x0e", .forward_line }, .{ "\x05", .forward_line },
        .{ "\x1b[B", .forward_line }, .{ "\x1bOB", .forward_line }, .{ "J", .forward_past },    .{ "b", .back },
        .{ "\x02", .back },           .{ "\x1bv", .back },          .{ "\x1b[5~", .back },      .{ "k", .back_line },
        .{ "y", .back_line },         .{ "K", .back_line },         .{ "Y", .back_line },       .{ "\x19", .back_line },
        .{ "\x10", .back_line },      .{ "\x0b", .back_line },      .{ "\x1b[A", .back_line },  .{ "\x1bOA", .back_line },
        .{ "d", .half_down },         .{ "\x04", .half_down },      .{ "u", .half_up },         .{ "\x15", .half_up },
        .{ "z", .window_down },       .{ "w", .window_up },         .{ "g", .first },           .{ "<", .first },
        .{ "\x1b<", .first },         .{ "\x1b[H", .first },        .{ "\x1bOH", .first },      .{ "\x1b[1~", .first },
        .{ "G", .last },              .{ ">", .last },              .{ "\x1b>", .last },        .{ "\x1b[F", .last },
        .{ "\x1bOF", .last },         .{ "\x1b[4~", .last },        .{ "p", .percent },         .{ "%", .percent },
        .{ "\x1b)", .right },         .{ "\x1b[C", .right },        .{ "\x1bOC", .right },      .{ "\x1b(", .left },
        .{ "\x1b[D", .left },         .{ "\x1bOD", .left },         .{ "\x1b{", .far_left },    .{ "r", .repaint },
        .{ "\x12", .repaint },        .{ "\x0c", .repaint },        .{ "R", .reload },          .{ "F", .follow },
        .{ "/", .find },              .{ "?", .find_back },         .{ "n", .again },           .{ "N", .other_way },
        .{ "\x1bu", .highlight },     .{ "=", .status },            .{ "\x07", .status },       .{ ":f", .status },
        .{ "q", .quit },              .{ "Q", .quit },              .{ ":q", .quit },           .{ ":Q", .quit },
        .{ "ZZ", .quit },             .{ ":n", .next_file },        .{ ":p", .previous_file },  .{ ":x", .first_file },
        .{ "h", .help },              .{ "H", .help },
    };

    /// Null while more has to be typed.
    fn command(v: *View, typed: []const u8) Error!?Action {
        // Followed by any character.
        switch (typed[0]) {
            'm', '\'', '-' => |c| {
                if (typed.len < 2) return null;
                switch (c) {
                    'm' => try v.setMark(typed[1]),
                    '\'' => try v.goMark(typed[1]),
                    else => try v.toggle(typed[1]),
                }
                return .none;
            },
            else => {},
        }
        var longer = false;
        const found = for (table) |t| {
            if (std.mem.eql(u8, t[0], typed)) break t[1];
            if (std.mem.startsWith(u8, t[0], typed)) longer = true;
        } else return if (longer) null else .none;
        return try v.do(found);
    }

    fn do(v: *View, c: Command) Error!Action {
        const page = v.page orelse v.height;
        const n = v.count orelse 1;
        switch (c) {
            .forward => try v.forward(v.count orelse page, false),
            .forward_line => try v.forward(n, false),
            .forward_past => {
                v.toHead();
                try v.forward(n, true);
            },
            .back => try v.back(v.count orelse page),
            .back_line => try v.back(n),
            .half_down, .half_up => {
                if (v.count) |x| v.half = x;
                const rows = v.half orelse (v.height + 2) / 2;
                if (c == .half_down) try v.forward(rows, false) else try v.back(rows);
            },
            .window_down, .window_up => {
                if (v.count) |x| if (x > 0) {
                    v.page = x;
                };
                const rows = v.page orelse v.height;
                if (c == .window_down) try v.forward(rows, false) else try v.back(rows);
            },
            .first => try v.goLine(n),
            .last => if (v.count) |x| try v.goLine(x) else {
                try v.note(try v.d.lastLine());
                try v.goEnd();
            },
            .percent => {
                const size = try v.d.length();
                if (size == 0) {
                    try v.say("Cannot seek to that file position", .{});
                    return .none;
                }
                const at = ratio(size, @min(v.count orelse 0, 100), 100);
                const line = try v.d.lineStart(@min(at, size -| 1));
                try v.note(line);
                v.goTo(line);
            },
            .right, .left => {
                if (v.count) |x| v.shift_step = x;
                const by = v.shift_step orelse v.width / 2;
                try v.setShift(if (c == .right) v.shift +| by else v.shift -| by);
            },
            .far_left => try v.setShift(0),
            .repaint => {
                v.toHead();
                v.redraw();
            },
            .reload => {
                v.d.refresh(true);
                v.forget();
                return .repaint;
            },
            .follow => return .follow,
            .find, .find_back => {
                v.typing = if (c == .find) .forward else .backward;
                v.typed.clearRetainingCapacity();
            },
            .again => try v.search(n, v.backward, true),
            .other_way => try v.search(n, !v.backward, true),
            .highlight => {
                if (v.matcher == null) try v.say("No previous regular expression", .{});
                v.set.highlight = !v.set.highlight;
                v.highlight_off = !v.set.highlight;
                v.redraw();
            },
            .status => try v.status(),
            .quit => return .quit,
            .next_file => return .{ .go_file = .{ .by = .next, .count = n } },
            .previous_file => return .{ .go_file = .{ .by = .previous, .count = n } },
            .first_file => return .{ .go_file = .{ .by = .number, .count = n } },
            .help => try v.say("SPACE b d u j k g G  /pattern ?pattern n N  F  = -N -S -i  :n :p  q quits", .{}),
            .mark, .go_mark, .option => unreachable,
        }
        return .none;
    }

    fn goLine(v: *View, n: usize) Error!void {
        const at = if (n <= 1) 0 else (try v.d.lineNumbered(n)) orelse
            return v.say("Cannot seek to line number {d}", .{n});
        try v.note(at);
        v.goTo(at);
    }

    fn setShift(v: *View, to: usize) Error!void {
        const max = 1 << 20;
        v.shift = @min(to, max);
        v.top.row = 0;
        v.toHead();
        v.forget();
    }

    fn markIndex(c: u8) ?usize {
        return switch (c) {
            'a'...'z' => c - 'a',
            'A'...'Z' => c - 'A' + 26,
            else => null,
        };
    }

    fn setMark(v: *View, c: u8) Error!void {
        const i = markIndex(c) orelse return v.say("Invalid mark letter {c}", .{if (std.ascii.isPrint(c)) c else '?'});
        v.marks[i] = v.top;
        v.toHead();
    }

    fn goMark(v: *View, c: u8) Error!void {
        switch (c) {
            '^' => return v.goLine(1),
            '$' => {
                try v.note(try v.d.lastLine());
                return v.goEnd();
            },
            else => {},
        }
        const to = if (c == '\'') v.before orelse Place{ .line = 0, .row = 0 } else blk: {
            const i = markIndex(c) orelse return v.say("Invalid mark letter {c}", .{if (std.ascii.isPrint(c)) c else '?'});
            break :blk v.marks[i] orelse return v.say("Mark not set", .{});
        };
        try v.note(to.line);
        v.top = to;
        v.pad = 0;
        // The layout may be another one by now.
        v.top.row = @min(v.top.row, (try v.lay(v.top.line)).rows.len - 1);
    }

    fn toggle(v: *View, c: u8) Error!void {
        const at: u32 = if (v.top.row > 0) (try v.lay(v.top.line)).rows[v.top.row].at else 0;
        switch (c) {
            'N' => {
                v.set.numbers = !v.set.numbers;
                v.set.count = v.set.numbers;
                try v.say("{s}", .{if (v.set.numbers) "Constantly display line numbers" else "Don't use line numbers"});
            },
            'n' => {
                v.set.numbers = false;
                v.set.count = !v.set.count;
                try v.say("Don't use line numbers", .{});
            },
            'S' => {
                v.set.chop = !v.set.chop;
                try v.say("{s}", .{if (v.set.chop) "Chop long lines" else "Fold long lines"});
            },
            'R' => {
                v.set.colour = !v.set.colour;
                try v.say("{s}", .{if (v.set.colour) "Display ANSI sequences directly, other control characters as ^X" else "Display control characters as ^X"});
            },
            'i', 'I' => {
                const to: @TypeOf(v.set.case) = if (c == 'i') .smart else .ignore;
                v.set.case = if (v.set.case == to) .exact else to;
                try v.say("{s}", .{switch (v.set.case) {
                    .exact => "Case is significant in searches",
                    .smart => "Ignore case in searches",
                    .ignore => "Ignore case in searches and in patterns",
                }});
                // The marks on the screen follow.
                if (v.matcher != null) _ = try v.compile(v.pattern.items, v.literal);
                v.markAgain();
            },
            's' => {
                v.d.squeeze = !v.d.squeeze;
                try v.say("{s}", .{if (v.d.squeeze) "Squeeze multiple blank lines" else "Display all blank lines"});
            },
            else => return v.say("There is no {c} option", .{if (std.ascii.isPrint(c)) c else '?'}),
        }
        v.forget();
        if (c == 'S') v.top.row = 0 else try v.settle(at);
        if (v.pad > 0) v.pad = 0;
    }

    fn status(v: *View) Error!void {
        v.message.clearRetainingCapacity();
        try v.describe(&v.message, true);
        v.toHead();
    }

    /// Name, lines, bytes and percent, as far as they are known without reading on.
    fn describe(v: *View, to: *std.ArrayListUnmanaged(u8), all: bool) Error!void {
        try to.print(v.a, "{s}", .{v.name});
        if (v.files > 1 and (all or v.fresh)) try to.print(v.a, " (file {d} of {d})", .{ v.file, v.files });
        const gap: []const u8 = if (to.items.len > 0) " " else "";
        if (try v.d.atEnd(0)) {
            try to.print(v.a, "{s}byte 0/0 (END)", .{gap});
            return v.describeEnd(to, all);
        }
        const last = try v.below(v.top, v.height -| v.pad -| 1);
        const l = try v.lay(last.place.line);
        const foot = if (last.place.row + 1 < l.rows.len) last.place.line + l.rows[last.place.row + 1].at else if (try v.atEnd()) (try v.d.length()) else l.end.next;
        const size = v.d.src.length();
        // Counting lines can take long, so there is a way not to.
        if (v.set.count) try to.print(v.a, "{s}lines {d}-{d}", .{ gap, try v.d.linesBefore(v.top.line) + 1, try v.d.linesBefore(last.place.line) + 1 });
        if (v.set.count) if (size) |s| {
            const n = try v.d.linesBefore(s);
            try to.print(v.a, "/{d}", .{n + @intFromBool(s > 0 and (try v.d.bytesAt(s - 1)).len > 0 and (try v.d.bytesAt(s - 1))[0] != '\n')});
        };
        if (all or !v.set.count) {
            try to.print(v.a, "{s}byte {d}", .{ if (v.set.count) " " else gap, foot });
            if (size) |s| try to.print(v.a, "/{d}", .{s});
        }
        if (try v.atEnd()) {
            try to.appendSlice(v.a, " (END)");
            return v.describeEnd(to, all);
        }
        if (size) |s| try to.print(v.a, " {d}%", .{percent(foot, s)});
        if (v.shift > 0) try to.print(v.a, " (column {d})", .{v.shift + 1});
    }

    fn describeEnd(v: *View, to: *std.ArrayListUnmanaged(u8), all: bool) Error!void {
        const next: ?[]const u8 = if (all) null else v.next_name;
        if (next) |x| try to.print(v.a, " - Next: {s}", .{x});
        if (v.shift > 0) try to.print(v.a, "{s} (column {d})", .{ if (next == null) " " else "", v.shift + 1 });
    }

    /// a * b / c to the nearest whole number, a half to the even one, as less does.
    fn ratio(a: u64, b: u64, c: u64) u64 {
        const n = @as(u128, a) * b;
        const down = n / c;
        const rest = (n - down * c) * 2;
        return @intCast(if (rest > c or (rest == c and down % 2 == 1)) down + 1 else down);
    }

    fn percent(part: u64, all: u64) u64 {
        return ratio(part, 100, @max(all, 1));
    }

    // ── Drawing ─────────────────────────────────────────────────────────────

    /// Bring the screen up to date. Rows that did not change are left alone.
    pub fn draw(v: *View, w: *Writer) (Writer.Error || Error)!void {
        if (v.drawn.items.len != v.height) {
            v.drawn.clearRetainingCapacity();
            try v.drawn.appendNTimes(v.a, 0, v.height);
            try w.writeAll("\x1b[m");
        }
        var row: std.Io.Writer.Allocating = .init(v.a);
        defer row.deinit();
        var line_arena: std.heap.ArenaAllocator = .init(v.a);
        defer line_arena.deinit();
        var at: ?Place = if (try v.d.atEnd(0)) null else v.top;
        var current: ?Current = null;
        for (0..v.height) |y| {
            row.clearRetainingCapacity();
            if (y < v.pad) {
                if (!v.pad_blank and v.set.tildes) try row.writer.writeAll("\x1b[1m~\x1b[m");
            } else if (at) |p| {
                if (current == null or current.?.line != p.line) {
                    _ = line_arena.reset(.{ .retain_with_limit = 4 << 20 });
                    current = try v.prepare(line_arena.allocator(), p.line);
                }
                try v.drawRow(&row.writer, current.?, p.row);
                at = try v.after(p);
            } else if (v.set.tildes and !(v.pad_blank and v.pad >= v.height)) try row.writer.writeAll("\x1b[1m~\x1b[m");
            const hash = std.hash.Wyhash.hash(1, row.written()) | 1;
            if (v.drawn.items[y] == hash) continue;
            v.drawn.items[y] = hash;
            // Cleared first: after a full row that would take its last character.
            try w.print("\x1b[{d};1H\x1b[K", .{y + 1});
            try w.writeAll(row.written());
        }
        try v.drawPrompt(w);
    }

    const Current = struct { line: u64, text: []const u8, number: u64, spans: []const Span };

    /// Write the rows of a text that fits the screen one after the other, for a pager that
    /// then ends.
    pub fn dump(v: *View, w: *Writer) (Writer.Error || Error)!void {
        if (try v.d.atEnd(0)) return;
        var arena: std.heap.ArenaAllocator = .init(v.a);
        defer arena.deinit();
        var at: ?Place = v.top;
        for (0..v.height) |_| {
            const p = at orelse return;
            _ = arena.reset(.retain_capacity);
            try v.drawRow(w, try v.prepare(arena.allocator(), p.line), p.row);
            try w.writeByte('\n');
            at = try v.after(p);
        }
    }

    fn prepare(v: *View, a: Allocator, line: u64) Error!Current {
        const end = (try v.lay(line)).end;
        _ = v.scratch.reset(.{ .retain_with_limit = 4 << 20 });
        const text = try a.dupe(u8, try v.bytes(line, end.text));
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        if (v.set.highlight and !v.inverted) if (v.matcher) |m| {
            const p = try layout.plain(a, text, v.options());
            var from: usize = 0;
            while (from <= p.len and spans.items.len < 100000) {
                const s = m.find(m.ctx, p, from) orelse break;
                if (s.end > s.start) try spans.append(a, s);
                from = if (s.end > s.start) s.end else s.end + 1;
            }
        };
        return .{ .line = line, .text = text, .number = if (v.set.numbers) try v.d.linesBefore(line) + 1 else 0, .spans = spans.items };
    }

    fn drawRow(v: *View, w: *Writer, c: Current, index: usize) (Writer.Error || Error)!void {
        const l = try v.lay(c.line);
        const r = l.rows[index];
        const o = v.options();
        if (v.numbered()) {
            var b: [24]u8 = undefined;
            const digits = std.fmt.bufPrint(&b, "{d}", .{c.number}) catch "?";
            try w.splatByteAll(' ', 7 -| digits.len);
            try w.print("\x1b[1m{s}\x1b[m ", .{digits});
        }
        const last = if (index + 1 < l.rows.len) l.rows[index + 1].at else c.text.len;
        var cells: layout.Cells = .{ .line = c.text, .o = o, .i = r.at, .plain = r.plain, .style = r.style };
        var used: usize = 0;
        var skipped: usize = 0;
        var span: usize = 0;
        while (span < c.spans.len and c.spans[span].end <= r.plain) span += 1;
        var now: State = .{};
        while (cells.i < last) {
            const cell = cells.next() orelse break;
            if (cell.at >= last) break;
            if (o.chop and skipped < o.shift) {
                skipped += cell.width;
                // What is left of a wide character or a tab.
                const over = @min(skipped -| o.shift, o.width - used);
                if (over > 0 and cell.mark.odd) {
                    try now.change(w, .{ .style = cells.style, .standout = true });
                    try w.writeAll(cell.text[cell.text.len - over ..]);
                    used += over;
                } else if (over > 0) {
                    // Half of a wide character is marked, unlike part of a tab.
                    try now.change(w, .{ .standout = cell.text.len > 0 });
                    try w.splatByteAll(' ', over);
                    used += over;
                }
                continue;
            }
            const room = o.width - used;
            // The rest of a tab cut by the left edge can fill the row.
            if (room == 0 and o.chop) break;
            if (cell.width > room or (o.chop and cell.width == room and moreAfter(cells))) {
                if (o.chop) {
                    try now.change(w, .{});
                    if (cell.mark.odd and cell.text[0] != '<' and room > 1) {
                        // As much as fits of "^X" and the like.
                        try now.change(w, .{ .style = cells.style, .standout = true });
                        try w.writeAll(cell.text[0 .. room - 1]);
                        try now.change(w, .{});
                    } else if (room > 1) try w.splatByteAll(' ', room - 1);
                    try w.writeAll("\x1b[7m>\x1b[m");
                    return;
                }
                // Only a row narrower than one character comes here.
                if (used > 0) break;
            }
            while (span < c.spans.len and c.spans[span].end <= cell.plain) span += 1;
            const lit = span < c.spans.len and cell.plain + cell.plain_len > c.spans[span].start;
            try now.change(w, .{ .style = cells.style, .bold = cell.mark.bold, .under = cell.mark.under, .standout = lit != cell.mark.odd });
            if (cell.text.len == 0) {
                try w.splatByteAll(' ', @min(cell.width, room));
            } else if (cell.width <= room) {
                try w.writeAll(cell.text);
            } else if (cell.mark.odd) try w.writeAll(cell.text[0..room]);
            used += @min(cell.width, room);
        }
        try now.change(w, .{});
    }

    fn moreAfter(cells: layout.Cells) bool {
        var c = cells;
        while (c.next()) |x| if (x.width > 0) return true;
        return false;
    }

    /// Attributes that are on, so that they are sent only when they change.
    const State = struct {
        style: layout.Style = .{},
        bold: bool = false,
        under: bool = false,
        standout: bool = false,

        fn change(s: *State, w: *Writer, to: State) Writer.Error!void {
            if (s.bold == to.bold and s.under == to.under and s.standout == to.standout and std.mem.eql(u8, s.style.slice(), to.style.slice())) return;
            s.* = to;
            try w.writeAll("\x1b[");
            if (to.style.len > 0 or to.bold or to.under or to.standout) try w.writeAll("0");
            if (to.style.len > 0) try w.print(";{s}", .{to.style.slice()});
            if (to.bold) try w.writeAll(";1");
            if (to.under) try w.writeAll(";4");
            if (to.standout) try w.writeAll(";7");
            try w.writeByte('m');
        }
    };

    fn drawPrompt(v: *View, w: *Writer) (Writer.Error || Error)!void {
        try w.print("\x1b[{d};1H\x1b[K", .{v.height + 1});
        if (v.typing) |t| {
            try w.writeByte(if (t == .forward) '/' else '?');
            return v.safe(w, v.typed.items, v.width -| 2);
        }
        var b: std.ArrayListUnmanaged(u8) = .empty;
        defer b.deinit(v.a);
        if (v.message.items.len > 0) {
            try b.print(v.a, "{s}  (press RETURN)", .{v.message.items});
        } else if (v.following) {
            try b.appendSlice(v.a, "Waiting for data... (interrupt to abort)");
        } else if (v.count) |n| {
            try b.print(v.a, ":{d}", .{n});
            return v.safe(w, b.items, v.width);
        } else if (v.pending.items.len > 0) {
            const c = v.pending.items[0];
            return v.safe(w, switch (c) {
                0x1b => " ESC",
                'm' => "set mark: ",
                '\'' => "goto mark: ",
                else => v.pending.items[0..1],
            }, v.width);
        } else {
            try v.prompt(&b);
            if (b.items.len == 0) return w.writeByte(':');
        }
        try w.writeAll("\x1b[7m");
        try v.safe(w, b.items, v.width -| 1);
        try w.writeAll("\x1b[m");
    }

    fn prompt(v: *View, b: *std.ArrayListUnmanaged(u8)) Error!void {
        const end = try v.atEnd();
        switch (v.set.prompt) {
            .long => return v.describe(b, false),
            .medium => if (!end) {
                if (v.fresh) try b.print(v.a, "{s} ", .{v.name});
                if (v.d.src.length()) |s| {
                    const last = try v.below(v.top, v.height -| v.pad -| 1);
                    const l = try v.lay(last.place.line);
                    const foot = if (last.place.row + 1 < l.rows.len) last.place.line + l.rows[last.place.row + 1].at else if (try v.atEnd()) (try v.d.length()) else l.end.next;
                    try b.print(v.a, "{d}%", .{percent(foot, s)});
                }
                return;
            },
            .short => {},
        }
        if (v.fresh) {
            try b.appendSlice(v.a, v.name);
            if (v.files > 1) try b.print(v.a, " (file {d} of {d})", .{ v.file, v.files });
        }
        if (end) {
            if (b.items.len > 0) try b.append(v.a, ' ');
            try b.appendSlice(v.a, "(END)");
            if (v.next_name) |n| try b.print(v.a, " - Next: {s}", .{n});
        }
    }

    /// The end of a text that may be anything, in at most `room` columns.
    fn safe(v: *View, w: *Writer, s: []const u8, room: usize) Writer.Error!void {
        const o: layout.Options = .{ .width = room, .utf8 = v.set.utf8, .columns = v.set.columns };
        var total: usize = 0;
        var all: layout.Cells = .{ .line = s, .o = o };
        while (all.next()) |c| total += c.width;
        var cells: layout.Cells = .{ .line = s, .o = o };
        while (cells.next()) |c| {
            if (total <= room) try w.writeAll(if (c.text.len == 0) " " else c.text) else total -= c.width;
        }
    }
};

test {
    _ = @import("tests.zig");
}
