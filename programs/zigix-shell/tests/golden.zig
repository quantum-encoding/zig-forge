//! golden <shell> <file>...: run every script in the files and compare what it prints and its
//! exit status with what is recorded, which another shell wrote (tools/differential.py).
const std = @import("std");
const zsh = @import("zigix-shell");
const sys = &zsh.posix.sys;

const workers = 4;
const Case = struct { name: []const u8, status: u8, script: []const u8, out: []const u8 };

var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
const a = arena_state.allocator();

fn say(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(a, fmt, args) catch return;
    _ = sys.write(2, s) catch {};
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    say(fmt ++ "\n", args);
    sys.exit(2);
}

fn slurp(name: [:0]const u8) ![]u8 {
    const fd = try sys.open(name, .{}, 0);
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) return out.items;
        try out.appendSlice(a, buf[0..n]);
    }
}

fn spill(name: [:0]const u8, text: []const u8) !void {
    const fd = try sys.open(name, .{ .read = false, .write = true, .create = true, .truncate = true }, 0o644);
    defer sys.close(fd);
    var done: usize = 0;
    while (done < text.len) done += try sys.write(fd, text[done..]);
}

fn parse(text: []const u8, out: *std.ArrayList(Case)) !void {
    var rest = text[(std.mem.indexOf(u8, text, "=== ") orelse return error.Empty)..];
    while (rest.len > 0) {
        const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.Bad;
        const head = rest[4..eol];
        const sp = std.mem.lastIndexOfScalar(u8, head, ' ') orelse return error.Bad;
        const mark = "\n--- stdout\n";
        const mid = std.mem.indexOfPos(u8, rest, eol, mark) orelse return error.Bad;
        const from = mid + mark.len;
        const end = if (std.mem.startsWith(u8, rest[from..], "=== ")) from else if (std.mem.indexOfPos(u8, rest, from, "\n=== ")) |n| n + 1 else rest.len;
        try out.append(a, .{
            .name = head[0..sp],
            .status = try std.fmt.parseInt(u8, head[sp + 1 ..], 10),
            .script = rest[eol + 1 .. mid + 1],
            .out = rest[from..end],
        });
        rest = rest[end..];
    }
}

fn path(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.allocPrintSentinel(a, fmt, args, 0) catch die("out of memory", .{});
}

/// Run a program to its end; its standard output goes to `out`.
fn spawn(argv: []const [:0]const u8, dir: [:0]const u8, out: ?[:0]const u8) u8 {
    const pid = sys.fork() catch die("cannot fork", .{});
    if (pid == 0) {
        sys.chdir(dir) catch die("no {s}", .{dir});
        const null_fd = sys.open("/dev/null", .{ .write = true }, 0) catch die("no /dev/null", .{});
        sys.dup2(null_fd, 0) catch {};
        if (out) |o| {
            const fd = sys.open(o, .{ .read = false, .write = true, .create = true, .truncate = true }, 0o644) catch die("no {s}", .{o});
            sys.dup2(fd, 1) catch {};
            const err = sys.open(path("{s}.err", .{o}), .{ .read = false, .write = true, .create = true, .truncate = true }, 0o644) catch die("no {s}", .{o});
            sys.dup2(err, 2) catch {};
        }
        sys.setLimit('t', .{ .soft = 20, .hard = 20 }) catch {};
        const v = a.allocSentinel(?[*:0]const u8, argv.len, null) catch die("out of memory", .{});
        for (argv, v) |s, *p| p.* = s.ptr;
        const env = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "LC_ALL=C", "HOME=/home/u" };
        sys.exec(argv[0], v, &env) catch {};
        die("cannot run {s}", .{argv[0]});
    }
    while (true) {
        const w = (sys.wait(false, false) catch continue) orelse continue;
        if (w.pid == pid) return w.status.code();
    }
}

fn check(shell: [:0]const u8, root: []const u8, k: usize, c: Case) !bool {
    const dir = path("{s}/{d}", .{ root, k });
    const w = path("{s}/w", .{dir});
    if (spawn(&.{ "/bin/mkdir", "-p", path("{s}/d1", .{w}) }, "/", null) != 0) die("cannot make {s}", .{w});
    for ([_][]const u8{ "f1", "f2.c", "g.c", ".hid", "d1/x", "d1/y.c", "a b", "[z]" }) |f| try spill(path("{s}/{s}", .{ w, f }), "");
    const script = path("{s}/s", .{dir});
    try spill(script, c.script);
    const out = path("{s}/out", .{dir});
    const status = spawn(&.{ shell, script }, w, out);
    const got = try slurp(out);
    if (status == c.status and std.mem.eql(u8, got, c.out)) return true;
    say("FAILED {s}: status {d}, expected {d}\n{s}--- expected\n{s}--- got\n{s}--- stderr\n{s}\n", .{ c.name, status, c.status, c.script, c.out, got, slurp(path("{s}.err", .{out})) catch "" });
    return false;
}

pub fn main(init: std.process.Init.Minimal) void {
    const v = init.args.vector;
    if (v.len < 3) die("usage: golden shell file...", .{});
    const shell = std.mem.span(v[1]);
    var cwd_buf: [4096]u8 = undefined;
    const cwd = sys.getcwd(&cwd_buf) catch die("no working directory", .{});
    const full = if (shell[0] == '/') path("{s}", .{shell}) else path("{s}/{s}", .{ cwd, shell });
    var cases: std.ArrayList(Case) = .empty;
    for (v[2..]) |f| {
        const text = slurp(std.mem.span(f)) catch die("cannot read {s}", .{f});
        parse(text, &cases) catch die("{s} is damaged", .{f});
    }
    var tmp: []const u8 = "/tmp";
    for (init.environ.block.slice) |e| if (e) |s| if (std.mem.startsWith(u8, std.mem.span(s), "TMPDIR=")) {
        tmp = std.mem.span(s)["TMPDIR=".len..];
    };
    const root = path("{s}/zigix-shell-golden.{d}", .{ std.mem.trimEnd(u8, tmp, "/"), sys.getpid() });
    if (spawn(&.{ "/bin/mkdir", "-m", "700", root }, "/", null) != 0) die("cannot make {s}", .{root});
    for (0..workers) |n| {
        const pid = sys.fork() catch die("cannot fork", .{});
        if (pid != 0) continue;
        var bad: u8 = 0;
        for (cases.items, 0..) |c, k| if (k % workers == n) {
            if (!(check(full, root, k, c) catch |e| die("{s}: {t}", .{ c.name, e }))) bad +|= 1;
        };
        sys.exit(@min(bad, 100));
    }
    var bad: usize = 0;
    var left: usize = workers;
    while (left > 0) {
        const w = (sys.wait(false, false) catch continue) orelse continue;
        bad += w.status.code();
        left -= 1;
    }
    _ = spawn(&.{ "/bin/rm", "-r", root }, "/", null);
    say("golden: {d} of {d} scripts as recorded\n", .{ cases.items.len - @min(bad, cases.items.len), cases.items.len });
    if (bad > 0) sys.exit(1);
}
