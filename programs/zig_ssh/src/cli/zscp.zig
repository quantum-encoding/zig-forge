//! zscp: copies files to another machine or from it, over SFTP.

const std = @import("std");
const ssh = @import("zig_ssh");
const login = @import("login.zig");
const Remote = @import("remote.zig").Remote;
const Io = std.Io;
const say = login.say;
const fail = login.fail;
const shown = ssh.text.shown;

const usage =
    \\zscp [options] [user@]host:path... path
    \\zscp [options] path... [user@]host:path
    \\
++ "\n" ++ login.Options.help ++
    \\  -r                 copy directories with what is in them
    \\  -c                 keep times and permissions
    \\  -q                 no progress
    \\
    \\Paths there start at the home directory; * and ? work in their last part.
    \\A path here that has a : is written ./like:this.
    \\
;

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    const io = if (login.one_thread) alone.io() else init.io;
    return run(init, io) catch |e| {
        if (e != error.Told) say("zscp: {t}", .{e});
        return 255;
    };
}

/// `host` and `path` of `host:path`; null for a path here.
fn split(text: []const u8) ?[2][]const u8 {
    const from = if (std.mem.indexOfScalar(u8, text, '[')) |b| if (b == 0 or text[b - 1] == '@') std.mem.indexOfScalarPos(u8, text, b, ']') orelse 0 else 0 else 0;
    const colon = std.mem.indexOfScalarPos(u8, text, from, ':') orelse return null;
    if (colon == 0) return null;
    if (std.mem.indexOfScalar(u8, text[0..colon], '/') != null) return null;
    const path = text[colon + 1 ..];
    return .{ text[0..colon], if (path.len == 0) "." else path };
}

test split {
    const eql = std.testing.expectEqualDeep;
    const Two = [2][]const u8;
    try eql(@as(?Two, null), split("a"));
    try eql(@as(?Two, null), split("./a:b"));
    try eql(@as(?Two, null), split("/a:b"));
    try eql(@as(?Two, null), split(":b"));
    try eql(@as(Two, .{ "h", "." }), split("h:").?);
    try eql(@as(Two, .{ "u@h", "/a:b" }), split("u@h:/a:b").?);
    try eql(@as(Two, .{ "u@[::1]", "x" }), split("u@[::1]:x").?);
    try eql(@as(Two, .{ "[::1]", "x" }), split("[::1]:x").?);
    try eql(@as(Two, .{ "h", "a[1]:b" }), split("h:a[1]:b").?);
}

/// OpenSSH's scp takes `~/x` too, and SFTP starts at home.
fn atHome(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, "~")) return ".";
    if (!std.mem.startsWith(u8, path, "~/")) return path;
    const rest = std.mem.trimStart(u8, path[2..], "/");
    return if (rest.len == 0) "." else rest;
}

fn run(init: std.process.Init, io: Io) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var options: login.Options = .{};
    var copy: Remote.Options = .{};
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        if (try options.take(arena, args, &i)) continue;
        const eql = std.mem.eql;
        if (eql(u8, args[i], "-r")) {
            copy.recursive = true;
        } else if (eql(u8, args[i], "-c")) {
            copy.preserve = true;
        } else if (eql(u8, args[i], "-q")) {
            copy.quiet = true;
        } else if (eql(u8, args[i], "-h") or eql(u8, args[i], "--help")) {
            try ssh.system.writeAll(1, usage);
            return 0;
        } else return fail("unknown option {s}\n\n{s}", .{ args[i], usage });
        i += 1;
    }
    if (args.len - i < 2) return fail("{s}", .{usage});
    const sources = args[i .. args.len - 1];
    const target = args[args.len - 1];

    const upload = split(target);
    const host = if (upload) |u| u[0] else (split(sources[0]) orelse return fail("neither {s} nor {s} is on another machine", .{ sources[0], target }))[0];
    for (sources) |s| {
        const remote = split(s);
        if (upload != null and remote != null) return fail("{s}: only one side can be on another machine", .{s});
        if (upload == null and (remote == null or !std.mem.eql(u8, remote.?[0], host))) return fail("{s}: all sources have to be on {s}", .{ s, host });
    }
    try options.setDestination(host);

    var ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &ignore, null);
    const c = try login.Connection.open(init, io, &options);
    defer c.close();
    const r = try Remote.open(c);
    defer r.close();

    var all = true;
    if (upload) |u| {
        const to = atHome(u[1]);
        const into = if (r.stat(to)) |a| a.kind() == .directory else |e| if (e == error.Refused) false else return e;
        if (!into and (sources.len > 1 or to[to.len - 1] == '/')) return fail("{f}: is not a directory there", .{shown(to)});
        for (sources) |s| {
            if (!try r.put(s, if (into) try inside(arena, to, s) else to, copy)) all = false;
        }
    } else {
        const into = if (Io.Dir.cwd().statFile(io, target, .{})) |s| s.kind == .directory else |_| false;
        var paths: std.ArrayList([]const u8) = .empty;
        for (sources) |s| {
            const path = atHome(split(s).?[1]);
            try paths.appendSlice(arena, r.expand(arena, path) catch |e| switch (e) {
                error.Refused => {
                    say("{f}: {s}", .{ shown(path), r.why() });
                    all = false;
                    continue;
                },
                else => return e,
            });
        }
        if (!into and (paths.items.len > 1 or target[target.len - 1] == '/')) return fail("{s}: is not a directory", .{target});
        for (paths.items) |p| {
            if (!try r.get(p, if (into) try inside(arena, target, p) else target, copy)) all = false;
        }
    }
    return @intFromBool(!all);
}

/// Where a copy of `path` goes in the directory `dir`; into it, if `path` has no name of its own.
fn inside(arena: std.mem.Allocator, dir: []const u8, path: []const u8) ![]const u8 {
    const base = std.fs.path.basename(path);
    return if (ssh.sftp.isPlainName(base)) std.fs.path.join(arena, &.{ dir, base }) else dir;
}
