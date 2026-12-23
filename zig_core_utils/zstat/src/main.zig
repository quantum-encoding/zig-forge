//! zstat - show what the system knows of files and file systems, as GNU stat does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const names = @import("fstypes.zig");

pub const std_options = core.std_options;

const help =
    \\Usage: zstat [OPTION]... FILE...
    \\Display file or file system status.
    \\
    \\  -L, --dereference     follow links
    \\  -f, --file-system     display file system status instead of file status
    \\      --cached=MODE     accepted (always, never, default); no effect here
    \\  -c, --format=FORMAT   use the specified FORMAT instead of the default;
    \\                          output a newline after each use of FORMAT
    \\      --printf=FORMAT   like --format, but interpret backslash escapes,
    \\                          and do not output a mandatory trailing newline
    \\  -t, --terse           print the information in terse form
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\The valid format sequences for files (without --file-system):
    \\
    \\  %a   permission bits in octal (see '#' and '0' printf flags)
    \\  %A   permission bits and file type in human readable form
    \\  %b   number of blocks allocated (see %B)
    \\  %B   the size in bytes of each block reported by %b
    \\  %C   SELinux security context string
    \\  %d   device number in decimal (st_dev)
    \\  %D   device number in hex (st_dev)
    \\  %Hd  major device number in decimal
    \\  %Ld  minor device number in decimal
    \\  %f   raw mode in hex
    \\  %F   file type
    \\  %g   group ID of owner
    \\  %G   group name of owner
    \\  %h   number of hard links
    \\  %i   inode number
    \\  %m   mount point
    \\  %n   file name
    \\  %N   quoted file name with dereference if symbolic link
    \\  %o   optimal I/O transfer size hint
    \\  %s   total size, in bytes
    \\  %r   device type in decimal (st_rdev)
    \\  %R   device type in hex (st_rdev)
    \\  %Hr  major device type in decimal, for character/block device special files
    \\  %Lr  minor device type in decimal, for character/block device special files
    \\  %t   major device type in hex, for character/block device special files
    \\  %T   minor device type in hex, for character/block device special files
    \\  %u   user ID of owner
    \\  %U   user name of owner
    \\  %w   time of file birth, human-readable; - if unknown
    \\  %W   time of file birth, seconds since Epoch; 0 if unknown
    \\  %x   time of last access, human-readable
    \\  %X   time of last access, seconds since Epoch
    \\  %y   time of last data modification, human-readable
    \\  %Y   time of last data modification, seconds since Epoch
    \\  %z   time of last status change, human-readable
    \\  %Z   time of last status change, seconds since Epoch
    \\
    \\Valid format sequences for file systems:
    \\
    \\  %a   free blocks available to non-superuser
    \\  %b   total data blocks in file system
    \\  %c   total file nodes in file system
    \\  %d   free file nodes in file system
    \\  %f   free blocks in file system
    \\  %i   file system ID in hex
    \\  %l   maximum length of filenames
    \\  %n   file name
    \\  %s   block size (for faster transfers)
    \\  %S   fundamental block size (for block counts)
    \\  %t   file system type in hex
    \\  %T   file system type in human readable form
    \\
    \\--terse is equivalent to the following FORMAT:
    \\    %n %s %b %f %u %g %D %i %h %t %T %X %Y %Z %W %o
    \\--terse --file-system is equivalent to the following FORMAT:
    \\    %n %i %l %t %s %S %b %f %a %c %d
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zstat", help, run);
}

// ── Numbers and text in printf's way ────────────────────────────────────────

/// What stands between "%" and the letter.
const Spec = struct {
    minus: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: usize = 0,
    prec: ?usize = null,

    fn pad(s: Spec, body: []const u8) void {
        const n = s.width -| body.len;
        if (!s.minus) core.out.splat(' ', n);
        core.out.write(body);
        if (s.minus) core.out.splat(' ', n);
    }

    fn text(s: Spec, t: []const u8) void {
        s.pad(t[0..@min(t.len, s.prec orelse t.len)]);
    }

    fn digits(s: Spec, sign: []const u8, d0: []const u8) void {
        var d = d0;
        if (s.prec == 0 and std.mem.eql(u8, d, "0")) d = "";
        const zeros = if (s.prec) |p| p -| d.len else if (s.zero and !s.minus) s.width -| (sign.len + d.len) else 0;
        const total = sign.len + zeros + d.len;
        if (!s.minus) core.out.splat(' ', s.width -| total);
        core.out.write(sign);
        core.out.splat('0', zeros);
        core.out.write(d);
        if (s.minus) core.out.splat(' ', s.width -| total);
    }

    fn int(s: Spec, v: i64) void {
        var b: [24]u8 = undefined;
        const d = std.fmt.bufPrint(&b, "{d}", .{@abs(v)}) catch unreachable;
        s.digits(if (v < 0) "-" else if (s.plus) "+" else if (s.space) " " else "", d);
    }

    fn uint(s: Spec, v: u64) void {
        var b: [24]u8 = undefined;
        var x = s;
        x.plus = false;
        x.digits("", std.fmt.bufPrint(&b, "{d}", .{v}) catch unreachable);
    }

    fn octal(s: Spec, v: u64) void {
        var b: [24]u8 = undefined;
        // "#" makes sure of one leading zero.
        s.digits("", std.fmt.bufPrint(&b, "{s}{o}", .{ if (s.alt and v != 0) "0" else "", v }) catch unreachable);
    }

    fn hex(s: Spec, v: u64) void {
        var b: [24]u8 = undefined;
        s.digits(if (s.alt and v != 0) "0x" else "", std.fmt.bufPrint(&b, "{x}", .{v}) catch unreachable);
    }

    /// Seconds since 1970, with as many decimals as the precision asks for.
    fn epoch(s: Spec, t: sys.Time, dot: bool) void {
        if (!dot) return s.int(t.sec);
        const n = s.prec orelse 9;
        var div: u64 = 1;
        for (@min(n, 9)..9) |_| div *= 10;
        const one = 1_000_000_000 / div;
        var sec = t.sec;
        var part = t.nsec / div;
        const minus = sec < 0;
        // Times before 1970 count down from the next second, unless what the
        // precision keeps of that is nothing.
        if (minus and t.nsec > 0) {
            part = one - part - @intFromBool(t.nsec % div != 0);
            if (part != 0) sec += 1;
        }
        var b: [48]u8 = undefined;
        var f: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&f, "{d:0>9}", .{part * div}) catch unreachable;
        const whole = std.fmt.bufPrint(&b, "{d}", .{@abs(sec)}) catch unreachable;
        const sign = if (minus) "-" else if (s.plus) "+" else if (s.space) " " else "";
        const tail = if (n == 0) 0 else n + 1;
        const len = sign.len + whole.len + tail;
        if (!s.minus and !s.zero) core.out.splat(' ', s.width -| len);
        core.out.write(sign);
        if (s.zero and !s.minus) core.out.splat('0', s.width -| len);
        core.out.write(whole);
        if (n > 0) {
            core.out.byte('.');
            core.out.write(f[0..@min(n, 9)]);
            core.out.splat('0', n -| 9);
        }
        if (s.minus) core.out.splat(' ', s.width -| len);
    }
};

// ── What is shown ───────────────────────────────────────────────────────────

const Subject = union(enum) { file: sys.Stat, system: sys.FsInfo };

var zone: ?core.time.Zone = null;
var follow = false;
/// The long form shows names as they are.
var quote = true;

fn quoted(s: []const u8) []const u8 {
    return if (quote) std.fmt.allocPrint(core.arena, "{f}", .{core.qa(s)}) catch core.oom() else s;
}

fn date(s: Spec, t: ?sys.Time) void {
    const at = t orelse return s.text("-");
    if (zone == null) zone = .local();
    var b: core.quote.Buf = .{};
    core.time.strftime(&b, "%Y-%m-%d %H:%M:%S.%N %z", zone.?.tm(at));
    s.text(b.text());
}

/// A device number as C's dev_t holds it.
fn device(major: u32, minor: u32) u64 {
    if (!sys.is_linux) return @as(u64, major) << 24 | minor;
    return (@as(u64, major & 0xfffff000) << 32) | (@as(u64, major & 0xfff) << 8) |
        (@as(u64, minor & 0xffffff00) << 12) | (minor & 0xff);
}

/// Systems also say 1970 for "unknown".
fn birth(st: sys.Stat) ?sys.Time {
    const t = st.btime orelse return null;
    return if (t.sec == 0 and t.nsec == 0) null else t;
}

fn ofFile(s: Spec, part: u8, c: u8, st: sys.Stat, name: []const u8, dot: bool) bool {
    const link = st.isLink();
    switch (c) {
        'n' => s.text(name),
        'N' => {
            var q = quoted(name);
            if (link) {
                var b: [65536]u8 = undefined;
                const t = sys.readlinkAt(sys.cwd, name, &b) catch |e| {
                    core.fail(e, "cannot read symbolic link {f}", .{core.qa(name)});
                    return false;
                };
                q = std.fmt.allocPrint(core.arena, "{s} -> {s}", .{ q, quoted(t) }) catch core.oom();
            }
            s.text(q);
        },
        'd' => s.uint(switch (part) {
            'H' => st.dev_major,
            'L' => st.dev_minor,
            else => device(st.dev_major, st.dev_minor),
        }),
        'D' => s.hex(device(st.dev_major, st.dev_minor)),
        'i' => s.uint(st.ino),
        'a' => s.octal(st.perm()),
        'A' => s.text(&([1]u8{core.mode.letter(st.mode)} ++ core.mode.text(st.mode))),
        'f' => s.hex(st.mode),
        'F' => s.text(core.remove.kindName(st)),
        'h' => s.uint(st.nlink),
        'u' => s.uint(st.uid),
        'U' => s.text(if (core.users.byUid(st.uid)) |x| x.name else "UNKNOWN"),
        'g' => s.uint(st.gid),
        'G' => s.text(if (core.users.groupByGid(st.gid)) |x| x.name else "UNKNOWN"),
        'm' => s.text(mountPoint(name, st) orelse {
            s.text("?");
            return false;
        }),
        's' => s.uint(st.size),
        'r' => s.uint(switch (part) {
            'H' => st.rdev_major,
            'L' => st.rdev_minor,
            else => device(st.rdev_major, st.rdev_minor),
        }),
        'R' => s.hex(device(st.rdev_major, st.rdev_minor)),
        't' => s.hex(st.rdev_major),
        'T' => s.hex(st.rdev_minor),
        'B' => s.uint(512),
        'b' => s.uint(st.blocks),
        'o' => s.uint(st.blksize),
        'w' => date(s, birth(st)),
        'W' => s.epoch(birth(st) orelse .{}, dot),
        'x' => date(s, st.atime),
        'X' => s.epoch(st.atime, dot),
        'y' => date(s, st.mtime),
        'Y' => s.epoch(st.mtime, dot),
        'z' => date(s, st.ctime),
        'Z' => s.epoch(st.ctime, dot),
        'C' => {
            var b: [4096]u8 = undefined;
            const x = sys.getAttr(name, "security.selinux", &b, if (follow) .follow else .nofollow) catch |e| {
                core.fail(e, "failed to get security context of {f}", .{core.qa(name)});
                s.text("?");
                return false;
            };
            s.text(std.mem.trimEnd(u8, x, "\x00"));
        },
        else => core.out.byte('?'),
    }
    return true;
}

fn ofSystem(s: Spec, c: u8, i: sys.FsInfo, name: []const u8) bool {
    switch (c) {
        'n' => s.text(name),
        'i' => s.hex(@as(u64, i.fsid[0]) << 32 | i.fsid[1]),
        'l' => s.uint(i.namelen),
        't' => s.hex(i.type),
        'T' => {
            const given = std.mem.sliceTo(&i.type_name, 0);
            var b: [40]u8 = undefined;
            s.text(if (given.len > 0) given else names.name(i.type) orelse
                std.fmt.bufPrint(&b, "UNKNOWN (0x{x})", .{i.type}) catch unreachable);
        },
        'b' => s.uint(i.blocks),
        'f' => s.uint(i.bfree),
        'a' => s.uint(i.bavail),
        's' => s.uint(i.bsize),
        'S' => s.uint(i.frsize),
        'c' => s.uint(i.files),
        'd' => s.uint(i.ffree),
        else => core.out.byte('?'),
    }
    return true;
}

/// Where the file system a file is on is attached: the highest directory above it
/// that is still on the same device.
fn mountPoint(name: []const u8, st: sys.Stat) ?[]const u8 {
    const path = p: {
        if (st.isLink() and !follow) {
            const dir = core.fs.canonical(core.fs.dirName(name), .all, false) catch |e| break :p e;
            break :p core.join(dir, core.copy.baseName(name));
        }
        break :p core.fs.canonical(name, .all, false);
    } catch |e| {
        core.fail(e, "failed to canonicalize {f}", .{core.qa(name)});
        return null;
    };
    if (bound(path)) |m| return m;
    var d: []const u8 = if (st.isDir()) path else core.fs.dirName(path);
    const dev = st.dev();
    while (d.len > 1) {
        const up = core.fs.dirName(d);
        const s = sys.stat(up) catch return d;
        if (s.dev() != dev) return d;
        d = up;
    }
    return d;
}

/// A file or directory that is itself a mount shows as the longest entry of the
/// kernel's list that covers it.
fn bound(path: []const u8) ?[]const u8 {
    if (!sys.is_linux) return null;
    const list = core.input.readFile("/proc/self/mountinfo") catch return null;
    var best: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        for (0..4) |_| _ = f.next();
        const on = unescape(f.next() orelse continue);
        if (!std.mem.startsWith(u8, path, on)) continue;
        if (on.len > 1 and path.len > on.len and path[on.len] != '/') continue;
        // A later entry for the same place lies on top of the earlier one.
        if (best == null or on.len >= best.?.len) best = on;
    }
    return best;
}

/// The list writes a space as \040 and so on.
fn unescape(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    const b = core.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        const code = if (s[i] == '\\' and i + 4 <= s.len) std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch null else null;
        b[n] = code orelse s[i];
        i += if (code != null) 4 else 1;
    }
    return b[0..n];
}

// ── Formats ─────────────────────────────────────────────────────────────────

/// Show `x` as `fmt` says. False when some part could not be had.
fn show(fmt: []const u8, escapes: bool, name: []const u8, x: Subject) bool {
    const out = core.out;
    var ok = true;
    var i: usize = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        i += 1;
        if (c == '\\' and escapes) {
            i = escape(fmt, i);
            continue;
        }
        if (c != '%') {
            out.byte(c);
            continue;
        }
        const from = i - 1;
        var s: Spec = .{};
        while (i < fmt.len) : (i += 1) switch (fmt[i]) {
            '-' => s.minus = true,
            '+' => s.plus = true,
            ' ' => s.space = true,
            '#' => s.alt = true,
            '0' => s.zero = true,
            '\'', 'I' => {},
            else => break,
        };
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
            s.width = @min(s.width *| 10 +| (fmt[i] - '0'), std.math.maxInt(i32));
        const dot = i < fmt.len and fmt[i] == '.';
        if (dot) {
            i += 1;
            var n: ?usize = null;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
                n = @min((n orelse 0) *| 10 +| (fmt[i] - '0'), std.math.maxInt(i32));
            s.prec = n;
        }
        if (i == fmt.len or fmt[i] == '%') {
            // Only a bare "%" stands for itself.
            if (i - from > 1) core.die(1, "{f}: invalid directive", .{core.q(fmt[from..@min(i + 1, fmt.len)])});
            out.byte('%');
            i = @min(i + 1, fmt.len);
            continue;
        }
        var letter = fmt[i];
        var part: u8 = 0;
        i += 1;
        if ((letter == 'H' or letter == 'L') and x == .file and i < fmt.len and (fmt[i] == 'd' or fmt[i] == 'r')) {
            part = letter;
            letter = fmt[i];
            i += 1;
        }
        const time = x == .file and std.mem.indexOfScalar(u8, "WXYZ", letter) != null;
        // A lone dot is precision 0, except for times, where it means nine digits.
        if (dot and s.prec == null and !time) s.prec = 0;
        const good = switch (x) {
            .file => |st| ofFile(s, part, letter, st, name, dot),
            .system => |f| ofSystem(s, letter, f, name),
        };
        if (!good) ok = false;
    }
    return ok;
}

/// Write the escape whose text starts at `i`; returns where it ends.
fn escape(fmt: []const u8, at: usize) usize {
    const out = core.out;
    var i = at;
    if (i == fmt.len) {
        core.warn("warning: backslash at end of format", .{});
        out.byte('\\');
        return i;
    }
    const c = fmt[i];
    if (c >= '0' and c <= '7') {
        var v: u32 = 0;
        const end = @min(fmt.len, i + 3);
        while (i < end and fmt[i] >= '0' and fmt[i] <= '7') : (i += 1) v = v * 8 + (fmt[i] - '0');
        out.byte(@truncate(v));
        return i;
    }
    if (c == 'x' and i + 1 < fmt.len and std.ascii.isHex(fmt[i + 1])) {
        i += 1;
        var v: u32 = 0;
        const end = @min(fmt.len, i + 2);
        while (i < end and std.ascii.isHex(fmt[i])) : (i += 1) v = v * 16 + (std.fmt.charToDigit(fmt[i], 16) catch unreachable);
        out.byte(@truncate(v));
        return i;
    }
    out.byte(switch (c) {
        'a' => 7,
        'b' => 8,
        'e' => 27,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 11,
        '"', '\\' => c,
        else => other: {
            core.warn("warning: unrecognized escape '\\{c}'", .{c});
            break :other c;
        },
    });
    return i + 1;
}

const terse_file = "%n %s %b %f %u %g %D %i %h %t %T %X %Y %Z %W %o\n";
const terse_system = "%n %i %l %t %s %S %b %f %a %c %d\n";
const long_system = "  File: \"%n\"\n    ID: %-8i Namelen: %-7l Type: %T\n" ++
    "Block size: %-10s Fundamental block size: %S\n" ++
    "Blocks: Total: %-10b Free: %-10f Available: %a\n" ++
    "Inodes: Total: %-10c Free: %d\n";

fn longFile(device_file: bool) []const u8 {
    const head = "  File: %N\n  Size: %-10s\tBlocks: %-10b IO Block: %-6o %F\n";
    const tail = "Access: (%04a/%10.10A)  Uid: (%5u/%8U)   Gid: (%5g/%8G)\n" ++
        "Access: %x\nModify: %y\nChange: %z\n Birth: %w\n";
    return if (device_file)
        head ++ "Device: %Hd,%Ld\tInode: %-11i Links: %-5h Device type: %Hr,%Lr\n" ++ tail
    else
        head ++ "Device: %Hd,%Ld\tInode: %-11i Links: %h\n" ++ tail;
}

fn run(args: []const []const u8) u8 {
    const O = enum { deref, system, cached, format, printf, terse, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .deref, .s = 'L', .l = "dereference" },
        .{ .id = .system, .s = 'f', .l = "file-system" },
        .{ .id = .format, .s = 'c', .l = "format", .arg = .required },
        .{ .id = .printf, .l = "printf", .arg = .required },
        .{ .id = .terse, .s = 't', .l = "terse" },
        .{ .id = .cached, .l = "cached", .arg = .required },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var system = false;
    var terse = false;
    var format: ?[]const u8 = null;
    var escapes = false;
    while (p.next()) |x| switch (x.id) {
        .deref => follow = true,
        .system => system = true,
        .format => {
            format = x.value;
            escapes = false;
        },
        .printf => {
            format = x.value;
            escapes = true;
        },
        .terse => terse = true,
        .cached => {
            const Mode = enum { default, never, always };
            _ = core.opts.choice(Mode, "--cached", x.value.?, &.{ .{ "default", .default }, .{ "never", .never }, .{ "always", .always } }, 1);
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    quote = format != null or terse;
    var ok = true;
    for (p.operands.items) |f| {
        const input = std.mem.eql(u8, f, "-");
        if (system) {
            if (input) {
                core.warn("using {f} to denote standard input does not work in file system mode", .{core.qa(f)});
                ok = false;
                continue;
            }
            const i = sys.fsInfo(f) catch |e| {
                core.fail(e, "cannot read file system information for {f}", .{core.qa(f)});
                ok = false;
                continue;
            };
            if (!show(format orelse if (terse) terse_system else long_system, escapes, f, .{ .system = i })) ok = false;
            if (format != null and !escapes) core.out.byte('\n');
        } else {
            const st = (if (input) sys.fstat(0) else sys.statAt(sys.cwd, f, if (follow) .follow else .nofollow)) catch |e| {
                if (input) core.fail(e, "cannot stat standard input", .{}) else core.fail(e, if (sys.is_linux) "cannot statx {f}" else "cannot stat {f}", .{core.qa(f)});
                ok = false;
                continue;
            };
            if (!show(format orelse if (terse) terse_file else longFile(st.isDevice()), escapes, f, .{ .file = st })) ok = false;
            if (format != null and !escapes) core.out.byte('\n');
        }
    }
    return if (ok) 0 else 1;
}
