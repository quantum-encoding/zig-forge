//! Runs the web-platform-tests of testdata/wpt, each in a process of its own and with
//! wpt_server.zig behind them, and compares how many
//! subtests pass with testdata/wpt/results.txt. Any difference, for better or worse, is an error, and
//! so is a file that does not pass whole and names no reason.
//!
//!     wpt <wpt-page> <testdata/wpt> [--update] [--only=<text>]
//!     wpt --serve <testdata/wpt>        only the server, until it is stopped

const std = @import("std");
const Allocator = std.mem.Allocator;
const Server = @import("wpt_server.zig").Server;

test {
    _ = @import("wpt_server.zig");
}

const State = enum { ok, @"error", unfinished, crash, hang };

const Result = struct {
    state: State = .ok,
    pass: u32 = 0,
    of: u32 = 0,
    reason: []const u8 = "",
    fails: []const []const u8 = &.{},

    fn whole(r: Result) bool {
        return r.state == .ok and r.pass == r.of and r.of > 0;
    }

    fn same(a: Result, b: Result) bool {
        return a.state == b.state and a.pass == b.pass and a.of == b.of;
    }

    fn show(r: Result, a: Allocator) ![]const u8 {
        if (r.state == .ok) return std.fmt.allocPrint(a, "{d}/{d}", .{ r.pass, r.of });
        return std.fmt.allocPrint(a, "{d}/{d} {t}", .{ r.pass, r.of, r.state });
    }

    fn read(s: []const u8) !Result {
        var it = std.mem.tokenizeAny(u8, s, "/ ");
        return .{
            .pass = try std.fmt.parseInt(u32, it.next() orelse return error.BadLine, 10),
            .of = try std.fmt.parseInt(u32, it.next() orelse return error.BadLine, 10),
            .state = if (it.next()) |x| std.meta.stringToEnum(State, x) orelse return error.BadLine else .ok,
        };
    }
};

const Job = struct {
    io: std.Io,
    page: []const u8,
    port: u16,
    root: []const u8,
    paths: []const []const u8,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),

    fn work(j: *Job) void {
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.paths.len) return;
            var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
            // Results point into it, and live as long as the program.
            j.results[i] = j.all(arena.allocator(), j.paths[i]) catch .{ .state = .crash };
        }
    }

    /// A page that names variants of itself is opened once for each, and they count together.
    fn all(j: *Job, a: Allocator, path: []const u8) !Result {
        const text = try std.Io.Dir.cwd().readFileAlloc(j.io, try std.fs.path.join(a, &.{ j.root, path }), a, .limited(16 << 20));
        var sum: ?Result = null;
        var fails: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitSequence(u8, text, "<meta name=");
        _ = it.next();
        while (it.next()) |m| {
            const rest = std.mem.trimStart(u8, m, "\"'");
            if (!std.mem.startsWith(u8, rest, "variant")) continue;
            const from = (std.mem.indexOf(u8, rest, "content=") orelse continue) + "content=".len;
            const quoted = rest[from] == '"' or rest[from] == '\'';
            const start = from + @intFromBool(quoted);
            const end = std.mem.indexOfAnyPos(u8, rest, start, if (quoted) rest[from .. from + 1] else " >") orelse continue;
            const r = try j.one(a, path, rest[start..end]);
            try fails.appendSlice(a, r.fails);
            const s = sum orelse Result{};
            sum = .{ .state = if (s.state == .ok) r.state else s.state, .pass = s.pass + r.pass, .of = s.of + r.of };
        }
        var out = sum orelse return j.one(a, path, "");
        out.fails = fails.items;
        return out;
    }

    fn one(j: *Job, a: Allocator, path: []const u8, variant: []const u8) !Result {
        const at = try std.fmt.allocPrint(a, "http://localhost:{d}/{s}{s}", .{ j.port, path, variant });
        const r = std.process.run(a, j.io, .{
            .argv = &.{ j.page, at },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(240), .clock = .awake } },
        }) catch |e| return if (e == error.Timeout) .{ .state = .hang } else e;
        if (r.term != .exited) return .{ .state = .crash };
        const Tree = struct { console: []const struct { page_text: []const u8 } = &.{} };
        const tree = std.json.parseFromSliceLeaky(Tree, a, r.stdout, .{ .ignore_unknown_fields = true }) catch return .{ .state = .crash };
        var out: Result = .{ .state = .unfinished };
        var fails: std.ArrayList([]const u8) = .empty;
        for (tree.console) |x| {
            if (std.mem.startsWith(u8, x.page_text, "WPT-DRIVE ")) continue;
            if (std.mem.startsWith(u8, x.page_text, "WPT-DONE ")) {
                var it = std.mem.tokenizeScalar(u8, x.page_text[9..], ' ');
                out.state = if (std.mem.eql(u8, it.next() orelse "", "0")) .ok else .@"error";
                out.pass = try std.fmt.parseInt(u32, it.next() orelse "", 10);
                out.of = try std.fmt.parseInt(u32, it.next() orelse "", 10);
                if (out.state != .ok) try fails.append(a, it.rest());
            } else try fails.append(a, if (std.mem.startsWith(u8, x.page_text, "WPT-FAIL ")) x.page_text[9..] else x.page_text);
        }
        out.fails = fails.items;
        return out;
    }
};

fn isTest(a: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    if (!std.mem.endsWith(u8, path, ".html") and !std.mem.endsWith(u8, path, ".htm")) return false;
    for ([_][]const u8{ "resources", "support", "tools", "common" }) |x| {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| if (std.mem.eql(u8, part, x)) return false;
    }
    const s = try dir.readFileAlloc(io, path, a, .limited(16 << 20));
    defer a.free(s);
    return std.mem.indexOf(u8, s, "testharness.js") != null;
}

/// Whether a refused connection explains all that is worse than it was.
fn lostConnection(r: Result, was: ?Result) bool {
    if (@import("builtin").os.tag != .macos) return false;
    var refused: u32 = 0;
    var requests: u32 = 0;
    for (r.fails) |f| {
        const plain = std.mem.indexOf(u8, f, "The site did not accept the connection.") != null or std.mem.indexOf(u8, f, "The connection failed.") != null;
        refused += @intFromBool(plain);
        requests += @intFromBool(plain or std.mem.indexOf(u8, f, "The request failed") != null);
    }
    const before = if (was) |x| .{ x.state, x.of -| x.pass } else .{ .ok, 0 };
    // A script that did not come takes all with it.
    if (r.state != before[0]) return refused > 0;
    return requests > 0 and requests >= (r.of -| r.pass) -| before[1];
}

/// More files than this without a connection are not the fault of the system.
const max_again = 5;

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The folder a file counts for.
fn area(path: []const u8) []const u8 {
    const parts: usize = if (std.mem.startsWith(u8, path, "html/")) 3 else if (std.mem.startsWith(u8, path, "dom/")) 2 else 1;
    var end: usize = 0;
    for (0..parts) |_| end = std.mem.indexOfScalarPos(u8, path, end + 1, '/') orelse return path[0..end];
    return path[0..end];
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.Usage;
    if (std.mem.eql(u8, args[1], "--serve")) {
        const server = try Server.start(std.heap.smp_allocator, io, args[2]);
        std.debug.print("http://localhost:{d}/\n", .{server.ports[0]});
        while (true) try io.sleep(.fromSeconds(3600), .awake);
    }
    var update = false;
    var only: []const u8 = "";
    for (args[3..]) |x| {
        if (std.mem.eql(u8, x, "--update")) update = true else if (std.mem.startsWith(u8, x, "--only=")) only = x["--only=".len..] else return error.Usage;
    }
    var dir = try std.Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]const u8) = .empty;
    var walk = try dir.walk(a);
    while (try walk.next(io)) |e| {
        if (e.kind != .file or std.mem.indexOf(u8, e.path, only) == null) continue;
        if (try isTest(std.heap.smp_allocator, io, dir, e.path)) try paths.append(a, try a.dupe(u8, e.path));
    }
    std.mem.sort([]const u8, paths.items, {}, less);

    // The list: what each reason means, then the files.
    var head: std.ArrayList(u8) = .empty;
    var reasons: std.StringHashMapUnmanaged(void) = .empty;
    var known: std.StringHashMapUnmanaged(Result) = .empty;
    const list = dir.readFileAlloc(io, "results.txt", a, .limited(16 << 20)) catch "";
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |l| {
        if (l[0] == '#') {
            try head.print(a, "{s}\n", .{l});
            if (std.mem.indexOf(u8, l, ": ")) |n| try reasons.put(a, l[2..n], {});
            continue;
        }
        var it = std.mem.splitScalar(u8, l, '\t');
        const path = it.next().?;
        var r = try Result.read(it.next() orelse return error.BadLine);
        r.reason = it.rest();
        try known.put(a, path, r);
    }

    const server = try Server.start(std.heap.smp_allocator, io, args[2]);
    var job: Job = .{ .io = io, .page = args[1], .port = server.ports[0], .root = args[2], .paths = paths.items, .results = try a.alloc(Result, paths.items.len) };
    const other = try std.Thread.spawn(.{}, Job.work, .{&job});
    job.work();
    other.join();

    var wrong: usize = 0;
    var again: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, head.items);
    const Sum = struct { files: u32 = 0, whole: u32 = 0, pass: u32 = 0, of: u32 = 0 };
    var sums: std.StringArrayHashMapUnmanaged(Sum) = .empty;
    var all: Sum = .{};
    for (paths.items, job.results) |p, first| {
        const was = known.fetchRemove(p);
        var r = first;
        // Zig 0.17.0 on macOS: a signal during a connect by name can end a good connection as refused.
        // Such a file is opened once more, and that is said.
        if (!(if (was) |x| first.same(x.value) else first.whole()) and lostConnection(first, if (was) |x| x.value else null)) {
            again += 1;
            std.debug.print("{s}: {s} without a connection, opened again\n", .{ p, try first.show(a) });
            for (first.fails[0..@min(first.fails.len, 5)]) |f| std.debug.print("  {s}\n", .{f});
            r = job.all(a, p) catch .{ .state = .crash };
        }
        const reason = if (was) |x| x.value.reason else "";
        try out.print(a, "{s}\t{s}{s}{s}\n", .{ p, try r.show(a), if (r.whole()) "" else "\t", if (r.whole()) "" else if (reason.len > 0) reason else "?" });
        const s = try sums.getOrPutValue(a, area(p), .{});
        for ([_]*Sum{ s.value_ptr, &all }) |x| {
            x.files += 1;
            x.whole += @intFromBool(r.whole());
            x.pass += r.pass;
            x.of += r.of;
        }
        const as_listed = if (was) |x| r.same(x.value) else false;
        const explained = r.whole() or reasons.contains(reason[0 .. std.mem.indexOfScalar(u8, reason, ':') orelse reason.len]);
        if (as_listed and explained) {
            if (only.len > 0) for (r.fails) |f| std.debug.print("  {s}\n", .{f});
            continue;
        }
        wrong += 1;
        if (update) continue;
        std.debug.print("{s}: {s}, listed as {s}{s}\n", .{ p, try r.show(a), if (was) |x| try x.value.show(a) else "nothing", if (explained) "" else ", without a reason" });
        for (r.fails[0..@min(r.fails.len, 5)]) |f| std.debug.print("  {s}\n", .{f});
    }
    if (only.len == 0) {
        var it = known.keyIterator();
        while (it.next()) |p| {
            wrong += 1;
            if (!update) std.debug.print("{s}: listed, but not there\n", .{p.*});
        }
        for (sums.keys(), sums.values()) |k, s| std.debug.print("{s:<40} {d:>4} of {d:>4} files whole, {d:>6} of {d:>6} subtests\n", .{ k, s.whole, s.files, s.pass, s.of });
    }
    std.debug.print("web-platform-tests: {d} of {d} files whole, {d} of {d} subtests\n", .{ all.whole, all.files, all.pass, all.of });
    if (again > 0) std.debug.print("{d} opened again for want of a connection\n", .{again});
    if (again > max_again) {
        std.debug.print("that is more than {d}\n", .{max_again});
        std.process.exit(1);
    }
    if (update and only.len == 0) return dir.writeFile(io, .{ .sub_path = "results.txt", .data = out.items });
    if (wrong > 0) {
        std.debug.print("{d} differ from testdata/wpt/results.txt\n", .{wrong});
        std.process.exit(1);
    }
}
