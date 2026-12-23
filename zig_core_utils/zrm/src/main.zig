//! zrm - remove files and directories, as GNU rm does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zrm [OPTION]... [FILE]...
    \\Remove (unlink) the FILE(s).
    \\
    \\  -f, --force           ignore nonexistent files and arguments, never prompt
    \\  -i                    prompt before every removal
    \\  -I                    prompt once before removing more than three files, or
    \\                          when removing recursively
    \\      --interactive[=WHEN]  prompt according to WHEN: never, once (-I), or
    \\                          always (-i); without WHEN, prompt always
    \\      --one-file-system  when removing a hierarchy recursively, skip any
    \\                          directory that is on a file system different from
    \\                          that of the corresponding command line argument
    \\      --no-preserve-root  do not treat '/' specially
    \\      --preserve-root   do not remove '/' (default)
    \\  -r, -R, --recursive   remove directories and their contents recursively
    \\  -d, --dir             remove empty directories
    \\  -v, --verbose         explain what is being done
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\By default, rm does not remove directories.  Use the --recursive (-r or -R)
    \\option to remove each listed directory, too, along with all of its contents.
    \\
    \\To remove a file whose name starts with a '-', for example '-foo', use
    \\  zrm -- -foo
    \\or
    \\  zrm ./-foo
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zrm", help, run);
}

const O = enum { force, always, once, interactive, one_fs, no_root, root, recursive, dir, verbose, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .always, .s = 'i' },
    .{ .id = .once, .s = 'I' },
    .{ .id = .interactive, .l = "interactive", .arg = .optional },
    .{ .id = .one_fs, .l = "one-file-system" },
    .{ .id = .no_root, .l = "no-preserve-root" },
    .{ .id = .root, .l = "preserve-root", .arg = .optional },
    .{ .id = .recursive, .s = 'r', .l = "recursive" },
    .{ .id = .recursive, .s = 'R' },
    .{ .id = .dir, .s = 'd', .l = "dir" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const When = enum { never, once, always };

fn run(args: []const []const u8) u8 {
    var o: core.remove.Options = .{};
    var when: ?When = null;
    var once = false;
    var keep_root = true;
    var p: P = .init(args, &options);
    p.hint = hintDash;
    while (p.next()) |x| switch (x.id) {
        .force => {
            o.force = true;
            when = .never;
            once = false;
        },
        .always => {
            o.force = false;
            when = .always;
            once = false;
        },
        .once => {
            o.force = false;
            when = .never;
            once = true;
        },
        .interactive => {
            const w = if (x.value) |v| core.opts.choice(When, "--interactive", v, &.{
                .{ "never", .never }, .{ "no", .never },   .{ "none", .never },
                .{ "once", .once },   .{ "always", .always }, .{ "yes", .always },
            }, 1) else .always;
            once = w == .once;
            when = if (w == .always) .always else .never;
            if (w != .never) o.force = false;
        },
        .one_fs => o.one_file_system = true,
        .no_root => {
            if (std.mem.indexOf(u8, p.args[p.i - 1], "--no-preserve-root") == null)
                core.die(1, "you may not abbreviate the --no-preserve-root option", .{});
            keep_root = false;
        },
        .root => {
            if (x.value) |v| if (!std.mem.eql(u8, v, "all"))
                core.die(1, "unrecognized --preserve-root argument: {f}", .{core.qa(v)});
            keep_root = true;
        },
        .recursive => o.recursive = true,
        .dir => o.empty_dirs = true,
        .verbose => o.verbose = true,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if (files.len == 0) {
        if (o.force) return 0;
        core.usageErr(1, "missing operand", .{});
    }
    o.prompt = if (when) |w| (if (w == .always) .always else .never) else if (sys.isatty(0)) .protected else .never;
    if (o.recursive and keep_root) o.root = sys.lstat("/") catch |e|
        core.dieErr(1, e, "failed to get attributes of '/'", .{});
    if (once and (o.recursive or files.len > 3)) {
        const s: []const u8 = if (files.len == 1) "" else "s";
        const how: []const u8 = if (o.recursive) " recursively" else "";
        if (!core.remove.ask("remove {d} argument{s}{s}? ", .{ files.len, s, how })) return 0;
    }
    var r: core.remove.Remover = .{ .o = o };
    for (files) |f| {
        const bare = std.mem.trimEnd(u8, f, "/");
        const last = bare[if (std.mem.lastIndexOfScalar(u8, bare, '/')) |k| k + 1 else 0..];
        if (o.recursive and (std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, ".."))) {
            core.warn("refusing to remove '.' or '..' directory: skipping {f}", .{core.qa(f)});
            r.ok = false;
            continue;
        }
        r.remove(f);
    }
    return if (r.ok) 0 else 1;
}

/// For "rm -x" where a file "-x" exists, say how to remove it.
fn hintDash(args: []const []const u8) void {
    for (args) |a| {
        if (a.len > 1 and a[0] == '-' and a[1] != '-') if (sys.lstat(a)) |_| {
            core.errOut().print("Try '{s} ./{f}' to remove the file {f}.\n", .{ core.name, core.qf(a), core.qa(a) });
            return;
        } else |_| {};
    }
}
