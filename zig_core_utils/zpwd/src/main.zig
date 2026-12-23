//! zpwd - print the name of the current directory, as GNU pwd does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zpwd [OPTION]...
    \\Print the full filename of the current working directory.
    \\
    \\  -L, --logical     use PWD from environment, even if it contains symlinks
    \\  -P, --physical    avoid all symlinks
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\If no option is specified, -P is assumed.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpwd", help, run);
}

/// $PWD, if it is an absolute name of this directory without "." and "..".
fn fromEnvironment() ?[]const u8 {
    const w = core.getenv("PWD") orelse return null;
    if (w.len == 0 or w[0] != '/') return null;
    var it = std.mem.splitScalar(u8, w, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return null;
    const a = sys.stat(w) catch return null;
    const b = sys.stat(".") catch return null;
    return if (a.same(b)) w else null;
}

fn run(args: []const []const u8) u8 {
    const O = enum { logical, physical, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .logical, .s = 'L', .l = "logical" },
        .{ .id = .physical, .s = 'P', .l = "physical" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var logical = core.getenv("POSIXLY_CORRECT") != null;
    while (p.next()) |x| switch (x.id) {
        .logical => logical = true,
        .physical => logical = false,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.warn("ignoring non-option arguments", .{});
    if (logical) if (fromEnvironment()) |w| {
        core.out.print("{s}\n", .{w});
        return 0;
    };
    const d = climb() catch |e| {
        // Nothing leads here from above once the directory has been removed.
        if (e == error.ENOENT) core.die(1, "couldn't find directory entry in {f} with matching i-node", .{core.qa("..")});
        core.dieErr(1, e, "cannot get the current directory", .{});
    };
    core.out.print("{s}\n", .{d});
    return 0;
}

/// The name from the kernel; where it gives none, because the name is too long, from
/// finding each directory in the one above it.
fn climb() sys.Error![]const u8 {
    const buf = core.alloc(u8, 65536);
    if (sys.getcwd(buf)) |d| return d else |e| if (e != error.ENAMETOOLONG and e != error.ERANGE) return e;
    const root = try sys.stat("/");
    var name: []const u8 = "";
    var here = try sys.open(".", .{ .directory = true });
    while (true) {
        const st = try sys.fstat(here);
        if (st.same(root)) return if (name.len == 0) "/" else name;
        const up = try sys.openAt(here, "..", .{ .directory = true });
        sys.close(here);
        here = up;
        var d: sys.Dir = .{ .fd = try sys.openAt(up, ".", .{ .directory = true }) };
        defer d.deinit();
        const leaf = while (try d.nextChild()) |x| {
            const s = sys.statAt(up, x.name, .nofollow) catch continue;
            if (s.same(st)) break core.dupe(x.name);
        } else return error.ENOENT;
        name = std.mem.concat(core.arena, u8, &.{ "/", leaf, name }) catch core.oom();
    }
}
