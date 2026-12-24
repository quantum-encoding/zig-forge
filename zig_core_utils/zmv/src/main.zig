//! zmv - move or rename files, as GNU mv does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const copy = core.copy;

pub const std_options = core.std_options;

const help =
    \\Usage: zmv [OPTION]... [-T] SOURCE DEST
    \\  or:  zmv [OPTION]... SOURCE... DIRECTORY
    \\  or:  zmv [OPTION]... -t DIRECTORY SOURCE...
    \\Rename SOURCE to DEST, or move SOURCE(s) to DIRECTORY.
    \\
    \\      --backup[=CONTROL]       make a backup of each existing destination file
    \\  -b                           like --backup but does not accept an argument
    \\      --exchange               exchange source and destination
    \\  -f, --force                  do not prompt before overwriting
    \\  -i, --interactive            prompt before overwrite
    \\  -n, --no-clobber             do not overwrite an existing file
    \\If you specify more than one of -i, -f, -n, only the final one takes effect.
    \\      --no-copy                do not copy if renaming fails
    \\      --strip-trailing-slashes  remove any trailing slashes from each SOURCE
    \\  -S, --suffix=SUFFIX          override the usual backup suffix
    \\  -t, --target-directory=DIRECTORY  move all SOURCE arguments into DIRECTORY
    \\  -T, --no-target-directory    treat DEST as a normal file
    \\      --update[=UPDATE]        control which existing files are updated:
    \\                                 all, none, none-fail, older (default)
    \\  -u                           equivalent to --update[=older]
    \\  -v, --verbose                explain what is being done
    \\  -Z, --context                accepted and ignored
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
    \\Between file systems, files are copied to a temporary name, compared with the
    \\originals and put in place; only then are the originals removed. A file that
    \\changes in the meantime, or is new, stays where it is.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmv", help, run);
}

/// Say once that a disk went away, and what that means for the files not moved.
fn stopped(c: *copy.Copier, rest: []const []const u8, arrived: bool) void {
    const disk = if (c.taken.away) c.taken.home.?.path else c.away.?;
    const which: []const u8 = if (disk.len > 0) "the disk of " else "a disk";
    const name = if (disk.len > 0) std.fmt.allocPrint(core.arena, "{f}", .{core.qa(if (disk.len > 1) std.mem.trimEnd(u8, disk, "/") else disk)}) catch core.oom() else "";
    if (arrived) return core.warn("{s}{s} went away; what was to be moved from it has arrived, but originals are still on it", .{ which, name });
    var files: usize = 0;
    var w: core.fs.Walk = .{ .operands = rest, .recurse = true };
    while (w.next()) |e| if (e.kind == .node) {
        files += 1;
    };
    if (files == 0) return core.warn("{s}{s} went away; the files on it were not moved", .{ which, name });
    core.warn("{s}{s} went away; {d} file{s} not moved and {s} untouched", .{ which, name, files, if (files == 1) " was" else "s were", if (files == 1) "is" else "are" });
}

const O = enum { backup, b, exchange, force, interactive, no_clobber, no_copy, strip, suffix, target, no_target, update, u, verbose, context, debug, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .backup, .l = "backup", .arg = .optional },
    .{ .id = .b, .s = 'b' },
    .{ .id = .exchange, .l = "exchange" },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .interactive, .s = 'i', .l = "interactive" },
    .{ .id = .no_clobber, .s = 'n', .l = "no-clobber" },
    .{ .id = .no_copy, .l = "no-copy" },
    .{ .id = .strip, .l = "strip-trailing-slashes" },
    .{ .id = .suffix, .s = 'S', .l = "suffix", .arg = .required },
    .{ .id = .target, .s = 't', .l = "target-directory", .arg = .required },
    .{ .id = .no_target, .s = 'T', .l = "no-target-directory" },
    .{ .id = .update, .l = "update", .arg = .optional },
    .{ .id = .u, .s = 'u' },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .context, .s = 'Z', .l = "context" },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var o: copy.Options = .{ .move = true, .deref = .never, .mode = true, .owner = true, .times = true, .links = true, .recursive = true };
    var backup: ?copy.Backup = null;
    var suffix: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var no_target = false;
    var strip = false;
    o.ask_protected = sys.isatty(0);
    var p: P = .init(args, &options);
    while (p.next()) |x| switch (x.id) {
        .backup => backup = copy.backupKind(x.value),
        .b => backup = copy.backupKind(null),
        .exchange => o.exchange = true,
        .force => {
            o.overwrite = .yes;
            o.ask_protected = false;
        },
        .interactive => o.overwrite = .ask,
        .no_clobber => o.overwrite = .skip,
        .no_copy => o.no_copy = true,
        .strip => strip = true,
        .suffix => {
            suffix = x.value;
            if (backup == null) backup = copy.backupKind(null);
        },
        .target => {
            if (target != null) core.die(1, "multiple target directories specified", .{});
            target = x.value;
        },
        .no_target => no_target = true,
        .update => o.overwrite = core.opts.choice(copy.Overwrite, "--update", x.value orelse "older", &.{
            .{ "all", .yes }, .{ "none", .skip }, .{ "none-fail", .skip_fail }, .{ "older", .older },
        }, 1),
        .u => o.overwrite = .older,
        .verbose, .debug => o.verbose = true,
        .context => {},
        .help => core.help(),
        .version => core.version(),
    };
    if (backup != null and (o.overwrite == .skip or o.exchange))
        core.usageErr(1, "cannot combine --backup with --exchange, -n, or --update=none-fail", .{});
    o.backup = backup orelse .none;
    o.suffix = copy.backupSuffix(suffix);

    const t = copy.target(p.operands.items, target, no_target);
    var c: copy.Copier = .init(o);
    var gone: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true, .verbose = o.verbose, .moved = &c.taken } };
    for (t.files, 0..) |f0, n| {
        const f = if (strip) blk: {
            const s = std.mem.trimEnd(u8, f0, "/");
            break :blk if (s.len == 0) f0 else s;
        } else f0;
        const dst = if (t.dir) |d| copy.into(d, f) else t.last;
        // The source goes only after a complete copy to another file system.
        const arrived = c.move(f, dst);
        if (arrived) gone.remove(f);
        if (c.away != null or c.taken.away) {
            stopped(&c, t.files[n + @intFromBool(arrived) ..], arrived);
            break;
        }
        if (arrived) c.settled();
    }
    return if (c.ok and gone.ok) 0 else 1;
}
