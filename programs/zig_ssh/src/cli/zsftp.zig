//! zsftp: looks at the files of another machine and moves them, command by command.

const std = @import("std");
const ssh = @import("zig_ssh");
const login = @import("login.zig");
const Remote = @import("remote.zig").Remote;
const system = ssh.system;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const say = login.say;
const fail = login.fail;
const shown = ssh.text.shown;

const usage =
    \\zsftp [options] [user@]host
    \\
++ "\n" ++ login.Options.help ++
    \\  -b                 commands from stdin without a prompt; ends at the first that fails
    \\
;

const commands =
    \\ls [-l] [PATH]             list a directory
    \\cd PATH, pwd               change, show the directory there
    \\lcd PATH, lpwd             change, show the directory here
    \\get [-r] [-c] FROM [TO]    copy from there; -r directories, -c times and permissions
    \\put [-r] [-c] FROM [TO]    copy to there
    \\mkdir PATH, rmdir PATH     make, remove a directory
    \\rm PATH                    remove a file
    \\mv FROM TO                 rename
    \\ln TARGET LINK             make a symbolic link
    \\chmod MODE PATH            set permissions, in octal
    \\exit                       end
    \\
;

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    const io = if (login.one_thread) alone.io() else init.io;
    return run(init, io) catch |e| {
        if (e != error.Told) say("zsftp: {t}", .{e});
        return 255;
    };
}

fn run(init: std.process.Init, io: Io) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var options: login.Options = .{};
    var script = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        if (try options.take(arena, args, &i)) continue;
        if (std.mem.eql(u8, args[i], "-b")) {
            script = true;
        } else if (std.mem.eql(u8, args[i], "-h") or std.mem.eql(u8, args[i], "--help")) {
            try system.writeAll(1, usage ++ "\n" ++ commands);
            return 0;
        } else return fail("unknown option {s}\n\n{s}", .{ args[i], usage });
        i += 1;
    }
    if (args.len - i != 1) return fail("{s}", .{usage});
    try options.setDestination(args[i]);

    var ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &ignore, null);
    const c = try login.Connection.open(init, io, &options);
    defer c.close();
    const r = try Remote.open(c);
    defer r.close();
    var directory: std.ArrayList(u8) = .empty;
    try directory.appendSlice(arena, r.realPath(arena, ".") catch |e| return if (e == error.Refused) fail("no home directory: {s}", .{r.why()}) else e);

    const prompt = !script and system.isTerminal(0);
    var lines: Lines = .{};
    while (true) {
        if (prompt) try system.writeAll(1, "zsftp> ");
        const line = (lines.next() catch |e| return fail("cannot read a command: {t}", .{e})) orelse return 0;
        var line_arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer line_arena.deinit();
        var s: Shell = .{ .r = r, .io = io, .gpa = arena, .arena = line_arena.allocator(), .directory = &directory, .quiet = !prompt };
        const result = s.command(line) catch |e| switch (e) {
            error.Told, error.OutOfMemory => return e,
            error.Refused => said: {
                say("{s}", .{r.why()});
                break :said .failed;
            },
            else => said: {
                say("{t}", .{e});
                break :said .failed;
            },
        };
        switch (result) {
            .ok => {},
            .failed => if (script) return 1,
            .exit => return 0,
        }
    }
}

const Lines = struct {
    buf: [8192]u8 = undefined,
    from: usize = 0,
    to: usize = 0,

    fn next(l: *Lines) !?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, l.buf[l.from..l.to], '\n')) |n| {
                defer l.from += n + 1;
                return l.buf[l.from..][0..n];
            }
            std.mem.copyForwards(u8, &l.buf, l.buf[l.from..l.to]);
            l.to -= l.from;
            l.from = 0;
            if (l.to == l.buf.len) return error.LineTooLong;
            const n = try system.read(0, l.buf[l.to..]);
            if (n == 0) {
                if (l.to == 0) return null;
                defer l.to = 0;
                return l.buf[0..l.to];
            }
            l.to += n;
        }
    }
};

/// Words of a command: in quotes, or with a backslash before what is meant as it is.
fn words(arena: Allocator, line: []const u8) (Allocator.Error || error{MissingQuote})![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\' and quote != '\'' and i + 1 < line.len) {
            i += 1;
            try word.append(arena, line[i]);
            in_word = true;
        } else if (quote) |q| {
            if (c == q) quote = null else try word.append(arena, c);
        } else switch (c) {
            '"', '\'' => {
                quote = c;
                in_word = true;
            },
            ' ', '\t', '\r' => if (in_word) {
                try out.append(arena, try word.toOwnedSlice(arena));
                in_word = false;
            },
            else => {
                try word.append(arena, c);
                in_word = true;
            },
        }
    }
    if (quote != null) return error.MissingQuote;
    if (in_word) try out.append(arena, try word.toOwnedSlice(arena));
    return out.items;
}

test words {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "put", "a b", "c d", "e\"f", "", "x\\y" }), try words(a, "  put \"a b\" c\\ d\t'e\"f' \"\" 'x\\y'\r"));
    try std.testing.expectError(error.MissingQuote, words(a, "'a"));
    try std.testing.expectEqual(0, (try words(a, "  ")).len);
}

const Shell = struct {
    r: *Remote,
    io: Io,
    /// For `directory`, which outlives the command.
    gpa: Allocator,
    arena: Allocator,
    directory: *std.ArrayList(u8),
    quiet: bool,

    const Result = enum { ok, failed, exit };
    const Command = enum { ls, cd, pwd, lcd, lpwd, get, put, mkdir, rmdir, rm, mv, ln, chmod, exit, quit, bye, help, @"?" };

    fn there(s: *Shell, path: []const u8) ![]const u8 {
        return if (path.len != 0 and path[0] == '/') path else std.fs.path.join(s.arena, &.{ s.directory.items, path });
    }

    fn print(_: *Shell, comptime format: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        var w: login.FdWriter = .init(1, &buf);
        try w.writer.print(format ++ "\n", args);
        try w.writer.flush();
    }

    fn command(s: *Shell, line: []const u8) !Result {
        const all = try words(s.arena, line);
        if (all.len == 0 or all[0].len == 0 or all[0][0] == '#') return .ok;
        const what = std.meta.stringToEnum(Command, all[0]) orelse {
            say("unknown command {f}; help lists them", .{shown(all[0])});
            return .failed;
        };
        var o: Remote.Options = .{ .quiet = s.quiet };
        var long = false;
        var args = all[1..];
        while (args.len != 0 and args[0].len == 2 and args[0][0] == '-') : (args = args[1..]) switch (args[0][1]) {
            'r' => o.recursive = true,
            'c' => o.preserve = true,
            'l' => long = true,
            '-' => {
                args = args[1..];
                break;
            },
            else => {
                say("unknown option {f}", .{shown(args[0])});
                return .failed;
            },
        };
        const count: [2]usize = switch (what) {
            .pwd, .lpwd, .exit, .quit, .bye, .help, .@"?" => .{ 0, 0 },
            .ls => .{ 0, 1 },
            .cd, .lcd, .mkdir, .rmdir, .rm => .{ 1, 1 },
            .get, .put => .{ 1, 2 },
            .mv, .ln, .chmod => .{ 2, 2 },
        };
        if (args.len < count[0] or args.len > count[1]) {
            say("{t} takes {d} to {d} names; help says which", .{ what, count[0], count[1] });
            return .failed;
        }
        const r = s.r;
        switch (what) {
            .exit, .quit, .bye => return .exit,
            .help, .@"?" => try system.writeAll(1, commands),
            .pwd => try s.print("{f}", .{shown(s.directory.items)}),
            .lpwd => {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                try s.print("{f}", .{shown(buf[0..try Io.Dir.cwd().realPathFile(s.io, ".", &buf)])});
            },
            .lcd => try std.process.setCurrentPath(s.io, args[0]),
            .cd => {
                const path = try r.realPath(s.arena, try s.there(args[0]));
                if ((try r.stat(path)).kind() != .directory) {
                    say("not a directory", .{});
                    return .failed;
                }
                s.directory.clearRetainingCapacity();
                try s.directory.appendSlice(s.gpa, path);
            },
            .ls => {
                const path = try s.there(if (args.len == 1) args[0] else ".");
                const single = if (std.mem.indexOfAny(u8, path, "*?") == null and (try r.stat(path)).kind() == .directory) false else true;
                if (single) {
                    for (try r.expand(s.arena, path)) |p| try s.entry(p, try r.lstat(p), long);
                } else for (try r.list(s.arena, path)) |e| try s.entry(e.name, e.attrs, long);
            },
            .mkdir => try r.do(.{ .mkdir = .{ .path = try s.there(args[0]) } }),
            .rmdir => try r.do(.{ .rmdir = try s.there(args[0]) }),
            .rm => for (try r.expand(s.arena, try s.there(args[0]))) |p| try r.do(.{ .remove = p }),
            .mv => {
                const from = try s.there(args[0]);
                const to = try s.there(args[1]);
                // Replaces a file, as mv does; the plain request does not.
                try r.do(if (r.client.extensions.?.posix_rename) .{ .posix_rename = .{ .from = from, .to = to } } else .{ .rename = .{ .from = from, .to = to } });
            },
            .ln => try r.do(.{ .symlink = .{ .target = args[0], .link = try s.there(args[1]) } }),
            .chmod => {
                const mode = std.fmt.parseInt(u32, args[0], 8) catch 0o10000;
                if (mode > 0o7777) {
                    say("not permissions: {f}", .{shown(args[0])});
                    return .failed;
                }
                try r.do(.{ .setstat = .{ .path = try s.there(args[1]), .attrs = .{ .permissions = mode } } });
            },
            .get => {
                const from = try r.expand(s.arena, try s.there(args[0]));
                const to = if (args.len == 2) args[1] else ".";
                const into = if (Io.Dir.cwd().statFile(s.io, to, .{})) |st| st.kind == .directory else |_| false;
                if (from.len > 1 and !into) {
                    say("{f}: is not a directory", .{shown(to)});
                    return .failed;
                }
                var done = true;
                for (from) |p| if (!try r.get(p, if (into) try s.inside(to, p) else to, o)) {
                    done = false;
                };
                return if (done) .ok else .failed;
            },
            .put => {
                const to = try s.there(if (args.len == 2) args[1] else ".");
                const into = if (r.stat(to)) |a| a.kind() == .directory else |e| if (e == error.Refused) false else return e;
                return if (try r.put(args[0], if (into) try s.inside(to, args[0]) else to, o)) .ok else .failed;
            },
        }
        return .ok;
    }

    fn inside(s: *Shell, dir: []const u8, path: []const u8) ![]const u8 {
        const base = std.fs.path.basename(path);
        return if (ssh.sftp.isPlainName(base)) std.fs.path.join(s.arena, &.{ dir, base }) else dir;
    }

    fn entry(s: *Shell, name: []const u8, a: ssh.sftp.Attrs, long: bool) !void {
        if (!long) return s.print("{f}", .{shown(name)});
        var buf: [200]u8 = undefined;
        try s.print("{s}{f}", .{ ssh.listing.line(&buf, "", a, 1), shown(name) });
    }
};
