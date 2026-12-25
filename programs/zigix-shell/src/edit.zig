//! The line editor: Emacs keys, history, incremental search, completion. It sees bytes and
//! writes bytes; what they come from and go to is the embedder's.
const std = @import("std");
const pattern = @import("pattern.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ Interrupted, Failed, OutOfMemory };

pub const Completions = struct {
    /// Where in the line the completed word begins.
    from: usize,
    /// Whole words, ready to stand in the line.
    list: []const []const u8,
};

pub const Host = struct {
    ctx: *anyopaque,
    /// The next byte, or null when none came within `ms`. Waiting for ever (-1), null means
    /// that something else has written to the terminal.
    read: *const fn (*anyopaque, i32) Error!?u8,
    write: *const fn (*anyopaque, []const u8) void,
    /// 0 if it is not known.
    columns: *const fn (*anyopaque) u16,
    rawMode: *const fn (*anyopaque, bool) void,
    /// The entry this many before the last one.
    history: *const fn (*anyopaque, usize) ?[]const u8,
    complete: *const fn (*anyopaque, Allocator, []const u8, usize) Error!Completions,
};

const max_line = 1 << 20;
const max_kill = 1 << 16;

const Key = union(enum) {
    char: u8,
    up,
    down,
    left,
    right,
    home,
    end,
    delete,
    word_left,
    word_right,
    meta: u8,
    paste,
    none,
};

pub const Editor = struct {
    gpa: Allocator,
    host: Host,
    utf8: bool = false,
    /// Ask the terminal to mark what is pasted.
    paste: bool = false,

    line: std.ArrayList(u8) = .empty,
    at: usize = 0,
    killed: std.ArrayList(u8) = .empty,
    prompt: []const u8 = "",
    /// Row of the cursor below the row the prompt is on.
    row: usize = 0,
    /// How far back in the history the line is from; 0 is the new line, kept in `draft`.
    back: usize = 0,
    draft: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    last_tab: bool = false,

    pub fn deinit(e: *Editor) void {
        e.line.deinit(e.gpa);
        e.killed.deinit(e.gpa);
        e.draft.deinit(e.gpa);
        e.out.deinit(e.gpa);
    }

    /// One line without its newline, or null at the end of input. It is good until the next.
    pub fn readLine(e: *Editor, prompt: []const u8) Error!?[]const u8 {
        e.line.clearRetainingCapacity();
        e.draft.clearRetainingCapacity();
        e.at = 0;
        e.back = 0;
        e.row = 0;
        e.last_tab = false;
        // Only the prompt's last line is drawn again.
        const cut = if (std.mem.lastIndexOfScalar(u8, prompt, '\n')) |n| n + 1 else 0;
        e.prompt = prompt[cut..];
        e.host.rawMode(e.host.ctx, true);
        defer e.host.rawMode(e.host.ctx, false);
        if (e.paste) e.host.write(e.host.ctx, "\x1b[?2004h");
        defer if (e.paste) e.host.write(e.host.ctx, "\x1b[?2004l");
        e.host.write(e.host.ctx, prompt[0..cut]);
        try e.draw();
        while (true) {
            const k = try e.key();
            const tab = e.last_tab;
            e.last_tab = false;
            switch (k) {
                .char => |c| switch (c) {
                    '\r', '\n' => {
                        try e.leave("");
                        return e.line.items;
                    },
                    3 => {
                        try e.leave("^C");
                        return error.Interrupted;
                    },
                    4 => {
                        if (e.line.items.len == 0) return null;
                        try e.remove(e.at, e.next(e.at), false);
                    },
                    1 => try e.move(0),
                    5 => try e.move(e.line.items.len),
                    2 => try e.move(e.before(e.at)),
                    6 => try e.move(e.next(e.at)),
                    8, 127 => try e.remove(e.before(e.at), e.at, false),
                    9 => {
                        try e.complete(tab);
                        e.last_tab = true;
                    },
                    11 => try e.remove(e.at, e.line.items.len, true),
                    21 => try e.remove(0, e.at, true),
                    23 => {
                        var i = e.at;
                        while (i > 0 and std.ascii.isWhitespace(e.line.items[i - 1])) i -= 1;
                        while (i > 0 and !std.ascii.isWhitespace(e.line.items[i - 1])) i -= 1;
                        try e.remove(i, e.at, true);
                    },
                    25 => try e.insert(e.killed.items),
                    12 => {
                        e.host.write(e.host.ctx, "\x1b[H\x1b[2J");
                        e.row = 0;
                        try e.draw();
                    },
                    14 => try e.recall(false),
                    16 => try e.recall(true),
                    18 => if (try e.search()) {
                        try e.leave("");
                        return e.line.items;
                    },
                    20 => try e.swap(),
                    22 => if (try e.host.read(e.host.ctx, -1)) |x| try e.insert(&.{x}),
                    else => if (c >= 0xC0 and e.utf8) try e.character(c) else if (c >= ' ') try e.typed(c),
                },
                .up => try e.recall(true),
                .down => try e.recall(false),
                .left => try e.move(e.before(e.at)),
                .right => try e.move(e.next(e.at)),
                .home => try e.move(0),
                .end => try e.move(e.line.items.len),
                .delete => try e.remove(e.at, e.next(e.at), false),
                .word_left => try e.move(e.wordBefore()),
                .word_right => try e.move(e.wordAfter()),
                .meta => |c| switch (c) {
                    'b' => try e.move(e.wordBefore()),
                    'f' => try e.move(e.wordAfter()),
                    'd' => try e.remove(e.at, e.wordAfter(), true),
                    8, 127 => try e.remove(e.wordBefore(), e.at, true),
                    '.', '_' => try e.lastWord(),
                    else => {},
                },
                .paste => try e.pasted(),
                .none => {},
            }
        }
    }

    /// The bytes of a key pressed come together; an Escape alone is followed by nothing.
    const key_gap = 50;

    fn key(e: *Editor) Error!Key {
        const c = try e.host.read(e.host.ctx, -1) orelse {
            e.row = 0;
            try e.draw();
            return .none;
        };
        if (c != 0x1b) return .{ .char = c };
        const a = try e.host.read(e.host.ctx, key_gap) orelse return .none;
        if (a != '[' and a != 'O') return .{ .meta = a };
        var numbers: [2]u32 = .{ 0, 0 };
        var n: usize = 0;
        for (0..16) |_| {
            const b = try e.host.read(e.host.ctx, key_gap) orelse return .none;
            switch (b) {
                '0'...'9' => if (n < 2) {
                    numbers[n] = numbers[n] *| 10 +| (b - '0');
                },
                ';' => n += 1,
                0x40...0x7E => {
                    const with_modifier = numbers[1] > 1;
                    return switch (b) {
                        'A' => .up,
                        'B' => .down,
                        'C' => if (with_modifier) .word_right else .right,
                        'D' => if (with_modifier) .word_left else .left,
                        'H' => .home,
                        'F' => .end,
                        '~' => switch (numbers[0]) {
                            1, 7 => .home,
                            4, 8 => .end,
                            3 => .delete,
                            200 => .paste,
                            else => .none,
                        },
                        else => .none,
                    };
                },
                else => {},
            }
        }
        return .none;
    }

    fn pasted(e: *Editor) Error!void {
        const ending = "\x1b[201~";
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(e.gpa);
        while (!std.mem.endsWith(u8, text.items, ending)) {
            const c = try e.host.read(e.host.ctx, 2000) orelse break;
            if (text.items.len >= max_line) break;
            // Terminals send Enter for a pasted newline.
            try text.append(e.gpa, if (c == '\r') '\n' else c);
        }
        const t = if (std.mem.endsWith(u8, text.items, ending)) text.items[0 .. text.items.len - ending.len] else text.items;
        try e.insert(t);
    }

    // ---- Characters ----

    fn next(e: *Editor, i: usize) usize {
        const s = e.line.items;
        if (i >= s.len) return s.len;
        var j = i + pattern.decode(s[i..], e.utf8).len;
        // A combining mark goes with what it stands on.
        while (j < s.len) {
            const d = pattern.decode(s[j..], e.utf8);
            if (d.cp < 0x300 or width(d.cp) != 0) break;
            j += d.len;
        }
        return j;
    }

    fn before(e: *Editor, i: usize) usize {
        var j: usize = 0;
        while (j < i) {
            const n = e.next(j);
            if (n >= i) return j;
            j = n;
        }
        return 0;
    }

    fn wordBefore(e: *Editor) usize {
        const s = e.line.items;
        var i = e.at;
        while (i > 0 and !wordChar(s[i - 1])) i -= 1;
        while (i > 0 and wordChar(s[i - 1])) i -= 1;
        return i;
    }

    fn wordAfter(e: *Editor) usize {
        const s = e.line.items;
        var i = e.at;
        while (i < s.len and !wordChar(s[i])) i += 1;
        while (i < s.len and wordChar(s[i])) i += 1;
        return i;
    }

    fn wordChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }

    // ---- Changes ----

    fn typed(e: *Editor, c: u8) Error!void {
        const plain = c < 0x7F and e.at == e.line.items.len;
        if (e.line.items.len >= max_line) return;
        try e.line.insert(e.gpa, e.at, c);
        e.at += 1;
        if (!plain) return e.draw();
        // At the end of the line, away from the margin, the character alone will do.
        const cols = e.host.columns(e.host.ctx);
        if (cols != 0 and e.place(e.line.items, e.place(e.prompt, .{}, cols), cols).col == cols) return e.draw();
        e.host.write(e.host.ctx, &.{c});
    }

    /// A character of several bytes goes in whole.
    fn character(e: *Editor, first: u8) Error!void {
        var b: [4]u8 = .{ first, 0, 0, 0 };
        const n = std.unicode.utf8ByteSequenceLength(first) catch 1;
        var k: usize = 1;
        while (k < n) : (k += 1) b[k] = try e.host.read(e.host.ctx, key_gap) orelse break;
        try e.insert(b[0..k]);
    }

    fn insert(e: *Editor, text: []const u8) Error!void {
        if (text.len > max_line - @min(max_line, e.line.items.len)) return;
        try e.line.insertSlice(e.gpa, e.at, text);
        e.at += text.len;
        try e.draw();
    }

    fn remove(e: *Editor, from: usize, to: usize, keep: bool) Error!void {
        if (from >= to) return;
        if (keep) {
            e.killed.clearRetainingCapacity();
            try e.killed.appendSlice(e.gpa, e.line.items[from..@min(to, from + max_kill)]);
        }
        e.line.replaceRangeAssumeCapacity(from, to - from, "");
        e.at = from;
        try e.draw();
    }

    fn move(e: *Editor, to: usize) Error!void {
        if (to == e.at) return;
        e.at = to;
        try e.draw();
    }

    fn swap(e: *Editor) Error!void {
        const s = e.line.items;
        const mid = if (e.at == s.len) e.before(e.at) else e.at;
        if (mid == 0 or s.len == 0) return;
        const a = e.before(mid);
        const b = e.next(mid);
        std.mem.rotate(u8, s[a..b], mid - a);
        e.at = b;
        try e.draw();
    }

    fn set(e: *Editor, text: []const u8) Error!void {
        e.line.clearRetainingCapacity();
        try e.line.appendSlice(e.gpa, text[0..@min(text.len, max_line)]);
        e.at = e.line.items.len;
    }

    fn recall(e: *Editor, older: bool) Error!void {
        if (older) {
            const text = e.host.history(e.host.ctx, e.back) orelse return;
            if (e.back == 0) {
                e.draft.clearRetainingCapacity();
                try e.draft.appendSlice(e.gpa, e.line.items);
            }
            e.back += 1;
            try e.set(text);
        } else {
            if (e.back == 0) return;
            e.back -= 1;
            try e.set(if (e.back == 0) e.draft.items else e.host.history(e.host.ctx, e.back - 1) orelse "");
        }
        try e.draw();
    }

    fn lastWord(e: *Editor) Error!void {
        const s = std.mem.trimEnd(u8, e.host.history(e.host.ctx, 0) orelse return, " \t\n");
        const from = if (std.mem.lastIndexOfAny(u8, s, " \t\n")) |n| n + 1 else 0;
        try e.insert(s[from..]);
    }

    /// Ctrl-R: the latest command that holds what is typed. True to run it at once.
    fn search(e: *Editor) Error!bool {
        const prompt = e.prompt;
        defer e.prompt = prompt;
        const before_text = try e.gpa.dupe(u8, e.line.items);
        defer e.gpa.free(before_text);
        const before_at = e.at;
        var what: std.ArrayList(u8) = .empty;
        defer what.deinit(e.gpa);
        var shown: std.ArrayList(u8) = .empty;
        defer shown.deinit(e.gpa);
        var hit: usize = 0;
        while (true) {
            shown.clearRetainingCapacity();
            try shown.print(e.gpa, "(search)`{s}': ", .{what.items});
            e.prompt = shown.items;
            try e.draw();
            const c = switch (try e.key()) {
                .char => |c| c,
                else => {
                    e.prompt = prompt;
                    try e.draw();
                    return false;
                },
            };
            var from = hit;
            switch (c) {
                '\r', '\n' => {
                    e.prompt = prompt;
                    try e.draw();
                    return true;
                },
                3, 7 => {
                    try e.set(before_text);
                    e.at = before_at;
                    e.prompt = prompt;
                    try e.draw();
                    return false;
                },
                18 => from = hit + 1,
                8, 127 => {
                    if (what.items.len > 0) what.shrinkRetainingCapacity(what.items.len - pattern.decode(what.items[lastStart(what.items, e.utf8)..], e.utf8).len);
                    from = 0;
                },
                else => {
                    if (c < ' ') {
                        e.prompt = prompt;
                        try e.draw();
                        return false;
                    }
                    if (what.items.len < 256) try what.append(e.gpa, c);
                },
            }
            if (what.items.len == 0) continue;
            var i = from;
            while (e.host.history(e.host.ctx, i)) |text| : (i += 1) {
                const at = std.mem.indexOf(u8, text, what.items) orelse continue;
                hit = i;
                try e.set(text);
                e.at = @min(at, e.line.items.len);
                break;
            } else e.host.write(e.host.ctx, "\x07");
        }
    }

    fn lastStart(s: []const u8, utf8: bool) usize {
        var i: usize = 0;
        while (true) {
            const n = i + pattern.decode(s[i..], utf8).len;
            if (n >= s.len) return i;
            i = n;
        }
    }

    // ---- Completion ----

    fn complete(e: *Editor, again: bool) Error!void {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const c = try e.host.complete(e.host.ctx, arena.allocator(), e.line.items, e.at);
        if (c.list.len == 0) return e.host.write(e.host.ctx, "\x07");
        var common = c.list[0];
        for (c.list[1..]) |s| {
            var n: usize = 0;
            while (n < common.len and n < s.len and common[n] == s[n]) n += 1;
            common = common[0..n];
        }
        // Not half a character, nor half an escape.
        while (common.len > 0 and common.len < c.list[0].len and c.list[0][common.len] & 0xC0 == 0x80) common = common[0 .. common.len - 1];
        if (common.len > 0 and common[common.len - 1] == '\\' and c.list.len > 1) common = common[0 .. common.len - 1];
        const have = e.line.items[c.from..e.at];
        if (common.len > have.len or (c.list.len == 1 and !std.mem.eql(u8, common, have))) {
            try e.line.replaceRange(e.gpa, c.from, have.len, common);
            e.at = c.from + common.len;
            return e.draw();
        }
        if (c.list.len == 1) return;
        if (!again) return e.host.write(e.host.ctx, "\x07");
        try e.showList(c.list);
    }

    fn showList(e: *Editor, all: []const []const u8) Error!void {
        const at = e.at;
        e.at = e.line.items.len;
        try e.draw();
        e.at = at;
        var wide: usize = 0;
        const names = all[0..@min(all.len, 200)];
        for (names) |s| wide = @max(wide, e.measure(short(s)));
        const cols = e.host.columns(e.host.ctx);
        const per = @max(1, (if (cols == 0) 80 else cols) / (wide + 2));
        const rows = (names.len + per - 1) / per;
        e.out.clearRetainingCapacity();
        try e.out.appendSlice(e.gpa, "\r\n");
        for (0..rows) |r| {
            var i = r;
            while (i < names.len) : (i += rows) {
                const s = short(names[i]);
                try e.show(s);
                if (i + rows < names.len) try e.out.appendNTimes(e.gpa, ' ', wide + 2 - e.measure(s));
            }
            try e.out.appendSlice(e.gpa, "\r\n");
        }
        if (names.len < all.len) try e.out.print(e.gpa, "({d} more)\r\n", .{all.len - names.len});
        e.host.write(e.host.ctx, e.out.items);
        e.row = 0;
        try e.draw();
    }

    /// The last part of a pathname is enough to tell them apart.
    fn short(s: []const u8) []const u8 {
        const t = std.mem.trimEnd(u8, s, " ");
        const body = std.mem.trimEnd(u8, t, "/");
        const n = std.mem.lastIndexOfScalar(u8, body, '/') orelse return t;
        return t[n + 1 ..];
    }

    // ---- Drawing ----

    /// Columns a character takes: none for a combining mark, two for the wide scripts.
    fn width(cp: u21) usize {
        return switch (cp) {
            0x300...0x36F, 0x483...0x489, 0x591...0x5BD, 0x610...0x61A, 0x64B...0x65F, 0x200B...0x200F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE00...0xFE0F, 0xFE20...0xFE2F => 0,
            0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD => 2,
            else => 1,
        };
    }

    fn measure(e: *Editor, s: []const u8) usize {
        return e.place(s, .{}, 0).col;
    }

    const Pos = struct { row: usize = 0, col: usize = 0 };

    /// Where the cursor is after a text that began at `from`. A wide character that does not
    /// fit goes to the next row whole.
    fn place(e: *Editor, s: []const u8, from: Pos, cols: usize) Pos {
        var p = from;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == 0x1b and s.ptr == e.prompt.ptr) {
                i += sequence(s[i..]);
                continue;
            }
            const d = pattern.decode(s[i..], e.utf8);
            i += d.len;
            const two = d.cp < ' ' or d.cp == 0x7F;
            const w: usize = if (two or d.cp >= 0x110000 or (d.cp >= 0x80 and d.cp < 0xA0)) 1 else width(d.cp);
            for (0..if (two) @as(usize, 2) else 1) |_| {
                if (cols >= 2 and p.col + w > cols) p = .{ .row = p.row + 1 };
                p.col += w;
            }
        }
        return p;
    }

    fn sequence(s: []const u8) usize {
        if (s.len < 2) return s.len;
        if (s[1] == ']') {
            const e = std.mem.indexOfScalar(u8, s, 7) orelse return s.len;
            return e + 1;
        }
        if (s[1] != '[') return 2;
        for (s[2..], 2..) |c, i| if (c >= 0x40 and c <= 0x7E) return i + 1;
        return s.len;
    }

    /// Text with control characters as ^X, so that none of them acts.
    fn show(e: *Editor, s: []const u8) Error!void {
        var i: usize = 0;
        while (i < s.len) {
            const d = pattern.decode(s[i..], e.utf8);
            if (d.cp < ' ' or d.cp == 0x7F) {
                try e.out.appendSlice(e.gpa, &.{ '^', @as(u8, @intCast(d.cp)) ^ 0x40 });
            } else if (d.cp >= 0x110000 or (d.cp >= 0x80 and d.cp < 0xA0)) {
                try e.out.append(e.gpa, '?');
            } else try e.out.appendSlice(e.gpa, s[i..][0..d.len]);
            i += d.len;
        }
    }

    /// Draw the prompt and the line, and put the cursor where it belongs.
    fn draw(e: *Editor) Error!void {
        const cols: usize = e.host.columns(e.host.ctx);
        e.out.clearRetainingCapacity();
        if (e.row > 0) try e.out.print(e.gpa, "\x1b[{d}A", .{e.row});
        // Cleared first: a wide character that wraps leaves the cell at the margin alone.
        try e.out.appendSlice(e.gpa, "\r\x1b[J");
        try e.out.appendSlice(e.gpa, e.prompt);
        try e.show(e.line.items);
        const start = e.place(e.prompt, .{}, cols);
        var end = e.place(e.line.items, start, cols);
        var here = e.place(e.line.items[0..e.at], start, cols);
        // At the margin the cursor hangs on the last column until something is written.
        if (cols != 0 and end.col == cols) {
            try e.out.appendSlice(e.gpa, "\r\n");
            end = .{ .row = end.row + 1 };
        }
        if (cols != 0 and here.col == cols) here = .{ .row = here.row + 1 };
        if (end.row > here.row) try e.out.print(e.gpa, "\x1b[{d}A", .{end.row - here.row});
        if (end.row != here.row or end.col != here.col) {
            try e.out.append(e.gpa, '\r');
            if (here.col > 0) try e.out.print(e.gpa, "\x1b[{d}C", .{here.col});
        }
        e.row = here.row;
        e.host.write(e.host.ctx, e.out.items);
    }

    /// Leave the line as it is and go below it.
    fn leave(e: *Editor, mark: []const u8) Error!void {
        if (e.at != e.line.items.len) {
            e.at = e.line.items.len;
            try e.draw();
        }
        e.host.write(e.host.ctx, mark);
        e.host.write(e.host.ctx, "\r\n");
    }
};
