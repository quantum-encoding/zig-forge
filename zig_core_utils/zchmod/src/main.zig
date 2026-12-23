//! zchmod - change file mode bits, as GNU chmod does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const Walk = core.fs.Walk;

pub const std_options = core.std_options;

const help =
    \\Usage: zchmod [OPTION]... MODE[,MODE]... FILE...
    \\  or:  zchmod [OPTION]... OCTAL-MODE FILE...
    \\  or:  zchmod [OPTION]... --reference=RFILE FILE...
    \\Change the mode of each FILE to MODE.
    \\With --reference, change the mode of each FILE to that of RFILE.
    \\
    \\  -c, --changes          like verbose but report only when a change is made
    \\  -f, --silent, --quiet  suppress most error messages
    \\  -v, --verbose          output a diagnostic for every file processed
    \\      --dereference      affect the referent of each symbolic link,
    \\                         rather than the symbolic link itself
    \\  -h, --no-dereference   affect each symbolic link, rather than the referent
    \\      --no-preserve-root  do not treat '/' specially (the default)
    \\      --preserve-root    fail to operate recursively on '/'
    \\      --reference=RFILE  use RFILE's mode instead of specifying MODE values;
    \\                         RFILE is always dereferenced if a symbolic link
    \\  -R, --recursive        change files and directories recursively
    \\
    \\These say how -R goes through a hierarchy; the last one given takes effect:
    \\  -H                     if a command line argument is a symbolic link to a
    \\                         directory, traverse it (default)
    \\  -L                     traverse every symbolic link to a directory encountered
    \\  -P                     do not traverse any symbolic links
    \\
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\Each MODE is of the form '[ugoa]*([-+=]([rwxXst]*|[ugo]))+|[-+=][0-7]+'.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zchmod", help, run);
}

const O = enum { mode, changes, quiet, verbose, deref, no_deref, root, no_root, reference, recurse, H, L, P, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .changes, .s = 'c', .l = "changes" },
    .{ .id = .deref, .l = "dereference" },
    .{ .id = .recurse, .s = 'R', .l = "recursive" },
    .{ .id = .no_deref, .s = 'h', .l = "no-dereference" },
    .{ .id = .no_root, .l = "no-preserve-root" },
    .{ .id = .root, .l = "preserve-root" },
    .{ .id = .quiet, .s = 'f', .l = "quiet" },
    .{ .id = .reference, .l = "reference", .arg = .required },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .H, .s = 'H' },
    .{ .id = .L, .s = 'L' },
    .{ .id = .P, .s = 'P' },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ modeOptions("rwxXstugoa,+=01234567");

/// "-w" and the like are modes, not options: each letter takes the rest of its word.
fn modeOptions(comptime letters: []const u8) [letters.len]P.Opt {
    var r: [letters.len]P.Opt = undefined;
    for (letters, &r) |c, *o| o.* = .{ .id = .mode, .s = c, .arg = .optional };
    return r;
}

const Changer = struct {
    mode: core.mode.Mode,
    umask: u32,
    /// The mode was given like an option, where forgetting the umask is easy.
    surprises: bool = false,
    recurse: bool = false,
    deref: ?bool = null,
    follow: core.fs.Follow = .operands,
    quiet: bool = false,
    report: core.fs.Report = .off,
    root: ?sys.Stat = null,

    fn failed(c: *const Changer, e: sys.Error, comptime fmt: []const u8, args: anytype) void {
        if (!c.quiet) core.fail(e, fmt, args);
    }

    fn one(c: *const Changer, w: *Walk, e: Walk.Entry) bool {
        const path = core.qa(e.path);
        const out = core.out;
        var st = e.st;
        const known = switch (e.kind) {
            .post => return true,
            .no_stat => n: {
                c.failed(e.err, "cannot access {f}", .{path});
                break :n false;
            },
            .unreadable => n: {
                c.failed(e.err, "cannot read directory {f}", .{path});
                break :n false;
            },
            .cycle => if (c.follow != .always) {
                core.fs.warnCycle(e.path);
                return false;
            } else true,
            .pre => true,
            .node => n: {
                if (!st.isLink()) break :n true;
                if (e.followed) {
                    if (c.deref == false) break :n true;
                    if (!c.quiet) core.warn("cannot operate on dangling symlink {f}", .{path});
                    break :n false;
                }
                if (c.deref != true) break :n true;
                st = sys.statAt(e.dir, e.name, .follow) catch |err| {
                    c.failed(err, "cannot dereference {f}", .{path});
                    break :n false;
                };
                break :n true;
            },
        };
        if (!known) {
            if (c.report == .all) out.print("{f} could not be accessed\n", .{path});
            return false;
        }
        if (c.root) |r| if (st.same(r)) {
            core.fs.warnRoot(e.path);
            w.skip();
            return false;
        };

        const old = st.perm();
        const new = c.mode.apply(old, st.isDir(), c.umask);
        const follow = c.deref orelse (e.followed or e.level == 0);
        const r = if (follow) sys.chmodAt(e.dir, e.name, new) else sys.chmodNoFollowAt(e.dir, e.name, new);
        r catch |err| {
            // Links have no mode of their own; that is not a failure.
            if (err == error.EOPNOTSUPP) {
                if (c.report == .all) out.print("neither symbolic link {f} nor referent has been changed\n", .{path});
                return true;
            }
            c.failed(err, "changing permissions of {f}", .{path});
            if (c.report == .all) {
                out.print("failed to change mode of {f} from ", .{path});
                put(old);
                out.write(" to ");
                put(new);
                out.write("\n");
            }
            return false;
        };
        if (c.report != .off) c.say(e, old, new, follow);
        if (c.surprises) {
            const plain = c.mode.apply(old, st.isDir(), 0);
            if (new & ~plain != 0) {
                core.warn("{f}: new permissions are {s}, not {s}", .{ core.qf(e.path), core.mode.text(new), core.mode.text(plain) });
                return false;
            }
        }
        return true;
    }

    fn say(c: *const Changer, e: Walk.Entry, old: u32, new: u32, follow: bool) void {
        const path = core.qa(e.path);
        var now = new;
        if (new & 0o7000 != 0) {
            // The kernel may have dropped these bits without a word.
            if (sys.statAt(e.dir, e.name, if (follow) .follow else .nofollow)) |s| {
                now = s.perm();
            } else |err| {
                c.failed(err, "getting new attributes of {f}", .{path});
                now = old;
            }
        }
        if (now != old) {
            core.out.print("mode of {f} changed from ", .{path});
            put(old);
            core.out.write(" to ");
            put(new);
            core.out.write("\n");
        } else if (c.report == .all) {
            core.out.print("mode of {f} retained as ", .{path});
            put(new);
            core.out.write("\n");
        }
    }
};

fn put(m: u32) void {
    core.out.print("{o:0>4} ({s})", .{ m, core.mode.text(m) });
}

fn run(args: []const []const u8) u8 {
    var c: Changer = .{ .mode = .{}, .umask = sys.getUmask() };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var reference: ?[]const u8 = null;
    var keep_root = false;
    var p: P = .init(args, &options);
    while (p.next()) |x| switch (x.id) {
        .mode => {
            // The whole word is the mode; several words add up.
            if (text.items.len > 0) text.append(core.arena, ',') catch core.oom();
            text.appendSlice(core.arena, p.args[p.i - 1]) catch core.oom();
            c.surprises = true;
        },
        .changes => c.report = .changes,
        .quiet => c.quiet = true,
        .verbose => c.report = .all,
        .deref => c.deref = true,
        .no_deref => c.deref = false,
        .root => keep_root = true,
        .no_root => keep_root = false,
        .reference => reference = x.value,
        .recurse => c.recurse = true,
        .H => c.follow = .operands,
        .L => c.follow = .always,
        .P => c.follow = .never,
        .help => core.help(),
        .version => core.version(),
    };
    if (c.recurse and c.follow == .never) {
        if (c.deref == true) core.die(1, "-R --dereference requires either -H or -L", .{});
        c.deref = false;
    }
    if (reference != null and text.items.len > 0)
        core.usageErr(1, "cannot combine mode and --reference options", .{});
    var files: []const []const u8 = p.operands.items;
    var word: ?[]const u8 = if (text.items.len > 0) text.items else null;
    if (reference == null and word == null and files.len > 0) {
        word = files[0];
        files = files[1..];
    }
    if (files.len == 0) {
        if (word) |m| if (text.items.len == 0)
            core.usageErr(1, "missing operand after {f}", .{core.q(m)});
        core.usageErr(1, "missing operand", .{});
    }
    if (reference) |r| {
        const st = sys.stat(r) catch |e| core.dieErr(1, e, "failed to get attributes of {f}", .{core.qa(r)});
        c.mode = .{ .octal = st.perm(), .explicit = true };
    } else c.mode = core.mode.Mode.parse(word.?) orelse core.usageErr(1, "invalid mode: {f}", .{core.q(word.?)});
    if (c.recurse and keep_root) c.root = sys.lstat("/") catch |e|
        core.dieErr(1, e, "failed to get attributes of '/'", .{});

    var ok = true;
    var w: Walk = .{ .operands = files, .recurse = c.recurse, .follow = c.follow };
    while (w.next()) |e| if (!c.one(&w, e)) {
        ok = false;
    };
    return if (ok) 0 else 1;
}
