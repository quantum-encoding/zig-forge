//! zcp - copy files and directories, as GNU cp does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const copy = core.copy;

pub const std_options = core.std_options;

const help =
    \\Usage: zcp [OPTION]... [-T] SOURCE DEST
    \\  or:  zcp [OPTION]... SOURCE... DIRECTORY
    \\  or:  zcp [OPTION]... -t DIRECTORY SOURCE...
    \\Copy SOURCE to DEST, or multiple SOURCE(s) to DIRECTORY.
    \\
    \\  -a, --archive                same as -dR --preserve=all
    \\      --attributes-only        don't copy the file data, just the attributes
    \\      --backup[=CONTROL]       make a backup of each existing destination file
    \\  -b                           like --backup but does not accept an argument
    \\      --copy-contents          copy contents of special files when recursive
    \\  -d                           same as --no-dereference --preserve=links
    \\  -f, --force                  if an existing destination file cannot be
    \\                                 opened, remove it and try again
    \\  -i, --interactive            prompt before overwrite
    \\  -H                           follow command-line symbolic links in SOURCE
    \\  -l, --link                   hard link files instead of copying
    \\  -L, --dereference            always follow symbolic links in SOURCE
    \\  -n, --no-clobber             (deprecated) silently skip existing files
    \\  -P, --no-dereference         never follow symbolic links in SOURCE
    \\  -p                           same as --preserve=mode,ownership,timestamps
    \\      --preserve[=ATTR_LIST]   preserve the specified attributes:
    \\                                 mode, ownership, timestamps, links, all
    \\      --no-preserve=ATTR_LIST  don't preserve the specified attributes
    \\      --parents                use full source file name under DIRECTORY
    \\  -R, -r, --recursive          copy directories recursively
    \\      --reflink[=WHEN]         control clone/CoW copies: always, auto, never
    \\      --remove-destination     remove each existing destination file before
    \\                                 attempting to open it
    \\      --sparse=WHEN            control creation of sparse files:
    \\                                 always, auto, never
    \\      --strip-trailing-slashes  remove any trailing slashes from each SOURCE
    \\  -s, --symbolic-link          make symbolic links instead of copying
    \\  -S, --suffix=SUFFIX          override the usual backup suffix
    \\  -t, --target-directory=DIRECTORY  copy all SOURCE arguments into DIRECTORY
    \\  -T, --no-target-directory    treat DEST as a normal file
    \\      --update[=UPDATE]        control which existing files are updated:
    \\                                 all, none, none-fail, older (default)
    \\  -u                           equivalent to --update[=older]
    \\  -v, --verbose                explain what is being done
    \\  -x, --one-file-system        stay on this file system
    \\  -Z, --context[=CTX]          accepted and ignored
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
    \\On macOS extended attributes, resource forks and tags are copied, and with -p
    \\access control lists and flags, as by the cp there; --no-preserve=xattr leaves
    \\attributes out. On Linux neither is copied.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcp", help, run);
}

const O = enum {
    archive, attributes_only, backup, b, contents, d, force, interactive, h, link, deref, no_clobber, no_deref, p,
    preserve, no_preserve, parents, recursive, reflink, remove_dest, sparse, strip, symbolic, suffix, target, no_target,
    update, u, verbose, one_fs, context, debug, help, version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .archive, .s = 'a', .l = "archive" },
    .{ .id = .attributes_only, .l = "attributes-only" },
    .{ .id = .backup, .l = "backup", .arg = .optional },
    .{ .id = .b, .s = 'b' },
    .{ .id = .contents, .l = "copy-contents" },
    .{ .id = .d, .s = 'd' },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .interactive, .s = 'i', .l = "interactive" },
    .{ .id = .h, .s = 'H' },
    .{ .id = .link, .s = 'l', .l = "link" },
    .{ .id = .deref, .s = 'L', .l = "dereference" },
    .{ .id = .no_clobber, .s = 'n', .l = "no-clobber" },
    .{ .id = .no_deref, .s = 'P', .l = "no-dereference" },
    .{ .id = .p, .s = 'p' },
    .{ .id = .preserve, .l = "preserve", .arg = .optional },
    .{ .id = .no_preserve, .l = "no-preserve", .arg = .required },
    .{ .id = .parents, .l = "parents" },
    .{ .id = .recursive, .s = 'R', .l = "recursive" },
    .{ .id = .recursive, .s = 'r' },
    .{ .id = .reflink, .l = "reflink", .arg = .optional },
    .{ .id = .remove_dest, .l = "remove-destination" },
    .{ .id = .sparse, .l = "sparse", .arg = .required },
    .{ .id = .strip, .l = "strip-trailing-slashes" },
    .{ .id = .symbolic, .s = 's', .l = "symbolic-link" },
    .{ .id = .suffix, .s = 'S', .l = "suffix", .arg = .required },
    .{ .id = .target, .s = 't', .l = "target-directory", .arg = .required },
    .{ .id = .no_target, .s = 'T', .l = "no-target-directory" },
    .{ .id = .update, .l = "update", .arg = .optional },
    .{ .id = .u, .s = 'u' },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .one_fs, .s = 'x', .l = "one-file-system" },
    .{ .id = .context, .s = 'Z', .l = "context", .arg = .optional },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var deref: ?copy.Deref = null;

fn run(args: []const []const u8) u8 {
    var o: copy.Options = .{ .contents = true, .attrs = true };
    var backup: ?copy.Backup = null;
    var suffix: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var no_target = false;
    var parents = false;
    var strip = false;
    var contents = false;
    var p: P = .init(args, &options);
    while (p.next()) |x| switch (x.id) {
        .archive => {
            o.recursive = true;
            deref = .never;
            preserve(&o, "all", true);
        },
        .attributes_only => o.attributes_only = true,
        .backup => backup = copy.backupKind(x.value),
        .b => backup = copy.backupKind(null),
        .contents => contents = true,
        .d => {
            deref = .never;
            o.links = true;
        },
        .force => o.force = true,
        .interactive => o.overwrite = .ask,
        .h => deref = .args,
        .link => o.hard = true,
        .deref => deref = .always,
        .no_clobber => o.overwrite = .skip,
        .no_deref => deref = .never,
        .p => preserve(&o, "mode,ownership,timestamps", true),
        .preserve => preserve(&o, x.value orelse "mode,ownership,timestamps", true),
        .no_preserve => preserve(&o, x.value.?, false),
        .parents => parents = true,
        .recursive => o.recursive = true,
        .reflink => o.reflink = if (x.value) |v| core.opts.choice(copy.Tri, "--reflink", v, &.{
            .{ "auto", .auto }, .{ "always", .always }, .{ "never", .never },
        }, 1) else .always,
        .remove_dest => o.remove_dest = true,
        .sparse => o.sparse = core.opts.choice(copy.Tri, "--sparse", x.value.?, &.{
            .{ "never", .never }, .{ "auto", .auto }, .{ "always", .always },
        }, 1),
        .strip => strip = true,
        .symbolic => o.symbolic = true,
        .suffix => {
            suffix = x.value;
            if (backup == null) backup = copy.backupKind(null);
        },
        .target => {
            if (target != null) core.die(1, "multiple target directories specified", .{});
            target = x.value;
        },
        .no_target => no_target = true,
        .update => o.overwrite = updateKind(x.value),
        .u => o.overwrite = .older,
        .verbose, .debug => o.verbose = true,
        .one_fs => o.one_fs = true,
        .context => {},
        .help => core.help(),
        .version => core.version(),
    };
    if (o.hard and o.symbolic) core.usageErr(1, "cannot make both hard and symbolic links", .{});
    if (backup != null and o.overwrite == .skip)
        core.usageErr(1, "--backup is mutually exclusive with -n or --update=none-fail", .{});
    if (o.reflink == .always and o.sparse != .auto)
        core.usageErr(1, "--reflink can be used only with --sparse=auto", .{});
    o.backup = backup orelse .none;
    o.suffix = copy.backupSuffix(suffix);
    // Without -R a device or FIFO is read; with it the node itself is copied.
    o.contents = !o.recursive or contents;
    o.deref = deref orelse if (o.recursive and !o.hard) .never else .always;

    const t = copy.target(p.operands.items, target, no_target);
    var c: copy.Copier = .init(o);
    if (parents and t.dir == null) core.usageErr(1, "with --parents, the destination must be a directory", .{});
    for (t.files) |f0| {
        const f = if (strip) stripped(f0) else f0;
        if (t.dir) |d| {
            if (parents) {
                const dst = core.join(d, std.mem.trimStart(u8, std.mem.trimEnd(u8, f, "/"), "/"));
                if (makeParents(&c, d, f, dst)) c.operand(f, dst);
            } else c.operand(f, copy.into(d, f));
        } else c.operand(f, t.last);
    }
    return if (c.ok) 0 else 1;
}

fn stripped(f: []const u8) []const u8 {
    const s = std.mem.trimEnd(u8, f, "/");
    return if (s.len == 0) f else s;
}

pub fn updateKind(v: ?[]const u8) copy.Overwrite {
    return core.opts.choice(copy.Overwrite, "--update", v orelse return .older, &.{
        .{ "all", .yes }, .{ "none", .skip }, .{ "none-fail", .skip_fail }, .{ "older", .older },
    }, 1);
}

fn preserve(o: *copy.Options, list: []const u8, on: bool) void {
    const A = enum { mode, times, owner, links, context, xattr, all };
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |a| {
        switch (core.opts.choice(A, if (on) "--preserve" else "--no-preserve", a, &.{
            .{ "mode", .mode },       .{ "timestamps", .times }, .{ "ownership", .owner }, .{ "links", .links },
            .{ "context", .context }, .{ "xattr", .xattr },      .{ "all", .all },
        }, 1)) {
            .mode => {
                o.mode = on;
                o.rules = on;
                o.default_mode = !on;
            },
            .times => o.times = on,
            .owner => o.owner = on,
            .links => o.links = on,
            .context => {},
            .xattr => o.attrs = on,
            .all => {
                o.mode = on;
                o.rules = on;
                o.attrs = on;
                o.default_mode = !on;
                o.times = on;
                o.owner = on;
                o.links = on;
            },
        }
    }
}

/// For --parents: recreate the directories above `f` inside `d`, with their modes.
fn makeParents(c: *copy.Copier, d: []const u8, f: []const u8, dst: []const u8) bool {
    var at = d.len + 1;
    if (d.len > 0 and d[d.len - 1] == '/') at -= 1;
    const skip = f.len - std.mem.trimStart(u8, f, "/").len;
    while (std.mem.indexOfScalarPos(u8, dst, at, '/')) |k| : (at = k + 1) {
        const src = f[0 .. skip + (k - (dst.len - (std.mem.trimEnd(u8, f, "/").len - skip)))];
        const st = sys.stat(src) catch |e| {
            core.fail(e, "failed to get attributes of {f}", .{core.qa(src)});
            c.ok = false;
            return false;
        };
        sys.mkdirAt(sys.cwd, dst[0..k], st.mode & 0o777) catch |e| {
            if (e == error.EEXIST) continue;
            core.fail(e, "cannot make directory {f}", .{core.qa(dst[0..k])});
            c.ok = false;
            return false;
        };
        if (c.o.verbose) core.out.print("{s} -> {s}\n", .{ src, dst[0..k] });
        if (c.o.owner) sys.chownAt(sys.cwd, dst[0..k], st.uid, st.gid, .nofollow) catch {};
        if (c.o.mode) sys.chmodAt(sys.cwd, dst[0..k], st.perm()) catch {};
        if (c.o.times) sys.utimensAt(sys.cwd, dst[0..k], .{ .at = st.atime }, .{ .at = st.mtime }, .nofollow) catch {};
    }
    return true;
}
