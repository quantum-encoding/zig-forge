//! unzip: list, test and extract ZIP archives. The format itself is in zip.zig.
//!
//! An archive may come from anyone. Names with ".." are refused. Every directory on
//! the way to a file is opened by itself and never through a symbolic link, so neither
//! the archive nor what was there before leads the output elsewhere. Links are made
//! last, and only those that stay below the target directory. A file appears under its
//! name only when all of it was read and its CRC-32 was right.

const std = @import("std");
const core = @import("core");
const zip = @import("zip");
const sys = core.sys;
const Entry = zip.Entry;

pub const std_options = core.std_options;

const help =
    \\Usage: zunzip [-OPTIONS] FILE[.zip] [MEMBER...] [-x MEMBER...] [-d DIR]
    \\List, test or extract the members of a ZIP archive. Members may be patterns.
    \\
    \\  -l          list the members (-v: with sizes and check values)
    \\  -t          test the data without writing anything
    \\  -p          write the members to standard output, without messages
    \\  -Z1         list the names only
    \\  -z          show the comment of the archive
    \\
    \\  -d DIR      extract into DIR
    \\  -x MEMBER   leave these members out
    \\  -o          replace existing files without asking
    \\  -n          never replace existing files
    \\  -f          replace only existing files that are older
    \\  -u          as -f, and make files that do not exist
    \\  -j          leave out the directories of the names
    \\  -C          ignore case in MEMBER
    \\  -D          do not restore the times of directories (-DD: nor of files)
    \\  -q          fewer messages (-qq: only problems)
    \\      --max-size=SIZE  extract up to SIZE bytes in all, however well the
    \\                       archive is compressed. Without this an archive that grows
    \\                       to more than 1 GiB and 200 times its size is refused
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\Exit status: 0 all well, 1 warnings, 2 a damaged or refused member, 3 a damaged
    \\archive, 9 no archive, 10 usage, 11 no such member, 50 cannot write, 81 a method
    \\that is not supported, 82 an encrypted member.
    \\
;

const Mode = enum { extract, list, verbose, names, check, pipe, comment };
const Existing = enum { ask, replace, keep };

var mode: Mode = .extract;
var existing: Existing = .ask;
var freshen = false;
var update = false;
var junk = false;
var fold = false;
var quiet: u8 = 0;
var no_times: u8 = 0;
var max_size: ?u64 = null;
var into: ?[]const u8 = null;
var wanted: std.ArrayListUnmanaged(Pattern) = .empty;
var unwanted: std.ArrayListUnmanaged(Pattern) = .empty;
var status: u8 = 0;

const Pattern = struct { text: []const u8, seen: bool = false };

var zone: core.time.Zone = undefined;
var archive: zip.Archive = undefined;
var archive_name: []const u8 = "";
var buffers: zip.Buffers = undefined;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zunzip", help, run);
}

/// Keep the worst status: larger codes are more specific, except that a warning
/// never hides anything.
fn note(s: u8) void {
    status = @max(status, s);
}

fn usageErr(comptime fmt: []const u8, args: anytype) noreturn {
    core.usageErr(10, fmt, args);
}

fn run(args: []const []const u8) u8 {
    core.write_error_status = 50;
    var given: ?[]const u8 = null;
    parse(args, &given);
    const name = given orelse usageErr("no archive given", .{});
    zone = .local();
    open(name);
    const loud = quiet == 0 and mode != .pipe and mode != .names;
    if (loud or mode == .comment) {
        core.out.print("Archive:  {f}\n", .{shown(archive_name)});
        if (archive.comment.len > 0) core.out.print("{f}\n", .{Text{ .s = archive.comment, .lines = true }});
    }
    if (mode == .comment) return status;
    if (archive.before > 0) {
        core.warn("{f}: {d} extra bytes before the archive", .{ core.qf(archive_name), archive.before });
        note(1);
    }
    if (archive.after > 0) {
        core.warn("{f}: {d} extra bytes after the archive", .{ core.qf(archive_name), archive.after });
        note(1);
    }

    var chosen: std.ArrayListUnmanaged(*const Entry) = .empty;
    for (archive.entries) |*e| if (selected(e)) chosen.append(core.arena, e) catch core.oom();
    switch (mode) {
        .names => for (chosen.items) |e| core.out.print("{f}\n", .{shown(e.name)}),
        .list, .verbose => list(chosen.items),
        .check => check(chosen.items),
        .pipe => {
            guard(chosen.items);
            pipe(chosen.items);
        },
        .extract => {
            guard(chosen.items);
            extract(chosen.items);
        },
        .comment => unreachable,
    }
    for ([_][]Pattern{ wanted.items, unwanted.items }, 0..) |ps, k| for (ps) |p| if (!p.seen) {
        core.warn("caution: {s}filename not matched: {f}", .{ if (k == 1) "excluded " else "", core.qf(p.text) });
        if (k == 0) note(11);
    };
    if (archive.entries.len == 0) {
        core.warn("{f}: the archive is empty", .{core.qf(archive_name)});
        note(1);
    }
    return status;
}

/// Info-ZIP's order of arguments: letters may follow the archive, -x switches to names
/// that are left out, and -d takes a directory wherever it stands.
fn parse(args: []const []const u8, archive_arg: *?[]const u8) void {
    var excluding = false;
    var plain = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (plain or a.len < 2 or a[0] != '-') {
            if (archive_arg.* == null) {
                archive_arg.* = a;
                continue;
            }
            (if (excluding) &unwanted else &wanted).append(core.arena, .{ .text = a }) catch core.oom();
            continue;
        }
        if (a[1] == '-') {
            if (a.len == 2) {
                plain = true;
            } else if (std.mem.eql(u8, a, "--help")) {
                core.help();
            } else if (std.mem.eql(u8, a, "--version")) {
                core.version();
            } else if (std.mem.startsWith(u8, a, "--max-size=")) {
                max_size = core.size.parse(a["--max-size=".len..], &.{}) catch
                    usageErr("invalid size: {f}", .{core.q(a["--max-size=".len..])});
            } else usageErr("unrecognized option '{s}'", .{a});
            continue;
        }
        if (std.mem.eql(u8, a, "-Z1")) {
            mode = .names;
            continue;
        }
        for (a[1..], 1..) |c, k| switch (c) {
            'l' => mode = .list,
            'v' => mode = .verbose,
            't' => mode = .check,
            'p' => mode = .pipe,
            'z' => mode = .comment,
            'o' => existing = .replace,
            'n' => existing = .keep,
            'f' => freshen = true,
            'u' => update = true,
            'j' => junk = true,
            'C' => fold = true,
            'D' => no_times +|= 1,
            'q' => quiet +|= 1,
            'x' => {
                excluding = true;
                if (k + 1 < a.len) {
                    unwanted.append(core.arena, .{ .text = a[k + 1 ..] }) catch core.oom();
                    break;
                }
            },
            'd' => {
                if (into != null) usageErr("option -d given twice", .{});
                if (k + 1 < a.len) {
                    into = a[k + 1 ..];
                } else {
                    i += 1;
                    if (i == args.len) usageErr("option requires an argument -- 'd'", .{});
                    into = args[i];
                }
                break;
            },
            else => usageErr("invalid option -- '{f}'", .{shown(&.{c})}),
        };
    }
}

fn matches(ps: []Pattern, name: []const u8) bool {
    var any = false;
    for (ps) |*p| if (core.glob.match(p.text, name, .{ .fold = fold, .utf8 = core.utf8 })) {
        p.seen = true;
        any = true;
    };
    return any;
}

fn selected(e: *const Entry) bool {
    if (wanted.items.len > 0 and !matches(wanted.items, e.name)) return false;
    return !matches(unwanted.items, e.name);
}

// ── The archive ─────────────────────────────────────────────────────────────

const Input = struct {
    fd: sys.fd_t,
    at: u64 = 0,
    err: ?sys.Error = null,

    fn readAt(ctx: *anyopaque, off: u64, buf: []u8) error{ReadFailed}!void {
        const f: *Input = @ptrCast(@alignCast(ctx));
        f.get(off, buf) catch |e| {
            f.err = e;
            return error.ReadFailed;
        };
    }

    fn get(f: *Input, off: u64, buf: []u8) sys.Error!void {
        if (f.at != off) _ = try sys.seek(f.fd, std.math.cast(i64, off) orelse return error.EINVAL, .set);
        const n = try sys.readFull(f.fd, buf);
        f.at = off + n;
        // It was longer when it was opened.
        if (n < buf.len) return error.EIO;
    }
};
var input: Input = undefined;

fn open(name: []const u8) void {
    var first: sys.Error = error.ENOENT;
    for ([_][]const u8{ "", ".zip", ".ZIP" }, 0..) |suffix, k| {
        const p = std.mem.concat(core.arena, u8, &.{ name, suffix }) catch core.oom();
        // A pipe must not make this wait.
        const fd = sys.open(p, .{ .nonblock = true }) catch |e| {
            if (k == 0) first = e;
            continue;
        };
        const st = sys.fstat(fd) catch |e| core.dieErr(9, e, "{f}", .{core.qf(p)});
        // A directory may stand beside an archive that was made from it.
        if (st.isDir()) {
            first = error.EISDIR;
            sys.close(fd);
            continue;
        }
        if (!st.isReg()) core.die(9, "{f}: not a regular file", .{core.qf(p)});
        archive_name = p;
        input = .{ .fd = fd };
        archive = zip.Archive.open(core.arena, .{ .ctx = &input, .size = st.size, .readAt = Input.readAt }, .{}) catch |e| {
            if (e == error.OutOfMemory) core.oom();
            core.die(if (e == error.NotZip) 9 else 3, "{f}: {s}", .{ core.qf(p), why(e) });
        };
        return;
    }
    core.dieErr(9, first, "cannot find or open {f}, {f}.zip or {f}.ZIP", .{ core.qf(name), core.qf(name), core.qf(name) });
}

fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.NotZip => "not a ZIP archive, or the end of it is missing",
        error.Ambiguous => "refused, as it has more than one end and programs would disagree on what is in it",
        error.MultiDisk => "part of an archive in several files, which is not supported",
        error.BadDirectory => "the directory of the archive is damaged",
        error.DirectoryTooLarge => "the directory of the archive is larger than 128 MiB",
        error.Overlap => "refused, as members overlap: a damaged archive or a zip bomb",
        error.BadLocalHeader => "the header before the data differs from the directory",
        error.Encrypted => "encrypted, which is not supported",
        error.Corrupt => "invalid compressed data",
        error.Truncated => "the compressed data ends too early",
        error.BadLength => "the data does not have the length the archive says",
        error.BadCheck => "bad CRC",
        error.ReadFailed => core.errno.message(input.err orelse error.EIO),
        else => @errorName(e),
    };
}

fn code(e: anyerror) u8 {
    return switch (e) {
        error.Unsupported => 81,
        error.Encrypted => 82,
        else => 2,
    };
}

/// Refuse what is made to fill the disk.
fn guard(es: []const *const Entry) void {
    var plain: u64 = 0;
    var small: u64 = 0;
    for (es) |e| {
        plain +|= e.size;
        small +|= e.csize;
    }
    if (max_size) |m| {
        if (plain > m) core.die(2, "{f}: refused, as {d} bytes are more than --max-size allows", .{ core.qf(archive_name), plain });
    } else if (plain > 1 << 30 and plain / 200 > small)
        core.die(2, "{f}: refused, as {d} bytes would become {d}: maybe a zip bomb; --max-size={d} allows it", .{ core.qf(archive_name), small, plain, plain });
}

// ── Text from the archive ───────────────────────────────────────────────────

/// Text that cannot act on the terminal: control characters appear as ^X.
const Text = struct {
    s: []const u8,
    lines: bool = false,

    pub fn format(t: Text, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (t.s, 0..) |c, i| {
            if (c == '\n' and t.lines or c == '\t' and t.lines) {
                try w.writeByte(c);
            } else if (c == '\r' and t.lines) {
                // Comments made on Windows end their lines with it.
            } else if (c < 0x20 or c == 0x7f) {
                try w.writeByte('^');
                try w.writeByte(c ^ 0x40);
            } else if (c >= 0x80 and c < 0xa0 and (!core.utf8 or i > 0 and t.s[i - 1] == 0xc2)) {
                // The second set of control characters.
                try w.writeByte('?');
            } else try w.writeByte(c);
        }
    }
};

fn shown(s: []const u8) Text {
    return .{ .s = s };
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (quiet == 0) core.out.print(fmt, args);
}

/// Names are padded to 22 bytes, as Info-ZIP does.
fn padded(s: []const u8) void {
    if (quiet > 0) return;
    core.out.print("{f}", .{shown(s)});
    if (s.len < 22) core.out.splat(' ', 22 - s.len);
}

// ── Listing ─────────────────────────────────────────────────────────────────

fn moment(e: *const Entry, b: *[32]u8) []const u8 {
    if (e.mtime()) |t| {
        const m = zone.tm(.{ .sec = t });
        return std.fmt.bufPrint(b, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u64, @intCast(m.year)), m.month, m.day, m.hour, m.min }) catch "";
    }
    const m: zip.DosTime = .from(e.dos);
    return std.fmt.bufPrint(b, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ m.year, m.month, m.day, m.hour, m.min }) catch "";
}

/// Space saved in percent, rounded twice as Info-ZIP does.
fn saved(size: u64, csize: u64, b: *[16]u8) []const u8 {
    if (size == 0) return "0%";
    const gain = @as(i128, size) - csize;
    const u: u128 = @abs(gain);
    const tenths = if (size > 2000000) (u + (size / 1000 >> 1)) / (size / 1000) else (u * 1000 + (size >> 1)) / size;
    const percent = (tenths + 5) / 10;
    return std.fmt.bufPrint(b, "{s}{d}%", .{ if (gain < 0 and percent > 0) "-" else "", percent }) catch "";
}

fn method(e: *const Entry, b: *[16]u8) []const u8 {
    const level = "NXFS"[e.flags >> 1 & 3];
    return switch (e.method) {
        0 => "Stored",
        1 => "Shrunk",
        2, 3, 4, 5 => std.fmt.bufPrint(b, "Reduce{d}", .{e.method - 1}) catch "",
        6 => "Implode",
        8 => std.fmt.bufPrint(b, "Defl:{c}", .{level}) catch "",
        9 => std.fmt.bufPrint(b, "Def64{c}", .{level}) catch "",
        12 => "BZip2",
        14 => "LZMA",
        93 => "Zstd",
        95 => "XZ",
        else => std.fmt.bufPrint(b, "Unk:{d:0>3}", .{e.method}) catch "",
    };
}

fn list(es: []const *const Entry) void {
    const o = core.out;
    const wide = mode == .verbose;
    if (quiet < 2) {
        if (wide) {
            o.write(" Length   Method    Size  Cmpr    Date    Time   CRC-32   Name\n");
            o.write("--------  ------  ------- ---- ---------- ----- --------  ----\n");
        } else {
            o.write("  Length      Date    Time    Name\n");
            o.write("---------  ---------- -----   ----\n");
        }
    }
    var plain: u64 = 0;
    var small: u64 = 0;
    var b: [32]u8 = undefined;
    var c: [16]u8 = undefined;
    for (es) |e| {
        // What encryption puts before the data is not counted.
        const csize = if (e.encrypted()) e.csize -| 12 else e.csize;
        plain +|= e.size;
        small +|= csize;
        if (wide) {
            o.print("{d: >8}  {s: <6} {d: >8}", .{ e.size, method(e, &c), csize });
            o.print(" {s: >4} {s} {x:0>8} {s}{f}\n", .{ saved(e.size, csize, &c), moment(e, &b), e.crc, if (e.encrypted()) "*" else " ", shown(e.name) });
        } else o.print("{d: >9}  {s}  {s}{f}\n", .{ e.size, moment(e, &b), if (e.encrypted()) "*" else " ", shown(e.name) });
    }
    if (quiet > 1) return;
    const s = if (es.len == 1) "" else "s";
    if (wide) {
        o.write("--------          -------  ---                            -------\n");
        o.print("{d: >8}         {d: >8} {s: >4}                            {d} file{s}\n", .{ plain, small, saved(plain, small, &c), es.len, s });
    } else {
        o.write("---------                     -------\n");
        o.print("{d: >9}                     {d} file{s}\n", .{ plain, es.len, s });
    }
}

// ── Testing and piping ──────────────────────────────────────────────────────

fn complain(e: *const Entry, x: anyerror) void {
    if (x == error.OutOfMemory) core.oom();
    note(code(x));
    if (x == error.Unsupported) {
        var b: [16]u8 = undefined;
        core.warn("{f}: unsupported compression method {s}", .{ core.qf(e.name), method(e, &b) });
    } else core.warn("{f}: {s}", .{ core.qf(e.name), why(x) });
}

fn check(es: []const *const Entry) void {
    var bad = false;
    for (es) |e| {
        var none: std.Io.Writer.Discarding = .init(&.{});
        const r = if (zip.impossible(e)) error.BadLength else archive.extract(e, &none.writer, &buffers);
        if (r) {
            if (quiet > 0) continue;
            core.out.write("    testing: ");
            padded(e.name);
            core.out.write("   OK\n");
        } else |x| {
            bad = true;
            complain(e, x);
        }
        if (core.out.failed()) return;
    }
    if (es.len == 0 or quiet > 1) return;
    if (bad) {
        core.out.print("At least one error was detected in {f}.\n", .{shown(archive_name)});
    } else core.out.print("No errors detected in compressed data of {f}{s}.\n", .{
        shown(archive_name),
        if (wanted.items.len + unwanted.items.len == 0) @as([]const u8, "") else if (es.len == 1) " for the 1 file tested" else std.fmt.allocPrint(core.arena, " for the {d} files tested", .{es.len}) catch core.oom(),
    });
}

/// A descriptor as the target of a decoder, which stops at the first failure.
const Sink = struct {
    fd: sys.fd_t,
    err: ?sys.Error = null,
    w: std.Io.Writer,

    fn init(fd: sys.fd_t) Sink {
        return .{ .fd = fd, .w = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, repeat: usize) std.Io.Writer.Error!usize {
        const s: *Sink = @alignCast(@fieldParentPtr("w", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try s.put(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..repeat) |_| try s.put(last);
        return n + last.len * repeat;
    }

    fn put(s: *Sink, b: []const u8) std.Io.Writer.Error!void {
        sys.writeAll(s.fd, b) catch |e| {
            s.err = e;
            return error.WriteFailed;
        };
    }
};

fn pipe(es: []const *const Entry) void {
    for (es) |e| {
        if (e.kind() == .directory) continue;
        var s: Sink = .init(1);
        archive.extract(e, &s.w, &buffers) catch |x| {
            if (s.err) |se| {
                core.fail(se, "write error", .{});
                note(50);
                return;
            }
            complain(e, x);
        };
    }
}

// ── Extracting ──────────────────────────────────────────────────────────────

var root: sys.fd_t = sys.cwd;
/// The directory of the last member, as the next is likely to be there too.
var place: ?struct { path: []const u8, dir: sys.fd_t } = null;
/// Set while a file is incomplete, so that a signal can remove it.
var temporary: ?struct { dir: sys.fd_t, name: []const u8 } = null;
var temporary_name: [24]u8 = undefined;

const Made = struct { path: []const u8, mode: ?u32, mtime: i64 };
var made: std.ArrayListUnmanaged(Made) = .empty;
/// `replace` when something had the name and may be replaced.
const Link = struct { e: *const Entry, path: []const u8, target: []const u8, replace: bool };
var links: std.ArrayListUnmanaged(Link) = .empty;

fn dropTemporary() void {
    if (temporary) |t| sys.unlinkAt(t.dir, t.name) catch {};
    temporary = null;
}

fn onSignal(n: c_int) callconv(.c) void {
    dropTemporary();
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

/// The shown form of a path in the target directory.
fn below(path: []const u8) []const u8 {
    return if (into) |d| core.join(d, path) else path;
}

fn extract(es: []const *const Entry) void {
    if (into) |d| {
        sys.mkdirAt(sys.cwd, d, 0o777) catch |e| if (e != error.EEXIST) core.dieErr(if (e == error.ENOSPC) 50 else 2, e, "cannot create directory {f}", .{core.qa(d)});
        root = sys.open(d, .{ .directory = true }) catch |e| core.dieErr(2, e, "cannot open directory {f}", .{core.qa(d)});
    } else root = sys.open(".", .{ .directory = true }) catch |e| core.dieErr(50, e, "cannot open the current directory", .{});
    inline for (.{ "HUP", "INT", "TERM", "PIPE" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
    core.at_exit = &dropTemporary;

    for (es) |e| {
        member(e);
        if (core.out.failed()) break;
    }
    if (links.items.len > 0) {
        say("finishing deferred symbolic links:\n", .{});
        for (links.items) |l| link(l);
    }
    // Below before above, as making a file changes the time of its directory.
    var i = made.items.len;
    while (i > 0) {
        i -= 1;
        const m = made.items[i];
        const dir = walk(m.path, false) catch continue;
        defer if (dir != root) sys.close(dir);
        if (no_times == 0) sys.futimens(dir, .{ .at = .{ .sec = m.mtime } }, .{ .at = .{ .sec = m.mtime } }) catch {};
        if (m.mode) |x| sys.fchmod(dir, x) catch |e| {
            core.fail(e, "cannot set the permissions of {f}", .{core.qa(below(m.path))});
            note(1);
        };
    }
}

/// The time of a member in seconds since 1970. MS-DOS times are local ones.
fn timeOf(e: *const Entry) i64 {
    if (e.mtime()) |t| return t;
    const d: zip.DosTime = .from(e.dos);
    const wall = core.time.daysFromCivil(d.year, d.month, d.day) * 86400 + @as(i64, d.hour) * 3600 + @as(i64, d.min) * 60 + d.sec;
    return zone.toUnix(wall) orelse wall - zone.at(wall).off;
}

/// Open directory `path` below the target, never through a symbolic link, making
/// what is missing if `make`. The result is `root` for "".
fn walk(path: []const u8, make: bool) sys.Error!sys.fd_t {
    var dir = root;
    errdefer if (dir != root) sys.close(dir);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |c| {
        const how: sys.Open = .{ .directory = true, .nofollow = true };
        const next = sys.openAt(dir, c, how) catch |e| again: {
            if (e != error.ENOENT or !make) return e;
            sys.mkdirAt(dir, c, 0o777) catch |m| if (m != error.EEXIST) return m;
            break :again try sys.openAt(dir, c, how);
        };
        if (dir != root) sys.close(dir);
        dir = next;
    }
    return dir;
}

const At = struct { dir: sys.fd_t, name: []const u8 };

/// The open directory a path is in, and its last component. Says so when it fails.
fn enter(path: []const u8) ?At {
    const k = std.mem.lastIndexOfScalar(u8, path, '/');
    const head = if (k) |i| path[0..i] else "";
    const leaf = if (k) |i| path[i + 1 ..] else path;
    if (place) |p| {
        if (std.mem.eql(u8, p.path, head)) return .{ .dir = p.dir, .name = leaf };
        if (p.dir != root) sys.close(p.dir);
        place = null;
    }
    const dir = walk(head, true) catch |e| {
        // What Linux and macOS say when the last step was a link.
        const in_the_way = e == error.ELOOP or e == error.ENOTDIR;
        if (in_the_way) {
            core.warn("{f}: not extracted, as part of the path is a symbolic link or a file", .{core.qf(below(path))});
        } else core.fail(e, "cannot create directory {f}", .{core.qa(below(head))});
        note(if (in_the_way) 2 else 50);
        return null;
    };
    place = .{ .path = core.dupe(head), .dir = dir };
    return .{ .dir = dir, .name = leaf };
}

fn member(e: *const Entry) void {
    if (std.mem.startsWith(u8, e.name, "/")) {
        core.warn("{f}: the leading slash is left out", .{core.qf(e.name)});
        note(1);
    }
    const kind = e.kind();
    if (junk and kind == .directory) return;
    var path = zip.safePath(core.arena, e.name) catch |x| {
        // "./" is the target directory itself.
        if (x == error.Empty and kind == .directory) return;
        if (x == error.OutOfMemory) core.oom();
        core.warn("{f}: refused, as the name {s}", .{ core.qf(e.name), switch (x) {
            error.Climbs => "holds \"..\" and could lead out of the directory",
            error.Nul => "holds a NUL byte",
            error.TooLong => "is too long",
            else => "is empty",
        } });
        return note(2);
    };
    if (junk) if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| {
        path = path[k + 1 ..];
    };
    switch (kind) {
        .directory => return directory(e, path),
        .special => {
            core.warn("{f}: refused, as it is neither a file, a directory nor a symbolic link", .{core.qf(e.name)});
            return note(2);
        },
        .file, .link => {},
    }
    // Before anything is changed on disk.
    if (e.encrypted()) return complain(e, error.Encrypted);
    if (e.method != zip.stored and e.method != zip.deflated) return complain(e, error.Unsupported);
    if (zip.impossible(e)) return complain(e, error.BadLength);

    var replace = false;
    while (true) {
        if (freshen or update) {
            // Not even its directory is made for a file that stays away.
            const st = look(path);
            if (st == null and freshen and !update) return;
            if (st) |s| if (s.mtime.sec >= timeOf(e)) return;
        }
        const at = enter(path) orelse return;
        const st = sys.statAt(at.dir, at.name, .nofollow) catch |x| {
            if (x == error.ENOENT) break;
            core.fail(x, "{f}", .{core.qf(below(path))});
            return note(50);
        };
        if (st.isDir()) {
            core.warn("{f}: not extracted, as a directory has the name", .{core.qf(below(path))});
            return note(2);
        }
        switch (existing) {
            .replace => {},
            .keep => return,
            .ask => switch (ask(below(path))) {
                .yes => {},
                .no => return,
                .rename => |n| {
                    path = zip.safePath(core.arena, n) catch {
                        core.warn("{f}: not a name below the directory", .{core.qf(n)});
                        continue;
                    };
                    continue;
                },
            },
        }
        replace = true;
        break;
    }
    const at = enter(path) orelse return;
    if (kind == .link) return deferLink(e, path, replace);
    regular(e, path, at, replace);
}

/// What is at a path, or null when that is nothing or cannot be reached.
fn look(path: []const u8) ?sys.Stat {
    const k = std.mem.lastIndexOfScalar(u8, path, '/');
    const dir = walk(if (k) |i| path[0..i] else "", false) catch return null;
    defer if (dir != root) sys.close(dir);
    return sys.statAt(dir, if (k) |i| path[i + 1 ..] else path, .nofollow) catch null;
}

fn directory(e: *const Entry, path: []const u8) void {
    if (freshen and !update) return;
    const at = enter(path) orelse return;
    // Until the end the owner must be able to work in it.
    sys.mkdirAt(at.dir, at.name, 0o777) catch |x| {
        if (x == error.EEXIST) {
            const st = sys.statAt(at.dir, at.name, .nofollow) catch return;
            if (st.isDir()) return;
        }
        core.fail(x, "cannot create directory {f}", .{core.qa(below(path))});
        return note(50);
    };
    say("   creating: {f}/\n", .{shown(below(path))});
    made.append(core.arena, .{ .path = path, .mode = if (e.unixMode()) |m| m & 0o777 else null, .mtime = timeOf(e) }) catch core.oom();
}

fn regular(e: *const Entry, path: []const u8, at: At, replace: bool) void {
    say("{s}", .{if (e.method == zip.stored) " extracting: " else "  inflating: "});
    padded(below(path));
    say("  \n", .{});
    const failed = struct {
        fn f(x: sys.Error, p: []const u8) void {
            dropTemporary();
            core.fail(x, "cannot write {f}", .{core.qa(below(p))});
            note(50);
        }
    }.f;
    const prefix = ".zunzip-";
    @memcpy(temporary_name[0..prefix.len], prefix);
    core.fs.randomName(temporary_name[prefix.len..]) catch |x| return failed(x, path);
    // Noted first, so that a signal at any moment finds it.
    temporary = .{ .dir = at.dir, .name = &temporary_name };
    const fd = sys.openAt(at.dir, &temporary_name, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |x| {
        temporary = null;
        return failed(x, path);
    };
    var s: Sink = .init(fd);
    archive.extract(e, &s.w, &buffers) catch |x| {
        sys.close(fd);
        if (s.err) |w| return failed(w, path);
        dropTemporary();
        return complain(e, x);
    };
    // Set-id bits are never taken from an archive.
    const perm = if (e.unixMode()) |m| m & 0o777 else 0o666 & ~sys.getUmask();
    sys.fchmod(fd, perm) catch |x| {
        sys.close(fd);
        return failed(x, path);
    };
    if (no_times < 2) {
        const t: sys.SetTime = .{ .at = .{ .sec = timeOf(e) } };
        sys.futimens(fd, t, t) catch {};
    }
    sys.closeChecked(fd) catch |x| return failed(x, path);
    settle(at, replace or existing == .replace) catch |x| return failed(x, path);
    temporary = null;
}

/// Give the temporary file its name, without replacing what appeared meanwhile.
fn settle(at: At, replace: bool) sys.Error!void {
    if (replace) return sys.renameAt(at.dir, &temporary_name, at.dir, at.name, .replace);
    sys.renameAt(at.dir, &temporary_name, at.dir, at.name, .noreplace) catch |x| {
        if (x != error.ENOSYS and x != error.EINVAL) return x;
        // No such call here. A hard link does the same where there are such links.
        if (sys.linkAt(at.dir, &temporary_name, at.dir, at.name, .nofollow)) {
            return sys.unlinkAt(at.dir, &temporary_name);
        } else |y| if (y == error.EEXIST) return y;
        if (sys.statAt(at.dir, at.name, .nofollow)) |_| return error.EEXIST else |y| if (y != error.ENOENT) return y;
        return sys.renameAt(at.dir, &temporary_name, at.dir, at.name, .replace);
    };
}

fn deferLink(e: *const Entry, path: []const u8, replace: bool) void {
    var b: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    if (e.size >= b.len) return complain(e, error.BadLength);
    archive.extract(e, &w, &buffers) catch |x| return complain(e, x);
    const target = core.dupe(w.buffered());
    if (!zip.linkStays(path, target)) {
        core.warn("{f}: refused, as the symbolic link leads to {f}, out of the directory", .{ core.qf(e.name), core.qf(target) });
        return note(2);
    }
    say("    linking: ", .{});
    padded(below(path));
    say("  -> {f} \n", .{shown(target)});
    links.append(core.arena, .{ .e = e, .path = path, .target = target, .replace = replace }) catch core.oom();
}

fn link(l: Link) void {
    const at = enter(l.path) orelse return;
    const done = if (l.replace or existing == .replace) replaced: {
        // Never a moment without the name.
        core.fs.randomName(temporary_name[8..]) catch |x| break :replaced x;
        temporary = .{ .dir = at.dir, .name = &temporary_name };
        sys.symlinkAt(l.target, at.dir, &temporary_name) catch |x| {
            temporary = null;
            break :replaced x;
        };
        sys.renameAt(at.dir, &temporary_name, at.dir, at.name, .replace) catch |x| {
            dropTemporary();
            break :replaced x;
        };
        temporary = null;
    } else sys.symlinkAt(l.target, at.dir, at.name);
    done catch |x| {
        core.fail(x, "cannot create symbolic link {f}", .{core.qa(below(l.path))});
        return note(50);
    };
    if (no_times < 2) {
        const t: sys.SetTime = .{ .at = .{ .sec = timeOf(l.e) } };
        sys.utimensAt(at.dir, at.name, t, t, .nofollow) catch {};
    }
    say("  ", .{});
    padded(below(l.path));
    say(" -> {f}\n", .{shown(l.target)});
}

const Answer = union(enum) { yes, no, rename: []const u8 };
var answers: ?core.input.Lines = null;

fn line() ?[]const u8 {
    if (answers == null) answers = .init(0, '\n');
    const l = (answers.?.next() catch null) orelse return null;
    return core.dupe(l.text);
}

fn ask(path: []const u8) Answer {
    const e = core.errOut();
    core.out.flush();
    while (true) {
        e.print("replace {f}? [y]es, [n]o, [A]ll, [N]one, [r]ename: ", .{shown(path)});
        e.flush();
        const a = line() orelse {
            e.write(" NULL\n(EOF or read error, treating as \"[N]one\" ...)\n");
            existing = .keep;
            note(1);
            return .no;
        };
        switch (if (a.len > 0) a[0] else 0) {
            'y' => return .yes,
            'n' => return .no,
            'A' => {
                existing = .replace;
                return .yes;
            },
            'N' => {
                existing = .keep;
                return .no;
            },
            'r' => {
                e.write("new name: ");
                e.flush();
                const n = line() orelse return .no;
                if (n.len > 0) return .{ .rename = n };
            },
            else => e.print("error:  invalid response [{f}]\n", .{shown(a)}),
        }
    }
}
