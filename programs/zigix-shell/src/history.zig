//! The command history and `fc`.
const std = @import("std");
const builtins = @import("builtins.zig");
const startup = @import("startup.zig");
const Shell = @import("shell.zig").Shell;
const Allocator = std.mem.Allocator;
const Args = builtins.Args;
const Error = builtins.Error;

const max_entries = 32 * 1024;
const max_file = 8 << 20;
/// In the file, a line that begins with this goes on from the one before.
const more_mark = 1;

pub const History = struct {
    entries: std.ArrayList([]const u8) = .empty,
    /// The number of entries[0].
    first: u32 = 1,
    /// How many of the last entries the file does not have yet.
    fresh: usize = 0,
    enabled: bool = false,

    pub fn deinit(h: *History, gpa: Allocator) void {
        for (h.entries.items) |e| gpa.free(e);
        h.entries.deinit(gpa);
    }

    pub fn add(h: *History, gpa: Allocator, text: []const u8, limit: usize) error{OutOfMemory}!void {
        const t = std.mem.trimEnd(u8, text, "\n");
        if (std.mem.trim(u8, t, " \t\n").len == 0 or limit == 0) return;
        const copy = try gpa.dupe(u8, t);
        errdefer gpa.free(copy);
        try h.entries.append(gpa, copy);
        h.fresh += 1;
        while (h.entries.items.len > limit) {
            gpa.free(h.entries.orderedRemove(0));
            h.first +%= 1;
        }
        h.fresh = @min(h.fresh, h.entries.items.len);
    }

    pub fn last(h: *const History) ?[]const u8 {
        return if (h.entries.items.len > 0) h.entries.items[h.entries.items.len - 1] else null;
    }
};

fn limitOf(sh: *Shell) usize {
    const s = sh.get("HISTSIZE") orelse return 500;
    return @min(std.fmt.parseInt(usize, s, 10) catch 500, max_entries);
}

pub fn add(sh: *Shell, text: []const u8) error{OutOfMemory}!void {
    if (!sh.history.enabled) return;
    // The same command twice in a row is kept once.
    if (sh.history.last()) |l| if (std.mem.eql(u8, l, std.mem.trimEnd(u8, text, "\n"))) return;
    try sh.history.add(sh.gpa, text, limitOf(sh));
}

fn fileOf(sh: *Shell, a: Allocator) error{OutOfMemory}!?[:0]const u8 {
    if (sh.get("HISTFILE")) |f| return if (f.len == 0) null else try a.dupeSentinel(u8, f, 0);
    const home = sh.get("HOME") orelse return null;
    if (home.len == 0 or home[0] != '/') return null;
    return try std.mem.concatWithSentinel(a, u8, &.{ std.mem.trimEnd(u8, home, "/"), "/.sh_history" }, 0);
}

pub fn load(sh: *Shell) error{OutOfMemory}!void {
    sh.history.enabled = true;
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    const path = try fileOf(sh, a) orelse return;
    const st = sh.sys.stat(path, true) catch return;
    // A FIFO or a device would never end.
    if (st.kind != .file or st.size > max_file) return;
    const text = startup.slurp(sh, a, path) catch return;
    const limit = limitOf(sh);
    var it = std.mem.splitScalar(u8, text, '\n');
    var entry: std.ArrayList(u8) = .empty;
    var lines: usize = 0;
    while (it.next()) |l| {
        if (l.len > 0 and l[0] == more_mark) {
            try entry.append(a, '\n');
            try entry.appendSlice(a, l[1..]);
            continue;
        }
        try sh.history.add(sh.gpa, entry.items, limit);
        entry.clearRetainingCapacity();
        try entry.appendSlice(a, l);
        lines += 1;
    }
    try sh.history.add(sh.gpa, entry.items, limit);
    sh.history.fresh = 0;
    // Cut the file down once it is twice what is kept.
    if (lines > 2 * limit + 100) write(sh, a, path, sh.history.entries.items, false) catch {};
}

/// Add this session's commands to the file.
pub fn save(sh: *Shell) void {
    const h = &sh.history;
    if (!h.enabled or h.fresh == 0) return;
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    const path = (fileOf(sh, a) catch return) orelse return;
    write(sh, a, path, h.entries.items[h.entries.items.len - h.fresh ..], true) catch {};
    h.fresh = 0;
}

fn write(sh: *Shell, a: Allocator, path: [:0]const u8, entries: []const []const u8, append: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        for (e) |c| {
            try out.append(a, c);
            if (c == '\n') try out.append(a, more_mark);
        }
        try out.append(a, '\n');
    }
    const fd = try sh.sys.open(path, .{ .read = false, .write = true, .create = true, .append = append, .truncate = !append, .cloexec = true, .noctty = true }, 0o600);
    defer sh.sys.close(fd);
    try sh.writeAll(fd, out.items);
}

/// The index of the entry an operand names; `len` is how many entries count.
fn resolve(sh: *Shell, spec: []const u8, len: usize, clamp: bool) Error!usize {
    const h = &sh.history;
    if (std.fmt.parseInt(i64, spec, 10)) |n| {
        const i: i64 = if (n > 0 and spec[0] != '-') n - h.first else if (n == 0) @as(i64, @intCast(len)) - 1 else @as(i64, @intCast(len)) + n;
        if (i >= 0 and i < len) return @intCast(i);
        if (clamp) return if (i < 0) 0 else len - 1;
        return builtins.usage(sh, "fc: {s}: history specification out of range", .{spec});
    } else |_| {}
    var i = len;
    while (i > 0) {
        i -= 1;
        if (std.mem.startsWith(u8, h.entries.items[i], spec)) return i;
    }
    return builtins.usage(sh, "fc: {s}: no such command", .{spec});
}

pub fn fc(sh: *Shell, args: Args) Error!u8 {
    var i: usize = 1;
    var list = false;
    var numbers = true;
    var reverse = false;
    var again = false;
    var editor: ?[]const u8 = null;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        // -5 is an operand.
        if (s.len < 2 or s[0] != '-' or std.ascii.isDigit(s[1])) break;
        if (std.mem.eql(u8, s, "--")) {
            i += 1;
            break;
        }
        for (s[1..], 1..) |c, k| switch (c) {
            'l' => list = true,
            'n' => numbers = false,
            'r' => reverse = true,
            's' => again = true,
            'e' => {
                if (k + 1 < s.len) editor = s[k + 1 ..] else {
                    i += 1;
                    if (i >= args.len) return builtins.usage(sh, "fc: -e needs an argument", .{});
                    editor = args[i];
                }
                break;
            },
            else => return builtins.usage(sh, "fc: bad option -{c}", .{c}),
        };
    }
    var rest = args[i..];
    const h = &sh.history;
    // The fc command itself is the last entry.
    const len = h.entries.items.len -| 1;
    if (len == 0) return builtins.usage(sh, "fc: history is empty", .{});
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();

    if (again) {
        var from: []const u8 = "";
        var to: []const u8 = "";
        if (rest.len > 0) if (std.mem.indexOfScalar(u8, rest[0], '=')) |eq| {
            from = rest[0][0..eq];
            to = rest[0][eq + 1 ..];
            rest = rest[1..];
        };
        const k = if (rest.len > 0) try resolve(sh, rest[0], len, false) else len - 1;
        var text = try a.dupe(u8, h.entries.items[k]);
        if (from.len > 0) {
            const at = std.mem.indexOf(u8, text, from) orelse return builtins.usage(sh, "fc: {s}: not in the command", .{from});
            text = try std.mem.concat(a, u8, &.{ text[0..at], to, text[at + from.len ..] });
        }
        return rerun(sh, text);
    }
    var lo = if (rest.len > 0) try resolve(sh, rest[0], len, list) else if (list) len -| 16 else len - 1;
    var hi = if (rest.len > 1) try resolve(sh, rest[1], len, list) else if (list) len - 1 else lo;
    if (lo > hi) {
        std.mem.swap(usize, &lo, &hi);
        reverse = !reverse;
    }
    if (list) {
        for (lo..hi + 1) |k| {
            const x = if (reverse) hi - (k - lo) else k;
            if (numbers) try sh.print("{d}", .{h.first +% @as(u32, @intCast(x))});
            var lines = std.mem.splitScalar(u8, h.entries.items[x], '\n');
            while (lines.next()) |l| try sh.print("\t{s}\n", .{l});
        }
        return 0;
    }
    var text: std.ArrayList(u8) = .empty;
    for (lo..hi + 1) |k| {
        try text.appendSlice(a, h.entries.items[if (reverse) hi - (k - lo) else k]);
        try text.append(a, '\n');
    }
    const program = editor orelse sh.get("FCEDIT") orelse sh.get("EDITOR") orelse "ed";
    if (std.mem.eql(u8, program, "-")) return rerun(sh, text.items);
    const dir = sh.get("TMPDIR") orelse "/tmp";
    var n: u32 = 0;
    const file = while (n < 100) : (n += 1) {
        const name = try std.fmt.allocPrintSentinel(a, "{s}/sh-fc.{d}.{d}", .{ dir, sh.sys.getpid(), n }, 0);
        const fd = sh.sys.open(name, .{ .read = false, .write = true, .create = true, .exclusive = true }, 0o600) catch |e| {
            if (e == error.Exist) continue;
            return builtins.usage(sh, "fc: cannot make a temporary file", .{});
        };
        defer sh.sys.close(fd);
        sh.writeAll(fd, text.items) catch return builtins.usage(sh, "fc: cannot write the temporary file", .{});
        break name;
    } else return builtins.usage(sh, "fc: cannot make a temporary file", .{});
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, program);
    try line.append(a, ' ');
    try builtins.quote(a, &line, file);
    try sh.runText(line.items, sh.lineno, false);
    defer sh.sys.unlink(file);
    if (sh.status != 0) return sh.status;
    const edited = startup.slurp(sh, a, file) catch return builtins.usage(sh, "fc: cannot read the temporary file", .{});
    return rerun(sh, edited);
}

/// Run old commands again; they take the place of the fc in the history.
fn rerun(sh: *Shell, text: []const u8) Error!u8 {
    const h = &sh.history;
    if (h.entries.pop()) |e| sh.gpa.free(e);
    h.fresh -|= 1;
    try h.add(sh.gpa, text, limitOf(sh));
    sh.writeAll(2, text) catch {};
    if (!std.mem.endsWith(u8, text, "\n")) sh.writeAll(2, "\n") catch {};
    try sh.runText(text, sh.lineno, false);
    return sh.status;
}
