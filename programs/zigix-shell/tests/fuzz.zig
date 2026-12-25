//! Hostile input: scripts made of the language's own tokens, damaged versions of real ones,
//! and noise, run in this process on a system that does nothing. No input may panic, leak or
//! run without end.
const std = @import("std");
const zsh = @import("zigix-shell");
const options = @import("options");
const sysm = zsh.sys;
const Shell = zsh.Shell;

const goldens = @embedFile("goldens.txt");

const fake = struct {
    var next_fd: i32 = 3;
    var waited = false;

    fn read(_: i32, _: []u8) sysm.Error!usize {
        return 0;
    }
    fn write(_: i32, b: []const u8) sysm.Error!usize {
        return b.len;
    }
    fn open(p: [:0]const u8, _: sysm.Open, _: u32) sysm.Error!i32 {
        if (p.len % 3 == 0) return error.NoEnt;
        return 20;
    }
    fn close(_: i32) void {}
    fn dup2(_: i32, _: i32) sysm.Error!void {}
    fn dupHigh(_: i32, min: i32) sysm.Error!i32 {
        return min + 7;
    }
    fn setCloexec(_: i32, _: bool) void {}
    fn fdCloexec(fd: i32) sysm.Error!bool {
        return if (fd > 2) error.BadFd else false;
    }
    fn fdMode(fd: i32) sysm.Error!sysm.FdMode {
        return if (fd > 2) error.BadFd else .{ .read = true, .write = true };
    }
    fn pipe() sysm.Error![2]i32 {
        return .{ 21, 22 };
    }
    fn seekBy(_: i32, _: i64) sysm.Error!void {
        return error.Pipe;
    }
    fn isatty(_: i32) bool {
        return false;
    }
    fn fork() sysm.Error!i32 {
        waited = false;
        return 77;
    }
    fn exec(_: [:0]const u8, _: [*:null]const ?[*:0]const u8, _: [*:null]const ?[*:0]const u8) sysm.Error {
        return error.NoEnt;
    }
    fn exit(_: u8) noreturn {
        @panic("the shell left its process");
    }
    fn wait(_: bool, _: bool) sysm.Error!?sysm.Wait {
        if (waited) return error.Child;
        waited = true;
        return .{ .pid = 77, .status = .{ .exited = 1 } };
    }
    fn one() i32 {
        return 1;
    }
    fn id(_: bool) u32 {
        return 5;
    }
    fn setpgid(_: i32, _: i32) sysm.Error!void {}
    fn tcgetpgrp(_: i32) sysm.Error!i32 {
        return error.NotTty;
    }
    fn tcsetpgrp(_: i32, _: i32) sysm.Error!void {}
    fn kill(_: i32, s: u8) sysm.Error!void {
        if (s != 0 and s != 9 and s != 19) sysm.note(s);
    }
    fn sigaction(_: u8, _: sysm.Action) sysm.Error!sysm.Action {
        return .default;
    }
    fn sigQuery(_: u8) sysm.Error!sysm.Action {
        return .default;
    }
    fn sigBlock(_: bool) void {}
    fn nothing() void {}
    fn chdir(p: [:0]const u8) sysm.Error!void {
        if (p.len % 2 == 0) return error.NoEnt;
    }
    fn getcwd(buf: []u8) sysm.Error![]const u8 {
        buf[0] = '/';
        return buf[0..1];
    }
    fn stat(p: [:0]const u8, _: bool) sysm.Error!sysm.Stat {
        return switch (p.len % 4) {
            0 => error.NoEnt,
            1 => node(.dir),
            else => node(.file),
        };
    }
    fn node(k: sysm.Kind) sysm.Stat {
        return .{ .kind = k, .mode = 0o755, .size = 3, .dev = 1, .ino = 1, .uid = 5, .gid = 5, .mtime_s = 1, .mtime_ns = 0 };
    }
    fn fstat(_: i32) sysm.Error!sysm.Stat {
        return node(.char);
    }
    fn access(p: [:0]const u8, _: u3) bool {
        return p.len % 2 == 0;
    }
    fn umask(m: u32) u32 {
        return m;
    }
    fn listDir(_: [:0]const u8, ctx: *anyopaque, each: *const fn (*anyopaque, []const u8) bool) sysm.Error!void {
        for ([_][]const u8{ ".", "..", "a", "b*c", ".h", "[x]", "\xff\xfe", "a b" }) |n| if (!each(ctx, n)) return;
    }
    fn unlink(_: [:0]const u8) void {}
    fn homeOf(user: []const u8, buf: []u8) ?[]const u8 {
        if (user.len != 1) return null;
        buf[0] = '/';
        return buf[0..1];
    }
    fn times() sysm.Times {
        return .{ .user = 1, .system = 2, .child_user = 3, .child_system = 4 };
    }
    fn now() i64 {
        return 1;
    }
    fn getLimit(_: u8) sysm.Error!sysm.Limit {
        return .{ .soft = 100, .hard = null };
    }
    fn setLimit(_: u8, _: sysm.Limit) sysm.Error!void {}
    fn rawMode(_: i32, _: bool) sysm.Error!void {}
    fn tty(_: i32) void {}
    fn winsize(_: i32) ?sysm.Winsize {
        return null;
    }
    fn poll(_: i32, _: i32) bool {
        return false;
    }
    fn waitRead(_: i32) void {}

    const table: sysm.Sys = .{
        .signals = &.{ .{ .num = 1, .name = "HUP" }, .{ .num = 2, .name = "INT" }, .{ .num = 9, .name = "KILL" }, .{ .num = 15, .name = "TERM" }, .{ .num = 17, .name = "CHLD" } },
        .n = .{ .int = 2, .quit = 3, .term = 15, .hup = 1, .pipe = 13, .kill = 9, .stop = 19, .cont = 18, .chld = 17, .tstp = 20, .ttin = 21, .ttou = 22, .winch = 28 },
        .read = read,
        .write = write,
        .open = open,
        .close = close,
        .dup2 = dup2,
        .dupHigh = dupHigh,
        .setCloexec = setCloexec,
        .fdCloexec = fdCloexec,
        .fdMode = fdMode,
        .pipe = pipe,
        .seekBy = seekBy,
        .isatty = isatty,
        .fork = fork,
        .exec = exec,
        .exit = exit,
        .wait = wait,
        .getpid = one,
        .getppid = one,
        .getuid = id,
        .getgid = id,
        .getpgrp = one,
        .setpgid = setpgid,
        .tcgetpgrp = tcgetpgrp,
        .tcsetpgrp = tcsetpgrp,
        .kill = kill,
        .sigaction = sigaction,
        .sigQuery = sigQuery,
        .sigBlock = sigBlock,
        .sigSuspend = nothing,
        .chdir = chdir,
        .getcwd = getcwd,
        .stat = stat,
        .fstat = fstat,
        .access = access,
        .umask = umask,
        .listDir = listDir,
        .unlink = unlink,
        .homeOf = homeOf,
        .times = times,
        .now = now,
        .getLimit = getLimit,
        .setLimit = setLimit,
        .rawMode = rawMode,
        .saveTty = tty,
        .restoreTty = tty,
        .winsize = winsize,
        .poll = poll,
        .waitRead = waitRead,
    };
};

const tokens = [_][]const u8{
    "if ",    "then ",  "else ",                 "elif ",                "fi",        "for ",   "in ",      "do ",     "done",    "while ",   "until ", "case ", "esac",
    "{ ",     "}",      "(",                     ")",                    "((",        "))",     "$(",       "$((",     "${",      "}",        "`",      "\"",    "'",
    "\\",     "\n",     " ",                     " ",                    ";",         "&",      "&&",       "||",      "|",       ";;",       ";&",     "<<E\n", "\nE\n",
    "<<-'E'", ">",      "<",                     ">>",                   ">&",        "<&",     ">|",       "2>&1",    "<>",      "$@",       "$*",     "$#",    "$?",
    "$a",     "$1",     "${a:-",                 "${a%%",                "${#a}",     "${a#",   "a=",       "b",       "x=1 ",    "*",        "?",      "[a-z]", "[!",
    "[[:",    ":]]",    "$'\\x41",               "\\\n",                 "~",         "~a/",    "!",        "f() ",    "set -- ", "set -",    "eval ",  "trap ", "EXIT",
    "alias ", "a='b '", "local ",                "export ",              "readonly ", "unset ", "shift ",   "return ", "break ",  "exec ",    ". ",     "read ", "printf ",
    "'%s'",   "%*.*f ", "%b",                    "test ",                "[ ",        " ]",     "-a",       "-o",      "-eq",     "getopts ", "wait ",  "jobs",  "fg ",
    "kill ",  "%1",     "cd ",                   "ulimit ",              "umask ",    "type ",  "command ", "-v ",     "hash ",   "times",    "fc ",    "1",     "0x7f",
    "08",     "+",      "-",                     "**",                   "/",         "%",      "<<",       "?",       ":",       "=",        ",",      "\xc3",  "\xa9",
    "\x00",   "\x7f",   "999999999999999999999", "-9223372036854775808", "INT ",      "echo ",
};

fn make(r: std.Random, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    switch (r.uintLessThan(u8, 8)) {
        0, 1 => for (0..r.uintLessThan(usize, 40)) |_| try out.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]),
        2...6 => {
            // A recorded script, damaged a little: most of it still runs.
            const near = std.mem.indexOfPos(u8, goldens, r.uintLessThan(usize, goldens.len - 5000), "\n=== ").?;
            const from = std.mem.indexOfScalarPos(u8, goldens, near + 1, '\n').? + 1;
            try out.appendSlice(gpa, goldens[from..std.mem.indexOfPos(u8, goldens, from, "\n--- stdout").?]);
            for (0..r.uintLessThan(usize, 5)) |_| {
                if (out.items.len == 0) break;
                const at = r.uintLessThan(usize, out.items.len);
                switch (r.uintLessThan(u8, 3)) {
                    0 => _ = out.orderedRemove(at),
                    1 => out.items[at] = r.int(u8),
                    else => try out.insertSlice(gpa, at, tokens[r.uintLessThan(usize, tokens.len)]),
                }
            }
        },
        else => for (0..r.uintLessThan(usize, 60)) |_| try out.append(gpa, r.int(u8)),
    }
}

fn run(gpa: std.mem.Allocator, script: []const u8, utf8: bool) !void {
    sysm.pending = @splat(false);
    sysm.any_pending = false;
    const sh = try gpa.create(Shell);
    defer gpa.destroy(sh);
    sh.* = .init(gpa, &fake.table, .init(1 << 20));
    defer sh.deinit();
    sh.utf8 = utf8;
    sh.steps = 2000;
    sh.stk.limit = 16 << 20;
    sh.runText(script, 1, false) catch {};
    ran += 2000 - sh.steps.?;
}

/// Commands run: a fuzzer whose scripts all fail to parse shows nothing.
var ran: u64 = 0;

fn session(seed: u64, count: usize) !void {
    ran = 0;
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(std.testing.allocator);
    for (0..count) |k| {
        try make(r, &script, std.testing.allocator);
        errdefer std.debug.print("seed {d}, script {d}: {f}\n", .{ seed, k, std.ascii.hexEscape(script.items, .lower) });
        try run(std.testing.allocator, script.items, r.boolean());
    }
    try std.testing.expect(ran > 10 * count);
}

test "hostile scripts, seed 1" {
    try session(1 + options.seed, options.scripts);
}
test "hostile scripts, seed 2" {
    try session(2 + options.seed, options.scripts);
}
test "hostile scripts, seed 3" {
    try session(3 + options.seed, options.scripts);
}

test "deep nesting is an error, not a crash" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "(", ")" },         .{ "$(", ")" },   .{ "$((", "))" },           .{ "${a:-", "}" },   .{ "{ ", ";}" },
        .{ "if ", "" },        .{ "a=$(", ")" }, .{ "\"$(", ")\"" },         .{ "$((1+(", "))" }, .{ "f() ", "" },
        .{ "while (", ")" },   .{ "`", "" },     .{ "case a in a) ", "" },   .{ "! ", "" },       .{ "$((-", "))" },
        .{ "test ( ", " ) " }, .{ "a=1 ", "" },  .{ "echo a | ", "echo b" }, .{ "\\\n", "" },     .{ "$((1?1:", "))" },
    }) |x| {
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(gpa);
        for (0..20_000) |_| try s.appendSlice(gpa, x[0]);
        try s.appendSlice(gpa, "x");
        for (0..20_000) |_| try s.appendSlice(gpa, x[1]);
        try run(gpa, s.items, false);
    }
    // Recursion that only running makes.
    for ([_][]const u8{ "f() { f; }; f", "f() { eval f; }; f", "x='x+1'; : $((x))", "trap 'kill -s HUP 1' HUP; kill -s HUP 1", "alias a='a a a ' b='a b '; eval 'b b b b'" }) |s| try run(gpa, s, false);
}
