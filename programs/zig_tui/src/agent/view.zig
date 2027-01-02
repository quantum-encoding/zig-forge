//! Laying the transcript out into styled lines for a given width, and the pieces drawn
//! around it: the status footer, boxes, and text clipped to a width.
//!
//! Prose wraps at word boundaries; fenced code (```) wraps hard and keeps its spaces; a
//! word wider than the line is split between characters, never inside a wide one.

const std = @import("std");
const core = @import("../core/core.zig");
const tr = @import("transcript.zig");
const ev = @import("event.zig");

const Style = core.Style;
const Color = core.Color;
const Buffer = core.Buffer;
const width = core.width;

pub const theme = struct {
    pub const plain: Style = .{};
    pub const dim: Style = .{ .attrs = .{ .dim = true } };
    pub const user_mark: Style = .{ .fg = .{ .ansi = 12 }, .attrs = .{ .bold = true } };
    pub const user_text: Style = .{ .attrs = .{ .bold = true } };
    pub const code: Style = .{ .fg = .{ .ansi = 6 } };
    pub const code_gutter: Style = .{ .fg = .{ .ansi = 8 } };
    pub const inline_code: Style = .{ .fg = .{ .ansi = 6 } };
    pub const bold: Style = .{ .attrs = .{ .bold = true } };
    pub const thinking: Style = .{ .fg = .{ .ansi = 8 }, .attrs = .{ .italic = true } };
    pub const tool_name: Style = .{ .attrs = .{ .bold = true } };
    pub const ok: Style = .{ .fg = .{ .ansi = 2 } };
    pub const running: Style = .{ .fg = .{ .ansi = 3 } };
    pub const warn: Style = .{ .fg = .{ .ansi = 3 } };
    pub const bad: Style = .{ .fg = .{ .ansi = 1 } };
    pub const steer: Style = .{ .fg = .{ .ansi = 5 } };
    pub const result: Style = .{ .fg = .{ .ansi = 8 } };
    pub const tier_ro: Style = .{ .fg = .{ .ansi = 0 }, .bg = .{ .ansi = 6 } };
    pub const tier_rw: Style = .{ .fg = .{ .ansi = 0 }, .bg = .{ .ansi = 3 } };
    pub const tier_auto: Style = .{ .fg = .{ .ansi = 15 }, .bg = .{ .ansi = 1 } };
    pub const button: Style = .{ .attrs = .{ .bold = true } };
    pub const button_on: Style = .{ .attrs = .{ .bold = true, .reverse = true } };
    pub const frame: Style = .{ .fg = .{ .ansi = 3 } };
    pub const picker_frame: Style = .{ .fg = .{ .ansi = 12 } };
    pub const selected: Style = .{ .attrs = .{ .reverse = true } };
};

pub const Span = struct { text: []const u8, style: Style };
pub const Line = struct { spans: []const Span };

pub const Options = struct {
    thinking_collapsed: bool = false,
    /// Result lines shown under a tool card before "… N more lines".
    result_lines: usize = 6,
};

/// Builds wrapped lines from styled text.
const Wrapper = struct {
    arena: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(Line),
    cols: usize,
    first: []const Span,
    rest: []const Span,
    cur: std.ArrayListUnmanaged(Span) = .empty,
    col: usize = 0,
    started: bool = false,
    /// Only spaces since the line began (after the prefix): leading spaces are dropped
    /// when a line was wrapped, kept when the text itself starts the line with them.
    soft_break: bool = false,
    /// Spans of the current line that are its prefix (never trimmed).
    prefix_spans: usize = 0,

    fn begin(self: *Wrapper) !void {
        const prefix = if (self.started) self.rest else self.first;
        self.started = true;
        self.cur = .empty;
        self.col = 0;
        for (prefix) |s| {
            try self.cur.append(self.arena, s);
            self.col += width.stringWidth(s.text);
        }
        self.prefix_spans = prefix.len;
    }

    fn flush(self: *Wrapper) !void {
        try self.out.append(self.arena, .{ .spans = try self.cur.toOwnedSlice(self.arena) });
        self.cur = .empty;
    }

    fn push(self: *Wrapper, text: []const u8, style: Style) !void {
        if (text.len == 0) return;
        if (self.cur.items.len > 0) {
            const last = &self.cur.items[self.cur.items.len - 1];
            if (last.style.eql(style) and last.text.ptr + last.text.len == text.ptr) {
                last.text = last.text.ptr[0 .. last.text.len + text.len];
                self.col += width.stringWidth(text);
                return;
            }
        }
        try self.cur.append(self.arena, .{ .text = text, .style = style });
        self.col += width.stringWidth(text);
    }

    /// Word-wrapped text. '\n' ends a line.
    fn words(self: *Wrapper, text: []const u8, style: Style) !void {
        if (!self.started) try self.begin();
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\n') {
                try self.flush();
                try self.begin();
                self.soft_break = false;
                i += 1;
                continue;
            }
            // A run of spaces or of non-spaces.
            const space = text[i] == ' ';
            var j = i;
            while (j < text.len and text[j] != '\n' and (text[j] == ' ') == space) j += 1;
            const tok = text[i..j];
            const w = width.stringWidth(tok);
            if (space) {
                if (self.soft_break) {
                    i = j;
                    continue;
                }
                if (self.col + w > self.cols) {
                    try self.flush();
                    try self.begin();
                    self.soft_break = true;
                } else {
                    try self.push(tok, style);
                }
                i = j;
                continue;
            }
            self.soft_break = false;
            if (self.col + w > self.cols and self.col > self.prefixWidth()) {
                self.dropTrailingSpaces();
                try self.flush();
                try self.begin();
            }
            if (self.col + w > self.cols) {
                try self.chars(tok, style);
            } else {
                try self.push(tok, style);
            }
            i = j;
        }
    }

    /// A line broken between words does not keep the spaces before the break.
    fn dropTrailingSpaces(self: *Wrapper) void {
        while (self.cur.items.len > self.prefix_spans) {
            const last = &self.cur.items[self.cur.items.len - 1];
            const kept = std.mem.trimEnd(u8, last.text, " ");
            self.col -= last.text.len - kept.len;
            if (kept.len > 0) {
                last.text = kept;
                return;
            }
            _ = self.cur.pop();
        }
    }

    fn prefixWidth(self: *const Wrapper) usize {
        var w: usize = 0;
        for (if (self.started) self.rest else self.first) |s| w += width.stringWidth(s.text);
        return w;
    }

    /// Hard-wrapped text: split between characters, '\n' ends a line, tabs are 4 spaces.
    fn chars(self: *Wrapper, text: []const u8, style: Style) !void {
        if (!self.started) try self.begin();
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\n') {
                try self.flush();
                try self.begin();
                i += 1;
                continue;
            }
            if (text[i] == '\t') {
                var k: usize = 0;
                while (k < 4) : (k += 1) {
                    if (self.col + 1 > self.cols) {
                        try self.flush();
                        try self.begin();
                    }
                    try self.push("    "[0..1], style);
                }
                i += 1;
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const stop = @min(i + n, text.len);
            const cp = std.unicode.utf8Decode(text[i..stop]) catch 0xFFFD;
            const w: usize = width.charWidth(cp);
            if (w > 0 and self.col + w > self.cols and self.col > self.prefixWidth()) {
                try self.flush();
                try self.begin();
            }
            try self.push(text[i..stop], style);
            i = stop;
        }
    }

    fn end(self: *Wrapper) !void {
        if (!self.started) try self.begin();
        try self.flush();
    }
};

fn wrapper(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(Line), cols: usize, first: []const Span, rest: []const Span) Wrapper {
    return .{ .arena = arena, .out = out, .cols = @max(cols, 4), .first = first, .rest = rest };
}

fn spans(arena: std.mem.Allocator, list: []const Span) ![]const Span {
    return arena.dupe(Span, list);
}

/// Prose with `inline code` and **bold**, word-wrapped.
fn prose(w: *Wrapper, line: []const u8, base: Style) !void {
    var i: usize = 0;
    var start: usize = 0;
    const style = base;
    while (i < line.len) {
        if (line[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, line, i + 1, '`')) |close| {
                try w.words(line[start..i], style);
                try w.words(line[i + 1 .. close], theme.inline_code);
                i = close + 1;
                start = i;
                continue;
            }
        }
        if (i + 1 < line.len and line[i] == '*' and line[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, line, i + 2, "**")) |close| {
                try w.words(line[start..i], style);
                try w.words(line[i + 2 .. close], theme.bold);
                i = close + 2;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    try w.words(line[start..], style);
}

/// Assistant text: fenced code blocks hard-wrapped with a gutter, the rest as prose.
fn assistant(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(Line), cols: usize, text: []const u8) !void {
    const indent = try spans(arena, &.{.{ .text = "  ", .style = theme.plain }});
    const gutter = try spans(arena, &.{.{ .text = "  \u{2502} ", .style = theme.code_gutter }});
    var in_code = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_code = !in_code;
            const lang = std.mem.trim(u8, trimmed[3..], " ");
            var w = wrapper(arena, out, cols, indent, indent);
            if (in_code) {
                try w.chars(if (lang.len > 0) lang else "code", theme.code_gutter);
            } else {
                try w.chars("\u{2500}\u{2500}", theme.code_gutter);
            }
            try w.end();
            continue;
        }
        if (in_code) {
            var w = wrapper(arena, out, cols, gutter, gutter);
            try w.chars(line, theme.code);
            try w.end();
        } else {
            var w = wrapper(arena, out, cols, indent, indent);
            const heading = std.mem.startsWith(u8, trimmed, "#");
            try prose(&w, line, if (heading) theme.bold else theme.plain);
            try w.end();
        }
    }
}

fn countLines(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 1 + std.mem.count(u8, s, "\n");
    if (s[s.len - 1] == '\n') n -= 1;
    return n;
}

const Todo = struct { content: []const u8, status: []const u8 };

/// The list a `todo_write` call carries, unless the call failed or never ran.
fn todosOf(arena: std.mem.Allocator, t: *const tr.Tool) ?[]const Todo {
    if (!std.mem.eql(u8, t.name, "todo_write")) return null;
    switch (t.state) {
        .executing, .done, .allowed => {},
        else => return null,
    }
    const v = std.json.parseFromSliceLeaky(struct { todos: []const Todo }, arena, t.input orelse return null, .{ .ignore_unknown_fields = true }) catch return null;
    return v.todos;
}

/// The tasks a `helper` call hands out.
fn tasksOf(arena: std.mem.Allocator, t: *const tr.Tool) ?[]const []const u8 {
    if (!std.mem.eql(u8, t.name, "helper")) return null;
    const v = std.json.parseFromSliceLeaky(struct { tasks: []const []const u8 }, arena, t.input orelse return null, .{ .ignore_unknown_fields = true }) catch return null;
    return v.tasks;
}

/// The task list: how far it is, and, for the latest list only, every task. The marks are ASCII:
/// a console without symbols draws every other one as the same box.
fn taskList(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(Line), cols: usize, todos: []const Todo, latest: bool) !void {
    const sub = try spans(arena, &.{.{ .text = "        ", .style = theme.plain }});
    var done: usize = 0;
    for (todos) |x| {
        if (std.mem.eql(u8, x.status, "completed")) done += 1;
    }
    var h = wrapper(arena, out, cols, try spans(arena, &.{.{ .text = "  \u{25CF} ", .style = theme.ok }}), sub);
    try h.words("Tasks", theme.tool_name);
    try h.words(try std.fmt.allocPrint(arena, " {d}/{d} done", .{ done, todos.len }), theme.dim);
    try h.end();
    if (!latest) return;
    for (todos) |x| {
        const mark: Span, const style: Style = if (std.mem.eql(u8, x.status, "completed"))
            .{ .{ .text = "    [x] ", .style = theme.ok }, theme.dim }
        else if (std.mem.eql(u8, x.status, "in_progress"))
            .{ .{ .text = "    [>] ", .style = theme.running }, theme.tool_name }
        else
            .{ .{ .text = "    [ ] ", .style = theme.dim }, theme.plain };
        var w = wrapper(arena, out, cols, try spans(arena, &.{mark}), sub);
        try w.words(try expandTabs(arena, x.content), style);
        try w.end();
    }
}

fn toolCard(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(Line), cols: usize, t: *const tr.Tool, opts: Options) !void {
    const mark: Span = switch (t.state) {
        .streaming => .{ .text = "  \u{25CB} ", .style = theme.dim },
        .executing => .{ .text = "  \u{25CF} ", .style = theme.running },
        .staged, .client => .{ .text = "  ? ", .style = theme.warn },
        .done, .allowed => .{ .text = "  \u{25CF} ", .style = if (t.exit_status != null and t.exit_status.? != 0) theme.bad else theme.ok },
        .failed => .{ .text = "  \u{25CF} ", .style = theme.bad },
        .denied => .{ .text = "  \u{2717} ", .style = theme.bad },
        .not_run => .{ .text = "  \u{25CB} ", .style = theme.bad },
    };
    const sub = try spans(arena, &.{.{ .text = "    ", .style = theme.plain }});

    // Header: name, then what it acts on.
    {
        var w = wrapper(arena, out, cols, try spans(arena, &.{mark}), sub);
        try w.words(t.name, theme.tool_name);
        if (t.command == null) {
            if (t.path) |p| {
                try w.words(" ", theme.plain);
                try w.words(p, theme.dim);
            } else if (t.input) |inp| {
                if (tasksOf(arena, t)) |tasks| {
                    try w.words(try std.fmt.allocPrint(arena, " {d} {s}", .{ tasks.len, if (tasks.len == 1) "task" else "tasks" }), theme.dim);
                } else if (inp.len > 2) {
                    try w.words(" ", theme.plain);
                    try w.chars(clip(inp, 60), theme.dim);
                }
            }
        } else if (t.input) |inp| {
            const kind = if (std.mem.indexOf(u8, inp, "\"pipeline\"") != null) " pipeline" else if (std.mem.indexOf(u8, inp, "\"argv\"") != null) " argv" else "";
            try w.words(kind, theme.dim);
        }
        try w.end();
    }
    if (tasksOf(arena, t)) |tasks| for (tasks, 1..) |task, n| {
        const line = std.mem.trim(u8, task, " \t\r\n");
        const end = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
        const shown = clip(line[0..end], 160);
        var w = wrapper(arena, out, cols, try spans(arena, &.{.{ .text = try std.fmt.allocPrint(arena, "    {d} ", .{n}), .style = theme.dim }}), try spans(arena, &.{.{ .text = "      ", .style = theme.plain }}));
        try w.words(try expandTabs(arena, shown), theme.plain);
        if (shown.len < line.len) try w.words(" \u{2026}", theme.dim);
        try w.end();
    };
    if (t.command) |cmd| {
        var w = wrapper(arena, out, cols, try spans(arena, &.{.{ .text = "    $ ", .style = theme.dim }}), try spans(arena, &.{.{ .text = "      ", .style = theme.plain }}));
        try w.chars(cmd, theme.plain);
        try w.end();
    }
    switch (t.state) {
        .streaming => {
            var w = wrapper(arena, out, cols, sub, sub);
            const s = try std.fmt.allocPrint(arena, "receiving input, {d} chars", .{t.chars});
            try w.words(s, theme.dim);
            try w.end();
        },
        .executing => {
            var w = wrapper(arena, out, cols, sub, sub);
            try w.words("running", theme.running);
            try w.end();
        },
        .staged => {
            if (t.description) |d| {
                var w = wrapper(arena, out, cols, sub, sub);
                try w.words(d, theme.warn);
                try w.end();
            }
            var w = wrapper(arena, out, cols, sub, sub);
            try w.words(if (t.note) |n| n else "waiting for approval", theme.warn);
            try w.end();
        },
        .client => {
            var w = wrapper(arena, out, cols, sub, sub);
            try w.words(if (t.note) |n| n else "host tool", theme.dim);
            try w.end();
        },
        .allowed, .denied => if (t.note) |n| {
            var w = wrapper(arena, out, cols, sub, sub);
            try w.words(n, if (t.state == .denied) theme.bad else theme.ok);
            try w.end();
        },
        else => {},
    }
    if (t.preview) |p| {
        if (t.state != .denied or t.note == null or !std.mem.eql(u8, p, t.note.?)) {
            const style = switch (t.state) {
                .failed, .not_run, .denied => theme.bad,
                else => theme.result,
            };
            const total = countLines(p);
            var shown: usize = 0;
            var it = std.mem.splitScalar(u8, if (p.len > 0 and p[p.len - 1] == '\n') p[0 .. p.len - 1] else p, '\n');
            var first = true;
            while (it.next()) |line| {
                if (shown == opts.result_lines) break;
                var w = wrapper(arena, out, cols, try spans(arena, &.{.{ .text = if (first) "    \u{23BF} " else "      ", .style = theme.dim }}), try spans(arena, &.{.{ .text = "      ", .style = theme.plain }}));
                try w.words(try expandTabs(arena, line), style);
                try w.end();
                first = false;
                shown += 1;
            }
            if (total > shown) {
                var w = wrapper(arena, out, cols, try spans(arena, &.{.{ .text = "      ", .style = theme.plain }}), sub);
                try w.words(try std.fmt.allocPrint(arena, "\u{2026} {d} more lines", .{total - shown}), theme.dim);
                try w.end();
            }
        }
    }
}

fn expandTabs(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\t') == null) return s;
    return std.mem.replaceOwned(u8, arena, s, "\t", "    ");
}

/// Plain text word-wrapped to `cols`, every line starting with `indent`.
pub fn layoutText(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(Line), cols: usize, text: []const u8, style: Style, indent: []const u8) !void {
    const p = try spans(arena, &.{.{ .text = indent, .style = theme.plain }});
    var w = wrapper(arena, out, cols, p, p);
    try w.words(try expandTabs(arena, text), style);
    try w.end();
}

fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var i = max;
    while (i > 0 and s[i] & 0xC0 == 0x80) i -= 1;
    return s[0..i];
}

/// The transcript as lines of at most `cols` columns.
pub fn layoutTranscript(arena: std.mem.Allocator, t: *const tr.Transcript, cols: usize, opts: Options) ![]Line {
    var out: std.ArrayListUnmanaged(Line) = .empty;
    var prev: ?tr.Kind = null;
    var latest_list: ?*const tr.Tool = null;
    for (t.entries.items) |*e| if (e.tool) |x| {
        if (todosOf(arena, x) != null) latest_list = x;
    };
    for (t.entries.items) |*e| {
        if (prev) |p| {
            const quiet = (p == .tool or p == .info or p == .warn or p == .err) and (e.kind == .tool or e.kind == .info or e.kind == .warn or e.kind == .err);
            if (!quiet) try out.append(arena, .{ .spans = &.{} });
        }
        prev = e.kind;
        const text = e.text.items;
        switch (e.kind) {
            .user => {
                var w = wrapper(arena, &out, cols, try spans(arena, &.{.{ .text = "\u{203A} ", .style = theme.user_mark }}), try spans(arena, &.{.{ .text = "  ", .style = theme.plain }}));
                try w.words(text, theme.user_text);
                try w.end();
            },
            .assistant => try assistant(arena, &out, cols, text),
            .thinking => {
                const lines = countLines(text);
                var h = wrapper(arena, &out, cols, try spans(arena, &.{.{ .text = "  \u{2234} ", .style = theme.thinking }}), &.{});
                try h.words(if (opts.thinking_collapsed) try std.fmt.allocPrint(arena, "thinking ({d} lines, Ctrl+T)", .{lines}) else "thinking", theme.thinking);
                try h.end();
                if (!opts.thinking_collapsed) {
                    const g = try spans(arena, &.{.{ .text = "  \u{2502} ", .style = theme.thinking }});
                    var w = wrapper(arena, &out, cols, g, g);
                    try w.words(text, theme.thinking);
                    try w.end();
                }
            },
            .steered, .queued_steer => {
                var w = wrapper(arena, &out, cols, try spans(arena, &.{.{ .text = "  \u{21B3} ", .style = theme.steer }}), try spans(arena, &.{.{ .text = "    ", .style = theme.plain }}));
                try w.words(text, if (e.kind == .steered) theme.steer else theme.dim);
                if (e.kind == .queued_steer) try w.words(" (queued)", theme.dim);
                try w.end();
            },
            .info, .warn, .err => {
                const m: Span = switch (e.kind) {
                    .info => .{ .text = "  \u{00B7} ", .style = theme.dim },
                    .warn => .{ .text = "  ! ", .style = theme.warn },
                    else => .{ .text = "  \u{2717} ", .style = theme.bad },
                };
                var w = wrapper(arena, &out, cols, try spans(arena, &.{m}), try spans(arena, &.{.{ .text = "    ", .style = theme.plain }}));
                try w.words(text, switch (e.kind) {
                    .info => theme.dim,
                    .warn => theme.warn,
                    else => theme.bad,
                });
                try w.end();
            },
            .tool => if (todosOf(arena, e.tool.?)) |todos|
                try taskList(arena, &out, cols, todos, e.tool.? == latest_list)
            else
                try toolCard(arena, &out, cols, e.tool.?, opts),
        }
    }
    return out.toOwnedSlice(arena);
}

/// Draw one laid-out line at row y.
pub fn drawLine(buf: *Buffer, x0: u16, y: u16, line: Line, max_x: u16) void {
    var x = x0;
    for (line.spans) |s| {
        if (x >= max_x) break;
        x += writeClipped(buf, x, y, s.text, s.style, max_x);
    }
}

/// writeStr that stops at `max_x` (a wide character that would cross it is not written).
pub fn writeClipped(buf: *Buffer, x: u16, y: u16, text: []const u8, style: Style, max_x: u16) u16 {
    if (x >= max_x) return 0;
    var used: usize = 0;
    var i: usize = 0;
    var end: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const e = @min(i + n, text.len);
        const cp = std.unicode.utf8Decode(text[i..e]) catch 0xFFFD;
        const w = width.charWidth(cp);
        if (x + used + w > max_x) break;
        used += w;
        i = e;
        end = e;
    }
    return buf.writeStr(x, y, text[0..end], style);
}

/// Thousands separators: 5600 -> "5,600".
pub fn groupDigits(arena: std.mem.Allocator, n: u64) ![]const u8 {
    const raw = try std.fmt.allocPrint(arena, "{d}", .{n});
    if (raw.len <= 3) return raw;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const lead = raw.len % 3;
    for (raw, 0..) |c, i| {
        if (i > 0 and (i + 3 - lead) % 3 == 0) try out.append(arena, ',');
        try out.append(arena, c);
    }
    return out.items;
}

pub const FooterNumbers = struct {
    usage: ?ev.Usage = null,
    context_window: ?u64 = null,
};

/// The per-call numbers, as the last `usage` event states them (`09-usage-cost.md`):
/// prompt = this call's prompt (fresh + cache read + cache write), cached = this call's
/// cache read, out = this call's output with reasoning included (and the reasoning share
/// when the provider reported one), cost = this call's cost (session total after Σ),
/// ctx = this call's prompt over the context window. Ordered by priority: the tail is
/// dropped first when the line is too narrow.
pub fn footerSegments(arena: std.mem.Allocator, n: FooterNumbers) ![]const []const u8 {
    var segs: std.ArrayListUnmanaged([]const u8) = .empty;
    const u = n.usage orelse return segs.items;
    try segs.append(arena, try std.fmt.allocPrint(arena, "prompt {s}", .{try groupDigits(arena, u.context_tokens)}));
    try segs.append(arena, try std.fmt.allocPrint(arena, "cached {s}", .{try groupDigits(arena, u.cache_read)}));
    if (u.call) |c| {
        if (c.reasoning_tokens) |r| {
            try segs.append(arena, try std.fmt.allocPrint(arena, "out {s} ({s} reasoning)", .{ try groupDigits(arena, c.output_tokens), try groupDigits(arena, r) }));
        } else {
            try segs.append(arena, try std.fmt.allocPrint(arena, "out {s}", .{try groupDigits(arena, c.output_tokens)}));
        }
        if (u.cost_unpriced) {
            try segs.append(arena, "unpriced");
        } else {
            try segs.append(arena, try std.fmt.allocPrint(arena, "${d}{s}", .{ c.cost_usd, if (u.cost_is_estimate) " est" else "" }));
        }
    }
    if (n.context_window) |cw| {
        if (cw > 0) {
            const pct = @as(f64, @floatFromInt(u.context_tokens)) * 100.0 / @as(f64, @floatFromInt(cw));
            try segs.append(arena, if (pct < 0.1 and u.context_tokens > 0) "ctx <0.1%" else try std.fmt.allocPrint(arena, "ctx {d:.1}%", .{pct}));
        }
    }
    if (!u.cost_unpriced) try segs.append(arena, try std.fmt.allocPrint(arena, "\u{03A3} ${d}", .{u.cost_usd}));
    return segs.items;
}

/// A box outline with an optional title on the top edge.
pub fn drawBox(buf: *Buffer, r: core.Rect, title: []const u8, style: Style) void {
    if (r.width < 2 or r.height < 2) return;
    const right = r.x + r.width - 1;
    const bottom = r.y + r.height - 1;
    buf.set(r.x, r.y, core.Cell.styled(0x256D, style));
    buf.set(right, r.y, core.Cell.styled(0x256E, style));
    buf.set(r.x, bottom, core.Cell.styled(0x2570, style));
    buf.set(right, bottom, core.Cell.styled(0x256F, style));
    var x = r.x + 1;
    while (x < right) : (x += 1) {
        buf.set(x, r.y, core.Cell.styled(0x2500, style));
        buf.set(x, bottom, core.Cell.styled(0x2500, style));
    }
    var y = r.y + 1;
    while (y < bottom) : (y += 1) {
        buf.set(r.x, y, core.Cell.styled(0x2502, style));
        buf.set(right, y, core.Cell.styled(0x2502, style));
        buf.fill(.{ .x = r.x + 1, .y = y, .width = r.width - 2, .height = 1 }, core.Cell.styled(' ', .{}));
    }
    if (title.len > 0 and r.width > 6) {
        const tx = r.x + 2;
        _ = buf.writeStr(tx, r.y, " ", style);
        const used = writeClipped(buf, tx + 1, r.y, title, style.bold(), right - 2);
        _ = buf.writeStr(tx + 1 + used, r.y, " ", style);
    }
}

test "prose wraps at words, code wraps hard, wide characters do not split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = tr.Transcript.init(std.testing.allocator);
    defer t.deinit();
    try t.add(.assistant, "alpha beta gamma\n```zig\nconst x = 1234567890;\n```\n\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}");
    const lines = try layoutTranscript(a, &t, 14, .{});
    var texts: std.ArrayListUnmanaged(u8) = .empty;
    for (lines) |l| {
        var w: usize = 0;
        for (l.spans) |s| {
            try texts.appendSlice(a, s.text);
            w += width.stringWidth(s.text);
        }
        try std.testing.expect(w <= 14);
        try texts.append(a, '|');
    }
    try std.testing.expectEqualStrings("  alpha beta|  gamma|  zig|  \u{2502} const x = |  \u{2502} 1234567890|  \u{2502} ;|  \u{2500}\u{2500}|  \u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}|", texts.items);
}

test "the latest task list is shown whole, earlier ones by their count, a failed one as its error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = tr.Transcript.init(std.testing.allocator);
    defer t.deinit();
    const events = [_][]const u8{
        \\{"type":"tool_executing","id":"a","name":"todo_write","input":{"todos":[{"content":"read","status":"in_progress"},{"content":"fix","status":"pending"}]}}
        ,
        \\{"type":"tool_result","id":"a","name":"todo_write","preview":"Updated todo list: 2 item(s)","data":{"todos":[]}}
        ,
        \\{"type":"tool_executing","id":"b","name":"todo_write","input":{"todos":[{"content":"read","status":"completed"},{"content":"fix the long one","status":"in_progress"},{"content":"test","status":"pending"}]}}
        ,
        \\{"type":"tool_result","id":"b","name":"todo_write","preview":"Updated todo list: 3 item(s)","data":{"todos":[]}}
        ,
        \\{"type":"tool_executing","id":"c","name":"todo_write","input":{"todos":[{"content":"","status":"pending"}]}}
        ,
        \\{"type":"tool_result","id":"c","name":"todo_write","preview":"item 1 has no content","data":{"error":"item 1 has no content"}}
        ,
    };
    for (events) |e| try t.apply(try ev.parse(a, e));
    var texts: std.ArrayListUnmanaged(u8) = .empty;
    for (try layoutTranscript(a, &t, 18, .{})) |l| {
        for (l.spans) |s| try texts.appendSlice(a, s.text);
        try texts.append(a, '|');
    }
    const want = "  \u{25CF} Tasks 0/2 done|  \u{25CF} Tasks 1/3 done|    [x] read|    [>] fix the|        long one|    [ ] test|";
    try std.testing.expectEqualStrings(want, texts.items[0..@min(want.len, texts.items.len)]);
    try std.testing.expect(std.mem.indexOf(u8, texts.items[want.len..], "no content") != null);
}

test "a helper call names its tasks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = tr.Transcript.init(std.testing.allocator);
    defer t.deinit();
    try t.apply(try ev.parse(a,
        \\{"type":"tool_executing","id":"a","name":"helper","input":{"tasks":["Read a.zig\nand say more","Read b.zig"]}}
    ));
    var done = tr.Transcript.init(std.testing.allocator);
    defer done.deinit();
    try done.apply(try ev.parse(a,
        \\{"type":"tool_result","id":"a","name":"helper","preview":"## Helper 1","data":{"helpers":[{"report":"two functions\nmore"},{"report":"","failed":"api error"}],"cost_usd":1}}
    ));
    try std.testing.expectEqualStrings("1: two functions \u{2026}\n2: failed: api error", done.entries.items[0].tool.?.preview.?);
    var texts: std.ArrayListUnmanaged(u8) = .empty;
    for (try layoutTranscript(a, &t, 40, .{})) |l| {
        for (l.spans) |s| try texts.appendSlice(a, s.text);
        try texts.append(a, '|');
    }
    try std.testing.expectEqualStrings("  \u{25CF} helper 2 tasks|    1 Read a.zig \u{2026}|    2 Read b.zig|    running|", texts.items);
}

test "digits are grouped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("5,600", try groupDigits(arena.allocator(), 5600));
    try std.testing.expectEqualStrings("1,234,567", try groupDigits(arena.allocator(), 1234567));
    try std.testing.expectEqualStrings("900", try groupDigits(arena.allocator(), 900));
}
