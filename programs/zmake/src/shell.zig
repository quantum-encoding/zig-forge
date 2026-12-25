//! From the text of a command to a program with arguments, and `$(shell)`.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const expand = @import("expand.zig");
const sysm = @import("sys.zig");
const functions = @import("functions.zig");
const Make = make.Make;
const Error = make.Error;
const List = text.List;

pub const default_shell = "/bin/sh";

/// Everything is in `arena`.
pub const Command = struct {
    argv: [:null]?[*:0]const u8,
    shell: [:0]const u8 = default_shell,
};

const builtins = std.StaticStringMap(void).initComptime(.{
    .{"."},        .{":"},       .{"alias"}, .{"bg"},   .{"break"},  .{"case"},   .{"cd"},      .{"command"},
    .{"continue"}, .{"eval"},    .{"exec"},  .{"exit"}, .{"export"}, .{"fc"},     .{"fg"},      .{"for"},
    .{"getopts"},  .{"hash"},    .{"if"},    .{"jobs"}, .{"login"},  .{"logout"}, .{"read"},    .{"readonly"},
    .{"return"},   .{"set"},     .{"shift"}, .{"test"}, .{"times"},  .{"trap"},   .{"type"},    .{"ulimit"},
    .{"umask"},    .{"unalias"}, .{"unset"}, .{"wait"}, .{"while"},  .{"until"},  .{"unlimit"}, .{"elif"},
    .{"else"},     .{"done"},    .{"do"},    .{"fi"},   .{"then"},   .{"esac"},
});

/// The words of a command that needs no shell; null when it needs one. No words: nothing
/// is to be run.
fn simple(a: std.mem.Allocator, line: []const u8) Error!?[]const [:0]const u8 {
    var list: std.ArrayList([:0]const u8) = .empty;
    var w: List = .empty;
    var in = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        const end = i >= line.len;
        const b = if (end) ' ' else line[i];
        switch (b) {
            ' ', '\t' => {
                if (in) {
                    if (list.items.len == 0 and builtins.has(w.items)) return null;
                    try list.append(a, try w.toOwnedSliceSentinel(a, 0));
                }
                in = false;
                if (end) return list.items;
            },
            '\'' => {
                in = true;
                const q = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return null;
                const s = line[i + 1 .. q];
                if (std.mem.indexOf(u8, s, "\\\n") != null) return null;
                try w.appendSlice(a, s);
                i = q;
            },
            '"' => {
                in = true;
                const q = std.mem.indexOfScalarPos(u8, line, i + 1, '"') orelse return null;
                const s = line[i + 1 .. q];
                if (std.mem.indexOfAny(u8, s, "\\$`") != null) return null;
                try w.appendSlice(a, s);
                i = q;
            },
            '\\' => {
                if (i + 1 == line.len) return null;
                i += 1;
                if (line[i] == '\n') continue;
                in = true;
                try w.append(a, line[i]);
            },
            '#', ';', '*', '?', '[', ']', '&', '|', '<', '>', '(', ')', '{', '}', '$', '`', '^', '~', '!', '\n' => return null,
            else => {
                // An assignment, or a word that sh may read otherwise.
                if (b == '=' and list.items.len == 0) return null;
                in = true;
                try w.append(a, b);
            },
        }
    }
}

/// Splits SHELL and .SHELLFLAGS, which know quotes but nothing else.
fn split(a: std.mem.Allocator, list: *std.ArrayList(?[*:0]const u8), s: []const u8) Error!void {
    var w: List = .empty;
    var in = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (quote != 0) {
            if (b == quote) quote = 0 else try w.append(a, b);
        } else if (b == '\'' or b == '"') {
            quote = b;
            in = true;
        } else if (b == '\\' and i + 1 < s.len) {
            i += 1;
            in = true;
            try w.append(a, s[i]);
        } else if (text.isSpace(b)) {
            if (in) try list.append(a, (try w.toOwnedSliceSentinel(a, 0)).ptr);
            in = false;
        } else {
            in = true;
            try w.append(a, b);
        }
    }
    if (in) try list.append(a, (try w.toOwnedSliceSentinel(a, 0)).ptr);
}

pub fn isBlank(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len and line[i + 1] == '\n') i += 1 else if (!text.isSpace(line[i])) return false;
    }
    return true;
}

/// null when there is nothing to run. `ignore`: the line's errors do not count.
pub fn command(m: *Make, a: std.mem.Allocator, scope: *vars.Scope, line: []const u8, whole: bool, ignore: bool) Error!?Command {
    if (isBlank(line)) return null;
    const old = m.scope;
    m.scope = scope;
    defer m.scope = old;
    const sh = try vars.valueOf(m, "SHELL");
    defer m.gpa.free(sh);
    var flags = try vars.valueOf(m, ".SHELLFLAGS");
    defer m.gpa.free(flags);
    if (m.posix and ignore) if (try vars.lookup(m, ".SHELLFLAGS")) |v| if (v.origin == .default) {
        // POSIX wants -e for lines whose errors count only.
        m.gpa.free(flags);
        flags = try m.gpa.dupe(u8, "-c");
    };
    const name = text.trim(sh);
    const usual = name.len == 0 or text.eql(name, default_shell);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    if (usual and !whole and (text.eql(text.trim(flags), "-c") or text.eql(text.trim(flags), "-ec"))) {
        if (try simple(a, text.trim(line))) |w| {
            if (w.len == 0) return null;
            for (w) |x| try argv.append(a, x.ptr);
            return .{ .argv = try argv.toOwnedSliceSentinel(a, null) };
        }
    }
    try split(a, &argv, if (name.len == 0) default_shell else name);
    if (argv.items.len == 0) return null;
    try split(a, &argv, flags);
    try argv.append(a, (try a.dupeSentinel(u8, line, 0)).ptr);
    return .{ .argv = try argv.toOwnedSliceSentinel(a, null) };
}

/// The files that a command's name may mean, by $PATH of its own environment.
pub fn search(a: std.mem.Allocator, env: [:null]const ?[*:0]const u8, name: [:0]const u8) Error![]const [:0]const u8 {
    var list: std.ArrayList([:0]const u8) = .empty;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        try list.append(a, name);
        return list.items;
    }
    var path: []const u8 = "/usr/local/bin:/usr/bin:/bin";
    for (env) |e| {
        const s = std.mem.span(e.?);
        if (std.mem.startsWith(u8, s, "PATH=")) path = s[5..];
    }
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |d| {
        const dir = if (d.len == 0) "." else d;
        try list.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0));
    }
    return list.items;
}

/// Runs a command and adds its output with the newlines as blanks. `all`: every newline at
/// the end is dropped, else one (`!=`).
pub fn function(m: *Make, out: *List, line: []const u8, all: bool) Error!void {
    try m.guard.check();
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    m.env_depth += 1;
    var env = vars.environment(m, m.scope, false) catch |e| {
        m.env_depth -= 1;
        return e;
    };
    m.env_depth -= 1;
    defer env.deinit();
    const cmd = try command(m, tmp.allocator(), m.scope, line, false, false) orelse return setStatus(m, 0);
    const paths = try search(tmp.allocator(), env.list, std.mem.span(cmd.argv[0].?));
    m.enter();
    const p = m.sys.pipe() catch |e| return m.fatal(m.loc, "pipe: {s}", .{sysm.message(e)});
    defer m.sys.close(p[0]);
    const err = if (m.held) |h| (if (h.same) h.out else if (h.err >= 0) h.err else 2) else 2;
    m.listings.forget();
    const spawned = m.sys.spawn(&.{ .argv = cmd.argv, .envp = env.list, .paths = paths, .shell = cmd.shell, .stdout = p[1], .stderr = err });
    m.sys.close(p[1]);
    const pid = spawned catch |e| {
        m.warn(.{}, "{s}: {s}", .{ cmd.argv[0].?, sysm.message(e) });
        return setStatus(m, if (e == error.NoEnt) 127 else 126);
    };
    var got: List = .empty;
    defer got.deinit(m.gpa);
    const failed = functions.readAll(m, &got, p[0], "pipe");
    const status = while (true) {
        const w = (m.sys.wait(true) catch |e| {
            if (e == error.Intr) return error.Signal;
            break sysm.Status{ .exited = 127 };
        }) orelse continue;
        if (w.pid == pid) break w.status;
        try m.reaped.append(m.gpa, w);
    };
    try failed;
    try setStatus(m, switch (status) {
        .exited => |c| c,
        .signaled => |s| 128 | s.sig,
    });
    var n = got.items.len;
    while (n > 0 and got.items[n - 1] == '\n') {
        n -= 1;
        if (!all) break;
    }
    for (got.items[0..n]) |*b| if (b.* == '\n') {
        b.* = ' ';
    };
    try out.appendSlice(m.gpa, got.items[0..n]);
}

fn setStatus(m: *Make, code: u8) Error!void {
    var buf: [20]u8 = undefined;
    _ = try vars.defineGlobal(m, ".SHELLSTATUS", text.decimal(&buf, code), .override, false);
}

test simple {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = (try simple(a, "cc -c 'a b' \"c\"d e\\ f")).?;
    try std.testing.expectEqual(5, w.len);
    try std.testing.expectEqualStrings("cd", w[3]);
    try std.testing.expectEqualStrings("e f", w[4]);
    for ([_][]const u8{ "a;b", "A=1 b", "cd x", "echo $x", "a \"$x\"", "a 'b" }) |s|
        try std.testing.expectEqual(null, try simple(a, s));
}
