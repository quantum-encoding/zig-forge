//! zsed - edit a stream of lines by a script, as GNU sed does.

const std = @import("std");
const core = @import("core");
const script = @import("script.zig");
const debug = @import("debug.zig");
const sys = core.sys;
const regex = core.regex;
const Command = script.Command;
const List = std.ArrayListUnmanaged(u8);

pub const std_options = core.std_options;

const help =
    \\Usage: zsed [OPTION]... {script-only-if-no-other-script} [input-file]...
    \\Apply the commands of a script to each line of the input files, or of
    \\standard input, and print the result.
    \\
    \\  -n, --quiet, --silent         do not print each line at the end of the script
    \\      --debug                   print the program as understood, and each step
    \\  -e, --expression=SCRIPT       add SCRIPT to the commands to run
    \\  -f, --file=FILE               add the contents of FILE to the commands to run
    \\      --follow-symlinks         with -i, edit the file a link points to instead
    \\                                  of replacing the link
    \\  -i[SUFFIX], --in-place[=SUFFIX]
    \\                                change the files themselves; with SUFFIX keep the
    \\                                  original under that name (a * in SUFFIX
    \\                                  stands for the file's name)
    \\  -l, --line-length=N           wrap the output of the l command at N columns;
    \\                                  0 for never
    \\      --posix                   switch off behaviour that POSIX does not allow
    \\  -E, -r, --regexp-extended     use extended regular expressions
    \\  -s, --separate                treat each file on its own, not all as one stream;
    \\                                  -i implies this
    \\      --sandbox                 refuse the commands e, r and w
    \\  -u, --unbuffered              read no more than needed and write at once
    \\  -z, --null-data               lines end with NUL, not newline
    \\      --help                    display this help and exit
    \\      --version                 output version information and exit
    \\
    \\Without -e or -f the first operand is the script.
    \\Exit status: 0 success, 1 invalid usage or script, 2 an input file could not be
    \\read, 4 input/output error; q and Q can set any other.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsed", help, run);
}

const O = enum { quiet, debug, expression, file, follow, in_place, length, posix, extended, separate, sandbox, unbuffered, binary, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .quiet, .s = 'n', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .expression, .s = 'e', .l = "expression", .arg = .required },
    .{ .id = .file, .s = 'f', .l = "file", .arg = .required },
    .{ .id = .follow, .l = "follow-symlinks" },
    .{ .id = .in_place, .s = 'i', .l = "in-place", .arg = .optional },
    .{ .id = .length, .s = 'l', .l = "line-length", .arg = .required },
    .{ .id = .posix, .l = "posix" },
    .{ .id = .extended, .s = 'E', .l = "regexp-extended" },
    .{ .id = .extended, .s = 'r' },
    .{ .id = .separate, .s = 's', .l = "separate" },
    .{ .id = .sandbox, .l = "sandbox" },
    .{ .id = .unbuffered, .s = 'u', .l = "unbuffered" },
    .{ .id = .binary, .s = 'b', .l = "binary" },
    .{ .id = .zero, .s = 'z', .l = "null-data" },
    .{ .id = .zero, .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const cannot_read = 2;
const panic = 4;

var quiet = false;
var annotate = false;
var separate = false;
var unbuffered = false;
var follow_links = false;
/// Null unless editing in place; the suffix for backups may be empty.
var in_place: ?[]const u8 = null;
var wrap: u64 = 70;
var eol: u8 = '\n';
var status: u8 = 0;

// ── The state a script works on ─────────────────────────────────────────────

/// `ended` is false for a last line without a newline, which is then written
/// without one too.
const Space = struct { text: List = .empty, ended: bool = true };

var pattern: Space = .{};
var hold: Space = .{};
var scratch: List = .empty;
var line_number: u64 = 0;
/// Whether an s has succeeded since the last line was read or t was taken.
var replaced = false;
var last_re: ?*script.Re = null;
var cmds: []Command = &.{};

/// What a, r and R write when the cycle ends.
const Late = union(enum) { text: []const u8, file: []const u8, line: struct { from: usize, to: usize } };
var late: std.ArrayListUnmanaged(Late) = .empty;
/// The lines R has read.
var late_text: List = .empty;

const Source = struct { name: []const u8, lines: ?core.input.Lines };
/// Files that R reads line by line.
var sources: std.ArrayListUnmanaged(Source) = .empty;

var main_file: script.File = .{ .name = "stdout", .out = core.out };
/// Where normal output goes: standard output, or the file being edited.
var to: *script.File = &main_file;

fn run(args: []const []const u8) u8 {
    core.write_error_status = panic;
    var chunks: std.ArrayListUnmanaged(script.Chunk) = .empty;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .quiet => quiet = true,
        .debug => annotate = true,
        .expression => chunks.append(core.arena, .{ .text = o.value.? }) catch core.oom(),
        .file => {
            const f = o.value.?;
            const text = (if (std.mem.eql(u8, f, "-")) core.input.readAll(0) else core.input.readFile(f)) catch |e|
                core.dieErr(panic, e, "couldn't open file {s}", .{f});
            chunks.append(core.arena, .{ .text = text, .file = f }) catch core.oom();
        },
        .follow => follow_links = true,
        .in_place => {
            in_place = o.value orelse "";
            separate = true;
        },
        .length => wrap = std.fmt.parseInt(u64, o.value.?, 10) catch 0,
        .posix => script.posix = true,
        .extended => script.extended = true,
        .separate => separate = true,
        .sandbox => script.sandbox = true,
        .unbuffered => unbuffered = true,
        .binary => {},
        .zero => {
            eol = 0;
            script.zero = true;
        },
        .help => core.help(),
        .version => core.version(),
    };
    var operands = p.operands.items;
    if (chunks.items.len == 0) {
        if (operands.len == 0) {
            core.errOut().write(help);
            return 1;
        }
        chunks.append(core.arena, .{ .text = operands[0] }) catch core.oom();
        operands = operands[1..];
    }
    cmds = script.parse(chunks.items);
    if (script.quiet) quiet = true;
    if (annotate) debug.program(cmds);
    if (in_place != null and operands.len == 0) core.die(panic, "no input files", .{});
    in.files = if (operands.len > 0) operands else &.{"-"};
    in.lines = .init(-1, eol);
    if (unbuffered) in.lines.chunk = 1;

    var again = false;
    while (again or nextLine(false)) {
        if (annotate) debug.input(in.name, line_number, pattern.text.items);
        const end = execute();
        if (end == .quit) break;
        if (annotate) core.out.write("END-OF-CYCLE:\n");
        if (end == .normal and !quiet) printPattern();
        again = end == .restart;
        if (again) lateOutput();
        if (unbuffered) to.out.flush();
        // Nothing more can be written: stop reading what may be endless input.
        if (core.out.failed()) break;
    }
    lateOutput();
    finishEdit();
    in.giveBack();
    for (script.openFiles()) |f| {
        if (f.out == core.out) continue;
        f.out.flush();
        if (f.out.err) |e| {
            core.fail(e, "couldn't flush {s}", .{f.name});
            status = panic;
        }
    }
    core.out.flush();
    if (core.out.err) |e| {
        core.out.err = null;
        core.fail(e, "couldn't flush stdout", .{});
        return panic;
    }
    return status;
}

/// Stop at once because of an error, leaving a file being edited as it was.
fn stop(code: u8) noreturn {
    if (edit) |e| sys.unlinkAt(sys.cwd, e.temp) catch {};
    core.exit(code);
}

// ── Input ───────────────────────────────────────────────────────────────────

const Input = struct {
    files: []const []const u8 = &.{},
    lines: core.input.Lines = undefined,
    open: bool = false,
    /// The file open now, which may be ahead of the line in the pattern space.
    ahead: []const u8 = "-",
    /// The file the current line came from.
    name: []const u8 = "-",
    /// Set when a new file starts and files are treated on their own.
    fresh: bool = false,

    /// Open the next file that can be read; false when there is none left.
    fn next(p: *Input) bool {
        while (p.files.len > 0) {
            const f = p.files[0];
            p.files = p.files[1..];
            const stdin = in_place == null and std.mem.eql(u8, f, "-");
            const fd = if (stdin) 0 else if (in_place != null) (startEdit(f) orelse continue) else sys.open(f, .{}) catch |e| {
                core.warn("can't read {s}: {s}", .{ f, core.errno.message(e) });
                status = cannot_read;
                continue;
            };
            p.lines.reopen(fd);
            p.open = true;
            p.ahead = f;
            p.fresh = separate;
            return true;
        }
        return false;
    }

    fn close(p: *Input) void {
        if (p.lines.fd != 0) sys.close(p.lines.fd);
        p.open = false;
    }

    /// Whether the file open now has no more lines.
    fn atEnd(p: *Input) bool {
        return p.lines.atEnd() catch |e| {
            core.fail(e, "read error on {s}", .{p.ahead});
            stop(panic);
        };
    }

    /// Let whoever shares standard input continue after the last line used.
    fn giveBack(p: *Input) void {
        if (!p.open or p.lines.fd != 0 or p.lines.end == p.lines.start) return;
        _ = sys.seek(0, -@as(i64, @intCast(p.lines.end - p.lines.start)), .cur) catch {};
    }
};
var in: Input = .{};

/// Read the next line into the pattern space, or add it there. False when there
/// is none.
fn nextLine(append: bool) bool {
    lateOutput();
    while (true) {
        if (!in.open and !in.next()) return false;
        const l = (in.lines.next() catch |e| {
            core.fail(e, "read error on {s}", .{in.ahead});
            stop(panic);
        }) orelse {
            finishEdit();
            in.close();
            continue;
        };
        if (in.fresh) {
            in.fresh = false;
            line_number = 0;
            hold.text.clearRetainingCapacity();
            hold.ended = true;
            for (sources.items) |*s| if (s.lines) |*x| {
                if (x.fd != 0) sys.close(x.fd);
                s.lines = openSource(s.name);
            };
            for (cmds) |*c| c.state = if (c.a1 != null and c.a1.? == .line and c.a1.?.line == 0) .active else .inactive;
        }
        in.name = in.ahead;
        line_number += 1;
        replaced = false;
        if (append) put(&pattern.text, &.{eol}) else pattern.text.clearRetainingCapacity();
        put(&pattern.text, l.text);
        pattern.ended = l.ended;
        return true;
    }
}

/// Whether the current line is the last one: of its file, or of all.
fn isLast() bool {
    if (in.open and !in.atEnd()) return false;
    if (separate) return true;
    while (true) {
        if (in.open) in.close();
        if (!in.next()) return true;
        if (!in.atEnd()) return false;
    }
}

// ── Editing in place ────────────────────────────────────────────────────────

/// `fd` is the original, `st` it when opened, and `name` what had its name then: a
/// link, perhaps.
const Edit = struct { target: []const u8, temp: []const u8, fd: sys.fd_t, st: sys.Stat, name: sys.Stat, file: script.File, out: core.Out };
var edit: ?*Edit = null;
var edit_state: Edit = undefined;
var edit_buffer: [32768]u8 = undefined;

/// Signals that end the program remove the temporary file.
fn onSignal(n: c_int) callconv(.c) void {
    if (edit) |e| sys.unlinkAt(sys.cwd, e.temp) catch {};
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

fn sameVersion(a: sys.Stat, b: sys.Stat) bool {
    return a.same(b) and core.moved.unchanged(a, b) and a.ctime.order(b.ctime) == .eq;
}

/// Whether the original is as it was when it was opened, and still has its name.
fn untouched(e: *const Edit) bool {
    const now = sys.fstat(e.fd) catch return false;
    const there = sys.stat(e.target) catch return false;
    const name = sys.lstat(e.target) catch return false;
    return sameVersion(now, e.st) and sameVersion(there, e.st) and sameVersion(name, e.name);
}

/// Keep both the original, which changed meanwhile, and what was made of its earlier
/// contents.
fn keepBoth(e: *const Edit) noreturn {
    core.warn("{s} changed while it was edited and is left alone; the edited text is in {s}", .{ e.target, e.temp });
    edit = null;
    stop(panic);
}

fn startEdit(name: []const u8) ?sys.fd_t {
    const target = if (follow_links) followLinks(name) else name;
    const fd = sys.open(target, .{ .nonblock = true }) catch |e| {
        core.warn("can't read {s}: {s}", .{ name, core.errno.message(e) });
        status = cannot_read;
        return null;
    };
    const st = sys.fstat(fd) catch |e| core.dieErr(panic, e, "couldn't edit {s}", .{name});
    if (!st.isReg()) {
        core.warn("couldn't edit {s}: not a regular file", .{name});
        sys.close(fd);
        status = panic;
        return null;
    }
    const slash = if (std.mem.lastIndexOfScalar(u8, target, '/')) |k| k + 1 else 0;
    const e = &edit_state;
    e.fd = fd;
    e.name = sys.lstat(target) catch |x| core.dieErr(panic, x, "couldn't edit {s}", .{name});
    inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
    e.target = target;
    // Before anything is made that could not be removed again.
    if (!removable(e)) refuse(e);
    keepBeside(target);
    if (in_place.?.len > 0) keepBeside(backupName(target, in_place.?));
    var tries: u32 = 0;
    const temp_fd = while (true) : (tries += 1) {
        var r: [6]u8 = undefined;
        sys.random(&r) catch {};
        for (&r) |*c| c.* = "abcdefghijklmnopqrstuvwxyzABCDEF"[c.* & 31];
        e.temp = std.mem.concat(core.arena, u8, &.{ target[0..slash], "sed", &r }) catch core.oom();
        break sys.open(e.temp, .{ .mode = .w, .create = true, .excl = true, .perm = 0o600 }) catch |x| {
            if (x == error.EEXIST and tries < 100) continue;
            core.dieErr(panic, x, "couldn't open temporary file {s}", .{e.temp});
        };
    };
    e.st = st;
    e.out = .init(temp_fd, &edit_buffer);
    e.file = .{ .name = e.temp, .out = &e.out };
    edit = e;
    to = &e.file;
    return fd;
}

/// Put the edited file in the place of the original.
fn finishEdit() void {
    const e = edit orelse return;
    e.out.flush();
    if (e.out.err) |x| {
        core.fail(x, "couldn't write {s}", .{e.temp});
        stop(panic);
    }
    // Once more, as the new file is about to get the same rules.
    if (!removable(e)) refuse(e);
    // Resource forks, tags and other attributes; these need write permission.
    const all = core.attrs.copy(e.fd, e.out.fd, .contents) catch |x| {
        core.fail(x, "couldn't copy the attributes of {s}", .{e.target});
        stop(panic);
    };
    if (!all) {
        core.warn("couldn't copy all attributes of {s}", .{e.target});
        stop(panic);
    }
    // The owner first: changing it clears set-id bits. Not everyone may change it.
    sys.fchown(e.out.fd, e.st.uid, e.st.gid) catch {
        sys.fchown(e.out.fd, sys.keep, e.st.gid) catch {};
    };
    const mine = sys.fstat(e.out.fd) catch e.st;
    // As when an ordinary user writes to a set-id program, its bits go; root keeps
    // them, but never for an owner other than the original's.
    const mask: u32 = if (sys.geteuid() == 0 and mine.uid == e.st.uid and mine.gid == e.st.gid) 0o7777 else 0o1777;
    sys.fchmod(e.out.fd, e.st.mode & mask) catch {};
    // Capabilities, which only root may give, are lost like set-id bits.
    const ruled = core.attrs.copy(e.fd, e.out.fd, .rules) catch |x| {
        core.fail(x, "couldn't copy the access rules of {s}", .{e.target});
        stop(panic);
    };
    if (!ruled) core.warn("warning: access rules or capabilities of {s} are not kept", .{e.target});
    // The original goes only when the new file would survive a loss of power.
    sys.flushDrive(e.out.fd) catch |x| {
        core.fail(x, "couldn't flush {s}", .{e.temp});
        stop(panic);
    };
    sys.closeChecked(e.out.fd) catch |x| {
        core.fail(x, "couldn't close {s}", .{e.temp});
        stop(panic);
    };
    // A signal waits until the names are in order.
    holdSignals(true);
    defer holdSignals(false);
    if (!untouched(e)) keepBoth(e);
    var moved_to: ?[]const u8 = null;
    if (in_place.?.len > 0) {
        const b = backupName(e.target, in_place.?);
        if (!backUp(e, b)) {
            sys.renameAt(sys.cwd, e.target, sys.cwd, b, .replace) catch |x| {
                core.fail(x, "cannot rename {s}", .{e.target});
                stop(panic);
            };
            moved_to = b;
        }
    }
    sys.renameAt(sys.cwd, e.temp, sys.cwd, e.target, .replace) catch |x| {
        core.fail(x, "cannot rename {s}", .{e.temp});
        if (moved_to) |b| core.moved.putBack(sys.cwd, b, e.target) catch |y|
            core.fail(y, "cannot rename {s}, which holds the original", .{b});
        stop(panic);
    };
    edit = null;
    to = &main_file;
    // The names, too, should survive. A folder that may not be read cannot be flushed.
    sys.flushDir(core.fs.dirName(e.target)) catch |x| if (x == error.EACCES) core.unflushed(core.fs.dirName(e.target)) else {
        core.fail(x, "couldn't flush the folder of {s}", .{e.target});
        status = panic;
    };
}

/// Whether the original may lose its name, as far as can be told without trying.
fn removable(e: *const Edit) bool {
    const folder = core.fs.dirName(e.target);
    if (!e.name.isLink() and !sys.darwinMayDelete(e.target) or !sys.darwinMayDeleteIn(folder)) return false;
    const dir = sys.stat(folder) catch return true;
    const me = sys.geteuid();
    // In a folder like /tmp only owners may.
    return dir.mode & 0o1000 == 0 or me == 0 or me == dir.uid or me == e.name.uid;
}

/// On FAT and exFAT macOS renames, replaces and deletes "._f" along with "f", even if it is
/// somebody's own file. Such an "f" is not edited.
fn keepBeside(path: []const u8) void {
    const other = core.moved.besideOther(sys.cwd, path) catch |x| core.dieErr(panic, x, "couldn't look at the file beside {s}", .{path}) orelse return;
    // What is left of a file that is gone holds nobody's text.
    if (sys.lstat(path)) |_| {} else |_| if (core.moved.isLeftOver(other)) return;
    core.warn("cannot replace {s}: macOS would delete {s} with it, which is a file of its own", .{ path, other });
    stop(panic);
}

fn refuse(e: *const Edit) noreturn {
    core.warn("cannot replace {s}: it may not be renamed or deleted", .{e.target});
    stop(panic);
}

fn holdSignals(on: bool) void {
    inline for (.{ "HUP", "INT", "TERM" }) |s| sys.maskSignal(comptime core.proc.sig(s), on);
}

/// Give the original the name `b`, too, so that it never is without a name. False
/// where that takes a rename.
fn backUp(e: *const Edit, b: []const u8) bool {
    const link = std.mem.concat(core.arena, u8, &.{ e.temp, "b" }) catch core.oom();
    sys.linkAt(sys.cwd, e.target, sys.cwd, link, .nofollow) catch return false;
    // Renaming one name of a file to another of its names leaves both.
    defer sys.unlinkAt(sys.cwd, link) catch {};
    sys.renameAt(sys.cwd, link, sys.cwd, b, .replace) catch return false;
    return true;
}

/// SUFFIX is added to the name, or takes the name in place of each "*". It may
/// name another directory.
fn backupName(target: []const u8, suffix: []const u8) []const u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, target, '/')) |k| k + 1 else 0;
    var b: List = .empty;
    if (std.mem.indexOfScalar(u8, suffix, '/') == null) put(&b, target[0..slash]);
    const base = target[slash..];
    if (std.mem.indexOfScalar(u8, suffix, '*') == null) {
        put(&b, base);
        put(&b, suffix);
    } else for (suffix) |c| if (c == '*') put(&b, base) else put(&b, &.{c});
    return b.items;
}

fn followLinks(name: []const u8) []const u8 {
    var at = name;
    for (0..40) |_| {
        const st = sys.lstat(at) catch |e| {
            if (at.ptr == name.ptr) return at;
            core.dieErr(panic, e, "couldn't readlink {s}", .{at});
        };
        if (!st.isLink()) return at;
        var buf: [4096]u8 = undefined;
        const l = sys.readlinkAt(sys.cwd, at, &buf) catch |e| core.dieErr(panic, e, "couldn't readlink {s}", .{at});
        const slash = if (std.mem.lastIndexOfScalar(u8, at, '/')) |k| k + 1 else 0;
        at = if (l.len > 0 and l[0] == '/') core.dupe(l) else std.mem.concat(core.arena, u8, &.{ at[0..slash], l }) catch core.oom();
    }
    core.dieErr(panic, error.ELOOP, "couldn't follow symlink {s}", .{name});
}

// ── Output ──────────────────────────────────────────────────────────────────

fn put(b: *List, s: []const u8) void {
    b.appendSlice(core.arena, s) catch core.oom();
}

fn completeLine(f: *script.File) void {
    if (!f.missing) return;
    f.out.byte(eol);
    f.missing = false;
}

fn writeLine(f: *script.File, s: []const u8, ended: bool) void {
    completeLine(f);
    f.out.write(s);
    if (ended) f.out.byte(eol) else f.missing = true;
    if (unbuffered) f.out.flush();
}

fn printPattern() void {
    writeLine(to, pattern.text.items, pattern.ended);
}

/// Text of a, i and c, which carries its newline.
fn writeText(s: []const u8) void {
    writeLine(to, s[0 .. s.len - 1], true);
}

fn lateOutput() void {
    if (late.items.len == 0) return;
    for (late.items) |x| {
        completeLine(to);
        switch (x) {
            .text => |t| to.out.write(t),
            .line => |l| to.out.write(late_text.items[l.from..l.to]),
            .file => |f| copyFile(f),
        }
    }
    late.clearRetainingCapacity();
    late_text.clearRetainingCapacity();
}

/// Copy a file named by r; one that cannot be opened counts as empty.
fn copyFile(name: []const u8) void {
    const stdin = std.mem.eql(u8, name, "/dev/stdin");
    const fd = if (stdin) 0 else sys.open(name, .{}) catch return;
    defer if (!stdin) sys.close(fd);
    var buf: [32768]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch |e| {
            core.fail(e, "read error on {s}", .{name});
            stop(panic);
        };
        if (n == 0) return;
        to.out.write(buf[0..n]);
        if (to.out.failed()) return;
    }
}

fn openSource(name: []const u8) ?core.input.Lines {
    const fd = if (std.mem.eql(u8, name, "/dev/stdin")) 0 else sys.open(name, .{}) catch return null;
    return .init(fd, eol);
}

/// Note the next line of the file for the end of the cycle.
fn queueLine(name: []const u8) void {
    const s = for (sources.items) |*x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else blk: {
        sources.append(core.arena, .{ .name = name, .lines = openSource(name) }) catch core.oom();
        break :blk &sources.items[sources.items.len - 1];
    };
    const lines = if (s.lines) |*x| x else return;
    const l = (lines.next() catch |e| {
        core.fail(e, "read error on {s}", .{name});
        stop(panic);
    }) orelse return;
    const from = late_text.items.len;
    put(&late_text, l.text);
    if (l.ended) put(&late_text, &.{eol});
    late.append(core.arena, .{ .line = .{ .from = from, .to = late_text.items.len } }) catch core.oom();
}

/// The l command: unambiguous, wrapped at `width` columns.
fn list(s: []const u8, width: u64) void {
    completeLine(to);
    const o = to.out;
    var col: u64 = 0;
    for (s) |c| {
        var b: [4]u8 = undefined;
        const t: []const u8 = switch (c) {
            '\\' => "\\\\",
            7 => "\\a",
            8 => "\\b",
            12 => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            11 => "\\v",
            ' '...'[', ']'...'~' => blk: {
                b[0] = c;
                break :blk b[0..1];
            },
            else => std.fmt.bufPrint(&b, "\\{o:0>3}", .{c}) catch unreachable,
        };
        if (width > 0 and col + t.len > width - 1) {
            o.write("\\\n");
            col = 0;
        }
        o.write(t);
        col += t.len;
    }
    o.write("$");
    o.byte(eol);
}

// ── Running commands with e ─────────────────────────────────────────────────

/// Run a shell command and give each piece of its output to `sink`.
fn shell(command: []const u8, sink: anytype) void {
    core.out.flush();
    to.out.flush();
    const c = core.arena.dupe(u8, command) catch core.oom();
    defer core.arena.free(c);
    const pipe = sys.pipe() catch |e| execFailed(e);
    const pid = sys.fork() catch |e| execFailed(e);
    if (pid == 0) {
        sys.dup2(pipe[1], 1) catch sys.exit(127);
        const argv = core.arena.allocSentinel(?[*:0]const u8, 3, null) catch sys.exit(127);
        argv[0] = "sh";
        argv[1] = "-c";
        argv[2] = core.dupeZ(c);
        const e = core.proc.execPath("/bin/sh", argv, core.environ, "");
        sys.exit(core.proc.execStatus(e));
    }
    sys.close(pipe[1]);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = sys.read(pipe[0], &buf) catch |e| execFailed(e);
        if (n == 0) break;
        sink.put(buf[0..n]);
    }
    sys.close(pipe[0]);
    _ = sys.wait(pid, .{}, false) catch {};
}

fn execFailed(e: sys.Error) noreturn {
    core.fail(e, "couldn't run a command", .{});
    stop(panic);
}

const ToOutput = struct {
    fn put(_: ToOutput, s: []const u8) void {
        to.out.write(s);
    }
};
const ToScratch = struct {
    fn put(_: ToScratch, s: []const u8) void {
        scratch.appendSlice(core.arena, s) catch core.oom();
    }
};

/// Replace the pattern space by the output of the command it holds.
fn evaluate() void {
    scratch.clearRetainingCapacity();
    shell(pattern.text.items, ToScratch{});
    const n = scratch.items.len;
    if (n > 0 and scratch.items[n - 1] == eol) scratch.items.len = n - 1;
    std.mem.swap(List, &scratch, &pattern.text);
}

// ── Selecting lines ─────────────────────────────────────────────────────────

fn regexOf(re: *script.Re) *regex.Regex {
    if (re.r != null) last_re = re;
    const l = last_re orelse {
        core.warn("-e expression #1, char 0: no previous regular expression", .{});
        stop(1);
    };
    return &l.r.?;
}

/// Going on as if nothing had matched could ruin a file.
fn checkSteps(re: *const regex.Regex) void {
    if (!re.gave_up) return;
    core.warn("a back-reference needed too many steps at line {d}", .{line_number});
    stop(panic);
}

fn matches(a: script.Addr) bool {
    return switch (a) {
        .line => |n| line_number == n,
        .step => |s| if (s.step == 0) line_number == s.first else line_number >= s.first and (line_number - s.first) % s.step == 0,
        .last => isLast(),
        .re => |r| found: {
            const x = regexOf(r);
            const hit = x.matches(pattern.text.items);
            checkSteps(x);
            break :found hit;
        },
        .plus, .multiple => false,
    };
}

fn selected(c: *Command) bool {
    const a1 = c.a1 orelse return true;
    const a2 = c.a2 orelse return matches(a1);
    if (c.state == .active) {
        switch (a2) {
            .line, .plus, .multiple => {
                if (line_number >= c.end) c.state = .closed;
                return line_number <= c.end;
            },
            else => {
                if (matches(a2)) c.state = .closed;
                return true;
            },
        }
    }
    // A range that starts at a line number starts once, but late if that line
    // did not get here.
    if (a1 == .line) {
        if (c.state == .closed or line_number < a1.line) return false;
        if (a2 == .line and line_number >= a2.line) {
            c.state = .closed;
            return line_number == a1.line or line_number == a2.line;
        }
    } else if (!matches(a1)) return false;
    c.end = switch (a2) {
        .line => |n| n,
        .plus => |n| line_number +| n,
        .multiple => |n| if (n == 0) line_number else line_number +| (n - line_number % n),
        else => std.math.maxInt(u64),
    };
    const ends = line_number >= c.end or (a2 == .last and isLast());
    c.state = if (ends) .closed else .active;
    return true;
}

// ── The commands ────────────────────────────────────────────────────────────

/// How a cycle ends: with the pattern space printed, without, with the rest of
/// it as the next cycle's line, or with the program.
const End = enum { normal, silent, restart, quit };

fn execute() End {
    var pc: usize = 0;
    while (pc < cmds.len) : (pc += 1) {
        const c = &cmds[pc];
        if (annotate) debug.step(cmds, pc);
        if (selected(c) == c.neg) {
            if (c.c == '{') pc = c.jump - 1;
            continue;
        }
        switch (c.c) {
            '{', '}', ':' => {},
            '=' => {
                completeLine(to);
                to.out.print("{d}", .{line_number});
                to.out.byte(eol);
            },
            'a' => if (c.text) |t| late.append(core.arena, .{ .text = t }) catch core.oom(),
            'i' => if (c.text) |t| writeText(t),
            'c' => {
                if (c.state != .active or c.a2 == null or c.neg) if (c.text) |t| writeText(t);
                return .silent;
            },
            'b' => pc = jump(c),
            't' => if (replaced) {
                replaced = false;
                pc = jump(c);
            },
            'T' => if (replaced) {
                replaced = false;
            } else {
                pc = jump(c);
            },
            'd' => return .silent,
            'D' => {
                const p = &pattern.text;
                const k = std.mem.indexOfScalar(u8, p.items, eol) orelse return .silent;
                std.mem.copyForwards(u8, p.items, p.items[k + 1 ..]);
                p.items.len -= k + 1;
                return .restart;
            },
            'e' => if (c.text.?.len == 0) evaluate() else {
                completeLine(to);
                shell(c.text.?, ToOutput{});
            },
            'F' => writeLine(to, in.name, true),
            'g' => copySpace(&hold, &pattern, false),
            'G' => copySpace(&hold, &pattern, true),
            'h' => copySpace(&pattern, &hold, false),
            'H' => copySpace(&pattern, &hold, true),
            'x' => std.mem.swap(Space, &pattern, &hold),
            'l' => list(pattern.text.items, c.int orelse wrap),
            'n' => {
                if (isLast()) return if (script.posix and separate) .silent else .normal;
                if (!quiet) printPattern();
                if (!nextLine(false)) return .quit;
            },
            'N' => {
                // Without a next line GNU prints the pattern space, POSIX drops it.
                if (isLast()) return if (script.posix or core.getenv("POSIXLY_CORRECT") != null) .silent else .normal;
                if (!nextLine(true)) return .quit;
            },
            'p' => printPattern(),
            'P' => {
                const s = pattern.text.items;
                const k = std.mem.indexOfScalar(u8, s, eol);
                writeLine(to, s[0 .. k orelse s.len], if (k == null) pattern.ended else true);
            },
            'q', 'Q' => {
                if (c.c == 'q' and !quiet) printPattern();
                if (c.c == 'Q') late.clearRetainingCapacity();
                if (c.int) |n| status = @truncate(n);
                return .quit;
            },
            'r' => late.append(core.arena, .{ .file = c.text.? }) catch core.oom(),
            'R' => queueLine(c.text.?),
            's' => substitute(c),
            'w' => writeLine(c.file.?, pattern.text.items, pattern.ended),
            'W' => {
                const s = pattern.text.items;
                const k = std.mem.indexOfScalar(u8, s, eol);
                writeLine(c.file.?, s[0 .. k orelse s.len], if (k == null) pattern.ended else true);
            },
            'y' => transliterate(c),
            'z' => pattern.text.clearRetainingCapacity(),
            else => unreachable,
        }
        if (annotate) debug.after(c.c, pattern.text.items, hold.text.items);
    }
    return .normal;
}

/// The loop adds one, which steps over the label itself.
fn jump(c: *const Command) usize {
    return if (c.jump == cmds.len) cmds.len - 1 else c.jump;
}

fn copySpace(from: *const Space, into: *Space, append: bool) void {
    if (append) put(&into.text, &.{eol}) else into.text.clearRetainingCapacity();
    put(&into.text, from.text.items);
    into.ended = from.ended;
}

fn substitute(c: *Command) void {
    const re = regexOf(c.re);
    if (c.max_group > re.groups) {
        core.warn("-e expression #1, char 0: invalid reference \\{d} on `s' command's RHS", .{c.max_group});
        stop(1);
    }
    var caps: [10]?regex.Span = undefined;
    const want = caps[0 .. @as(usize, c.max_group) + 1];
    const s = pattern.text.items;
    const nth = @max(c.nth, 1);
    var count: u64 = 0;
    var done: usize = 0;
    var pos: usize = 0;
    var before: ?usize = null;
    while (pos <= s.len and re.search(s, pos, want)) {
        const m = want[0].?;
        const empty = m.end == m.start;
        // An empty match right after the previous match is not one.
        if (!(empty and before != null and before.? == m.start)) {
            count += 1;
            if (count >= nth) {
                if (done == 0 and count == nth) scratch.clearRetainingCapacity();
                put(&scratch, s[done..m.start]);
                replacement(c, s, want);
                done = m.end;
                if (!c.global) break;
            }
        }
        before = m.end;
        pos = m.end;
        if (empty) {
            if (m.end >= s.len) break;
            pos += regex.decode(s, m.end, core.utf8).len;
        }
    }
    checkSteps(re);
    if (count < nth) return;
    put(&scratch, s[done..]);
    std.mem.swap(List, &scratch, &pattern.text);
    if (annotate) debug.registers(s, want);
    replaced = true;
    if (c.eval) evaluate();
    if (c.print > 0) printPattern();
    if (c.file) |f| writeLine(f, pattern.text.items, pattern.ended);
}

fn replacement(c: *const Command, s: []const u8, caps: []const ?regex.Span) void {
    var mode: script.Case = .keep;
    var once: script.Case = .keep;
    for (c.parts) |p| switch (p) {
        .mode => |m| {
            mode = m;
            once = .keep;
        },
        .once => |o| once = o,
        .text => |t| putCased(t, mode, &once),
        .group => |g| if (caps[g]) |x| putCased(s[x.start..x.end], mode, &once),
    };
}

fn putCased(t: []const u8, mode: script.Case, once: *script.Case) void {
    if (mode == .keep and once.* == .keep) return put(&scratch, t);
    var i: usize = 0;
    while (i < t.len) {
        const ch = regex.decode(t, i, core.utf8);
        const how = if (once.* != .keep) once.* else mode;
        once.* = .keep;
        const n = switch (how) {
            .keep => ch.c,
            .upper => regex.upper(ch.c),
            .lower => regex.lowerOf(ch.c),
        };
        // Bytes outside ASCII are letters only in UTF-8.
        if (n == ch.c or (!core.utf8 and ch.c >= 128)) {
            put(&scratch, t[i..][0..ch.len]);
        } else {
            var b: [4]u8 = undefined;
            put(&scratch, b[0 .. std.unicode.utf8Encode(@intCast(n), &b) catch unreachable]);
        }
        i += ch.len;
    }
}

fn transliterate(c: *const Command) void {
    if (c.map) |map| {
        for (pattern.text.items) |*b| b.* = map[b.*];
        return;
    }
    scratch.clearRetainingCapacity();
    const s = pattern.text.items;
    var i: usize = 0;
    outer: while (i < s.len) {
        const ch = regex.decode(s, i, true);
        defer i += ch.len;
        var a: usize = 0;
        var b: usize = 0;
        while (a < c.from.len) {
            const x = regex.decode(c.from, a, true);
            const y = regex.decode(c.to, b, true);
            if (x.c == ch.c) {
                put(&scratch, c.to[b..][0..y.len]);
                continue :outer;
            }
            a += x.len;
            b += y.len;
        }
        put(&scratch, s[i..][0..ch.len]);
    }
    std.mem.swap(List, &scratch, &pattern.text);
}
