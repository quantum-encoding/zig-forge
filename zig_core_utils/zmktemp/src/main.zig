//! zmktemp - create a temporary file or directory, as GNU mktemp does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zmktemp [OPTION]... [TEMPLATE]
    \\Create a temporary file or directory, safely, and print its name.
    \\TEMPLATE must contain at least 3 consecutive 'X's in last component.
    \\If TEMPLATE is not specified, use tmp.XXXXXXXXXX, and --tmpdir is implied.
    \\Files are created u+rw, and directories u+rwx, minus umask restrictions.
    \\
    \\  -d, --directory     create a directory, not a file
    \\  -u, --dry-run       do not create anything; merely print a name (unsafe)
    \\  -q, --quiet         suppress diagnostics about file/dir-creation failure
    \\      --suffix=SUFF   append SUFF to TEMPLATE; SUFF must not contain a slash.
    \\                        This option is implied if TEMPLATE does not end in X
    \\  -p DIR, --tmpdir[=DIR]  interpret TEMPLATE relative to DIR; if DIR is not
    \\                        specified, use $TMPDIR if set, else /tmp.  With
    \\                        this option, TEMPLATE must not be an absolute name;
    \\                        unlike with -t, TEMPLATE may contain slashes, but
    \\                        mktemp creates only the final component
    \\  -t                  interpret TEMPLATE as a single file name component,
    \\                        relative to a directory: $TMPDIR, if set; else the
    \\                        directory specified via -p; else /tmp [deprecated]
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmktemp", help, run);
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    return if (s) |x| (if (x.len > 0) x else null) else null;
}

fn run(args: []const []const u8) u8 {
    const O = enum { directory, dry, quiet, suffix, p, tmpdir, t, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .directory, .s = 'd', .l = "directory" },
        .{ .id = .dry, .s = 'u', .l = "dry-run" },
        .{ .id = .quiet, .s = 'q', .l = "quiet" },
        .{ .id = .suffix, .l = "suffix", .arg = .required },
        .{ .id = .p, .s = 'p', .arg = .required },
        .{ .id = .tmpdir, .l = "tmpdir", .arg = .optional },
        .{ .id = .t, .s = 't' },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .s = 'V', .l = "version" },
    });
    var directory = false;
    var dry = false;
    var quiet = false;
    var in_dir = false;
    var old_t = false;
    var dir: ?[]const u8 = null;
    var given_suffix: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .directory => directory = true,
        .dry => dry = true,
        .quiet => quiet = true,
        .suffix => given_suffix = x.value,
        .p, .tmpdir => {
            dir = x.value;
            in_dir = true;
        },
        .t => {
            old_t = true;
            in_dir = true;
        },
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if (files.len > 1) core.usageErr(1, "too many templates", .{});
    if (files.len == 0) in_dir = true;
    const template: []const u8 = if (files.len == 0) "tmp.XXXXXXXXXX" else files[0];

    // The run of X to fill in is the last one, or the one before the given suffix.
    var end: usize = undefined;
    var whole = template;
    if (given_suffix) |s| {
        if (template.len == 0 or template[template.len - 1] != 'X')
            core.die(1, "with --suffix, template {f} must end in X", .{core.q(template)});
        end = template.len;
        whole = std.mem.concat(core.arena, u8, &.{ template, s }) catch core.oom();
    } else end = if (std.mem.lastIndexOfScalar(u8, template, 'X')) |k| k + 1 else template.len;
    if (std.mem.indexOfScalar(u8, whole[end..], '/') != null)
        core.die(1, "invalid suffix {f}, contains directory separator", .{core.q(whole[end..])});
    var first = end;
    while (first > 0 and whole[first - 1] == 'X') first -= 1;
    const xs = end - first;
    if (xs < 3) core.die(1, "too few X's in template {f}", .{core.q(whole)});

    var name = whole;
    if (in_dir) {
        const env = nonEmpty(core.getenv("TMPDIR"));
        const d = if (old_t) env orelse nonEmpty(dir) orelse "/tmp" else nonEmpty(dir) orelse env orelse "/tmp";
        if (old_t) {
            if (std.mem.indexOfScalar(u8, whole, '/') != null)
                core.die(1, "invalid template, {f}, contains directory separator", .{core.q(whole)});
        } else if (whole.len > 0 and whole[0] == '/')
            core.die(1, "invalid template, {f}; with --tmpdir, it may not be absolute", .{core.q(whole)});
        name = core.join(d, whole);
    }

    const at = name.len - whole.len + first;
    const made = core.alloc(u8, name.len);
    @memcpy(made, name);
    create(made, made[at..][0..xs], directory, dry) catch |e| {
        if (!quiet) core.fail(e, "failed to create {s} via template {f}", .{ if (directory) "directory" else "file", core.q(name) });
        return 1;
    };
    core.out.print("{s}\n", .{made});
    core.out.flush();
    // A name nobody learns of must not be left behind.
    if (core.out.failed() and !dry) (if (directory) sys.rmdirAt(sys.cwd, made) else sys.unlinkAt(sys.cwd, made)) catch {};
    return 0;
}

/// Fill in `x`, a part of `name`, until the name is new, and create it.
fn create(name: []const u8, x: []u8, directory: bool, dry: bool) sys.Error!void {
    for (0..62 * 62 * 62) |_| {
        try core.fs.randomName(x);
        const r: sys.Error!void = r: {
            if (dry) {
                _ = sys.lstat(name) catch |e| break :r if (e == error.ENOENT) {} else e;
                break :r error.EEXIST;
            }
            if (directory) break :r sys.mkdirAt(sys.cwd, name, 0o700);
            const fd = sys.open(name, .{ .mode = .rw, .create = true, .excl = true, .perm = 0o600 }) catch |e| break :r e;
            break :r sys.closeChecked(fd);
        };
        return r catch |e| if (e == error.EEXIST) continue else e;
    }
    return error.EEXIST;
}
