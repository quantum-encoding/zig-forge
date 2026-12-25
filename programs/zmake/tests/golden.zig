//! golden <make> <file>: run every script in the file and compare what it prints and its exit
//! status with what GNU make's run recorded (tools/record.py).
const std = @import("std");
const zmake = @import("zmake");
const sys = &zmake.posix.sys;

const mac = @import("builtin").os.tag == .macos;
/// The answers are from Linux. On a disk that takes `makefile` for `Makefile` the first two do
/// something else, and the third shows a message of /bin/sh.
const not_on_mac = [_][]const u8{ "include", "new files with -n", "archives" };

const workers = 8;
const Case = struct { name: []const u8, status: u8, script: []const u8, out: []const u8 };

var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
const a = arena_state.allocator();

fn say(comptime fmt: []const u8, args: anytype) void {
    var rest: []const u8 = std.fmt.allocPrint(a, fmt, args) catch return;
    while (rest.len > 0) rest = rest[sys.write(2, rest) catch return ..];
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    say(fmt ++ "\n", args);
    sys.exit(2);
}

fn str(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.allocPrintSentinel(a, fmt, args, 0) catch die("out of memory", .{});
}

fn slurp(name: [:0]const u8) []const u8 {
    const fd = sys.open(name, .{}, 0) catch die("cannot read {s}", .{name});
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch die("cannot read {s}", .{name});
        if (n == 0) return out.items;
        out.appendSlice(a, buf[0..n]) catch die("out of memory", .{});
    }
}

fn create(name: [:0]const u8) i32 {
    return sys.open(name, .{ .read = false, .write = true, .create = true, .truncate = true }, 0o644) catch die("cannot write {s}", .{name});
}

fn parse(text: []const u8) ![]Case {
    var out: std.ArrayList(Case) = .empty;
    var rest = text;
    while (rest.len > 0) {
        if (!std.mem.startsWith(u8, rest, "=== ")) return error.Bad;
        const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.Bad;
        const sp = std.mem.lastIndexOfScalar(u8, rest[0..eol], ' ') orelse return error.Bad;
        const mark = "\n--- stdout\n";
        const mid = std.mem.indexOfPos(u8, rest, eol, mark) orelse return error.Bad;
        const from = mid + mark.len;
        const end = if (std.mem.startsWith(u8, rest[from..], "=== ")) from else if (std.mem.indexOfPos(u8, rest, from, "\n=== ")) |n| n + 1 else rest.len;
        try out.append(a, .{
            .name = rest[4..sp],
            .status = try std.fmt.parseInt(u8, rest[sp + 1 .. eol], 10),
            .script = rest[eol + 1 .. mid + 1],
            .out = rest[from..end],
        });
        rest = rest[end..];
    }
    return out.items;
}

/// Start `/bin/sh -c command arg...`.
fn start(command: [:0]const u8, args: []const [:0]const u8, tmp: []const u8, out: i32) i32 {
    const argv = a.allocSentinel(?[*:0]const u8, args.len + 4, null) catch die("out of memory", .{});
    // zig-lens-ignore: SHELL-CHILD the recorded cases are shell scripts from this repository
    for ([_][:0]const u8{ "sh", "-c", command, "sh" }, argv[0..4]) |s, *p| p.* = s.ptr;
    for (args, argv[4..]) |s, *p| p.* = s.ptr;
    const env = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "LC_ALL=C", "HOME=/home/u", str("TMPDIR={s}", .{tmp}).ptr };
    return sys.spawn(&.{ .argv = argv, .envp = &env, .paths = &.{"/bin/sh"}, .shell = "/bin/sh", .stdout = out, .stderr = out }) catch die("cannot start /bin/sh", .{});
}

fn plain(s: []const u8) []const u8 {
    if (!mac) return s;
    const t = std.mem.replaceOwned(u8, a, s, "makefile", "Makefile") catch die("out of memory", .{});
    return std.mem.replaceOwned(u8, a, t, "/private@", "@") catch die("out of memory", .{});
}

fn wait() zmake.sys.Wait {
    while (true) return (sys.wait(true) catch continue) orelse continue;
}

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const make = args.next() orelse die("usage: golden make file", .{});
    const cases = parse(slurp(args.next() orelse die("usage: golden make file", .{}))) catch die("the file is damaged", .{});
    var cwd_buf: [4096]u8 = undefined;
    const cwd = sys.getcwd(&cwd_buf) catch die("no working directory", .{});
    const full = if (make[0] == '/') make else str("{s}/{s}", .{ cwd, make });
    var tmp: []const u8 = "/tmp";
    for (init.environ.block.slice) |e| if (e) |s| if (std.mem.startsWith(u8, std.mem.span(s), "TMPDIR=")) {
        tmp = std.mem.span(s)["TMPDIR=".len..];
    };
    sys.catchSignals();
    const root = str("{s}/zmake-golden.{x}", .{ std.mem.trimEnd(u8, tmp, "/"), sys.random() });
    _ = start("mkdir -m 700 \"$1\"", &.{root}, root, 2);
    if (wait().status != .exited) die("cannot make {s}", .{root});

    const pids = a.alloc(i32, cases.len) catch die("out of memory", .{});
    const status = a.alloc(u8, cases.len) catch die("out of memory", .{});
    var next: usize = 0;
    var running: usize = 0;
    while (next < cases.len or running > 0) {
        if (next < cases.len and running < workers) {
            const dir = str("{s}/{d}", .{ root, next });
            const text = str("{s}/{d}.s", .{ root, next });
            const s = create(text);
            var rest = cases[next].script;
            while (rest.len > 0) rest = rest[sys.write(s, rest) catch die("cannot write", .{}) ..];
            sys.close(s);
            const out = create(str("{s}/{d}.out", .{ root, next }));
            pids[next] = start("ulimit -t 20; mkdir -p \"$1/bin\" \"$1/w\" && ln -s \"$2\" \"$1/bin/make\" && cd \"$1/w\" && PATH=$1/bin:$PATH exec /bin/sh \"$3\"", &.{ dir, full, text }, dir, out);
            sys.close(out);
            next += 1;
            running += 1;
            continue;
        }
        const w = wait();
        for (pids[0..next], 0..) |p, k| if (p == w.pid) {
            pids[k] = -1;
            running -= 1;
            status[k] = switch (w.status) {
                .exited => |c| c,
                .signaled => |s| 128 +| s.sig,
            };
        };
    }
    var bad: usize = 0;
    var skipped: usize = 0;
    for (cases, status, 0..) |c, st, k| {
        const skip = mac and for (not_on_mac) |n| {
            if (std.mem.eql(u8, n, c.name)) break true;
        } else false;
        if (skip) {
            skipped += 1;
            continue;
        }
        const raw = slurp(str("{s}/{d}.out", .{ root, k }));
        const got = std.mem.replaceOwned(u8, a, raw, str("{s}/{d}", .{ root, k }), "@") catch die("out of memory", .{});
        if (st == c.status and std.mem.eql(u8, plain(got), plain(c.out))) continue;
        bad += 1;
        say("FAILED {s}: status {d}, expected {d}\n{s}--- expected\n{s}--- got\n{s}\n", .{ c.name, st, c.status, c.script, c.out, got });
    }
    _ = start("rm -r \"$1\"", &.{root}, root, 2);
    _ = wait();
    if (skipped > 0) say("golden: {d} scripts left out on macOS\n", .{skipped});
    say("golden: {d} of {d} scripts as recorded\n", .{ cases.len - skipped - bad, cases.len - skipped });
    if (bad > 0 or cases.len == 0) sys.exit(1);
}
