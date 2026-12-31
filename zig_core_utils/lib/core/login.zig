//! Who is or was logged in, for who, users, uptime and pinky.
//!
//! Three sources: a utmp or wtmp file; systemd's sessions, which have taken its place
//! on many systems; and on macOS its own database. A system may have none of them, and
//! then nobody is known to be logged in, which is not an error.
//!
//! Whatever they say is untrusted. Names and hosts come from the network, and the files
//! may be writable by a group. So texts are printed through `clean`, a line leads to a
//! file only inside /dev, numbers are limited to what can be shown, and a file in
//! another format gives no records instead of nonsense.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const sys = @import("sys.zig");

pub const Kind = enum { empty, run_level, boot, new_time, old_time, init, login, user, dead, other };

pub const Entry = struct {
    kind: Kind,
    pid: i32 = 0,
    /// The terminal without "/dev/"; systemd's may have a service in front, as in
    /// "sshd pts/0".
    line: []const u8 = "",
    id: []const u8 = "",
    user: []const u8 = "",
    host: []const u8 = "",
    /// Seconds since 1970.
    time: i64 = 0,
    termination: i16 = 0,
    exit: i16 = 0,

    pub fn isUser(e: *const Entry) bool {
        return e.kind == .user and e.user.len > 0;
    }

    /// The process that the entry belongs to is known to have ended.
    pub fn isStale(e: *const Entry) bool {
        if (e.kind != .user or e.pid <= 0) return false;
        sys.kill(e.pid, 0) catch |x| return x == error.ESRCH;
        return false;
    }

    /// Somebody who is logged in now, by a record of now: what a session that was killed has left is none.
    pub fn isPresent(e: *const Entry) bool {
        return e.isUser() and !e.isStale();
    }

    /// The last part of the line, which names the terminal.
    pub fn terminal(e: *const Entry) []const u8 {
        return if (std.mem.lastIndexOfScalar(u8, e.line, ' ')) |i| e.line[i + 1 ..] else e.line;
    }
};

// ── Records of utmp and wtmp ────────────────────────────────────────────────

/// The record of glibc has 32-bit times where the processor also runs 32-bit programs,
/// as x86_64 does, and 64-bit ones elsewhere.
const Layout = enum(usize) {
    short = 384,
    long = 400,

    const native: Layout = if (builtin.cpu.arch == .x86_64) .short else .long;

    fn other(l: Layout) Layout {
        return if (l == .short) .long else .short;
    }
};

fn field(b: []const u8) []const u8 {
    return std.mem.sliceTo(b, 0);
}

/// Take a record apart; the texts stay in `b`.
fn decode(b: []const u8, l: Layout) Entry {
    const int = std.mem.readInt;
    const n = int(i16, b[0..2], builtin.cpu.arch.endian());
    const e = builtin.cpu.arch.endian();
    return .{
        .kind = if (n >= 0 and n <= 8) @enumFromInt(n) else .other,
        .pid = int(i32, b[4..8], e),
        .line = field(b[8..40]),
        .id = field(b[40..44]),
        .user = field(b[44..76]),
        .host = field(b[76..332]),
        .termination = int(i16, b[332..334], e),
        .exit = int(i16, b[334..336], e),
        // Without a sign, 32 bits last until 2106.
        .time = if (l == .short) int(u32, b[340..344], e) else int(i64, b[344..352], e),
    };
}

/// Whether bytes can be a record of this layout: the type, the padding after it and
/// the microseconds have to make sense.
fn plausible(b: []const u8, l: Layout) bool {
    const e = builtin.cpu.arch.endian();
    const n = std.mem.readInt(i16, b[0..2], e);
    if (n < 0 or n > 9 or b[2] != 0 or b[3] != 0) return false;
    const us = if (l == .short) std.mem.readInt(i32, b[344..348], e) else std.mem.readInt(i64, b[352..360], e);
    return us >= 0 and us < 1000000;
}

/// The layout of a file of `size` bytes that starts with `b`, or null if its records
/// make no sense in either. Where they do in both, it is the one of which the file holds
/// whole records, then the one in which some time is later than January 1970, then that
/// of this processor.
fn layoutOf(b: []const u8, size: u64) ?Layout {
    var best: ?Layout = null;
    var best_points: u8 = 0;
    for ([_]Layout{ .native, Layout.native.other() }) |l| {
        const n = @intFromEnum(l);
        if (b.len < n) continue;
        var dated = false;
        var i: usize = 0;
        while (i + n <= b.len and plausible(b[i..][0..n], l)) : (i += n) {
            const e = decode(b[i..][0..n], l);
            // Read as a long record, a short one has its microseconds as the time.
            if (e.kind != .empty and e.time >= 1000000) dated = true;
        }
        if (i + n <= b.len) continue;
        const points = 1 + 2 * @as(u8, @intFromBool(size % n == 0)) + @intFromBool(dated);
        if (points > best_points) {
            best = l;
            best_points = points;
        }
    }
    return best;
}

const File = struct {
    fd: sys.fd_t,
    size: u64,
    buf: [16 * 400]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    layout: ?Layout = null,

    fn next(f: *File) sys.Error!?Entry {
        if (f.layout == null) {
            f.end = try sys.readFull(f.fd, &f.buf);
            f.layout = layoutOf(f.buf[0..f.end], f.size) orelse {
                f.end = 0;
                return null;
            };
        }
        const size = @intFromEnum(f.layout.?);
        if (f.end - f.start < size) {
            std.mem.copyForwards(u8, f.buf[0 .. f.end - f.start], f.buf[f.start..f.end]);
            f.end -= f.start;
            f.start = 0;
            f.end += try sys.readFull(f.fd, f.buf[f.end..]);
            // A record that is cut short is none.
            if (f.end < size) return null;
        }
        const b = f.buf[f.start..][0..size];
        f.start += size;
        return decode(b, f.layout.?);
    }
};

// ── Sessions of systemd ─────────────────────────────────────────────────────

const sessions_dir = "/run/systemd/sessions";

const Sessions = struct {
    dir: sys.Dir,

    fn next(s: *Sessions) sys.Error!?Entry {
        while (try s.dir.next()) |e| {
            // Names of sessions are letters and digits; other files stand beside them.
            for (e.name) |c| {
                if (!std.ascii.isAlphanumeric(c)) break;
            } else {
                var b: [8192]u8 = undefined;
                const text = core.input.readInto(s.dir.fd, e.name, &b) catch continue;
                if (session(text)) |x| {
                    var r = x;
                    r.id = core.dupe(e.name);
                    return r;
                }
            }
        }
        return null;
    }
};

/// The value of a line KEY=VALUE, without the quotes it may have.
fn setting(text: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len <= key.len or l[key.len] != '=' or !std.mem.startsWith(u8, l, key)) continue;
        var v = l[key.len + 1 ..];
        if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return core.dupe(v);
        v = v[1 .. v.len - 1];
        const r = core.alloc(u8, v.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < v.len) : (i += 1) {
            if (v[i] == '\\' and i + 1 < v.len) i += 1;
            r[n] = v[i];
            n += 1;
        }
        return r[0..n];
    }
    return null;
}

/// An entry for a session of a person; null for the manager that systemd runs for
/// each of them, for services and for what makes no sense.
fn session(text: []const u8) ?Entry {
    const class = setting(text, "CLASS") orelse return null;
    if (!std.mem.startsWith(u8, class, "user") and !std.mem.eql(u8, class, "greeter")) return null;
    const uid = std.fmt.parseInt(u32, setting(text, "UID") orelse return null, 10) catch return null;
    var e: Entry = .{ .kind = .user };
    e.user = setting(text, "USER") orelse (core.users.byUid(uid) orelse return null).name;
    e.pid = std.fmt.parseInt(i32, setting(text, "LEADER") orelse "0", 10) catch 0;
    const us = std.fmt.parseInt(u64, setting(text, "REALTIME") orelse "0", 10) catch 0;
    e.time = @intCast(us / 1000000);
    e.host = setting(text, "REMOTE_HOST") orelse setting(text, "DISPLAY") orelse "";
    if (setting(text, "REMOTE_USER")) |u| if (e.host.len > 0) {
        e.host = std.mem.concat(core.arena, u8, &.{ u, "@", e.host }) catch core.oom();
    };
    e.line = setting(text, "TTY") orelse line: {
        const service = setting(text, "SERVICE") orelse setting(text, "SEAT") orelse return e;
        const pty = guessPty(uid, us) orelse break :line service;
        break :line std.mem.concat(core.arena, u8, &.{ service, " ", pty }) catch core.oom();
    };
    return e;
}

/// sshd does not tell systemd the terminal it opens. It is one that belongs to the
/// user and came to be within seconds of the start of the session.
fn guessPty(uid: u32, us: u64) ?[]const u8 {
    var d = sys.Dir.open(sys.cwd, "/dev/pts", .follow) catch return null;
    defer d.deinit();
    var best: ?[]const u8 = null;
    var best_time: u64 = std.math.maxInt(u64);
    while (d.nextChild() catch null) |e| {
        const st = sys.statAt(d.fd, e.name, .nofollow) catch continue;
        if (st.uid != uid or st.kind() != sys.S.IFCHR or st.ctime.sec < 0) continue;
        const t = @as(u64, @intCast(st.ctime.sec)) * 1000000 + st.ctime.nsec / 1000;
        if (t < us or t - us > 5000000 or t >= best_time) continue;
        best_time = t;
        best = std.mem.concat(core.arena, u8, &.{ "pts/", e.name }) catch core.oom();
    }
    return best;
}

// ── macOS ───────────────────────────────────────────────────────────────────

const Darwin = struct {
    const Record = extern struct {
        user: [256]u8,
        id: [4]u8,
        line: [32]u8,
        pid: i32,
        kind: i16,
        time: extern struct { sec: i64, usec: i32 },
        host: [256]u8,
        reserved: [16]u32,
    };
    extern "c" fn getutxent() ?*const Record;
    extern "c" fn setutxent() void;

    fn next() ?Entry {
        const r = getutxent() orelse return null;
        return .{
            // Its numbers, from utmpx.h, differ from those of Linux.
            .kind = switch (r.kind) {
                0 => .empty,
                1 => .run_level,
                2 => .boot,
                3 => .old_time,
                4 => .new_time,
                5 => .init,
                6 => .login,
                7 => .user,
                8 => .dead,
                else => .other,
            },
            .pid = r.pid,
            .line = field(&r.line),
            .id = field(&r.id),
            .user = field(&r.user),
            .host = field(&r.host),
            .time = r.time.sec,
        };
    }
};

// ── Any of them ─────────────────────────────────────────────────────────────

pub const Reader = union(enum) {
    file: File,
    sessions: Sessions,
    darwin,
    none,

    /// The records of a named file, or of those who are logged in now.
    pub fn open(path: ?[]const u8) sys.Error!Reader {
        if (path) |p| {
            const fd = try sys.open(p, .{ .nonblock = true, .noctty = true });
            errdefer sys.close(fd);
            const st = try sys.fstat(fd);
            if (st.isDir()) return error.EISDIR;
            // A device or a pipe has no end that could be relied on.
            if (!st.isReg()) {
                sys.close(fd);
                return .none;
            }
            return .{ .file = .{ .fd = fd, .size = st.size } };
        }
        if (!sys.is_linux) {
            Darwin.setutxent();
            return .darwin;
        }
        // Where systemd runs it knows best, as its sessions end with their processes.
        if (sys.stat("/run/systemd/system")) |_| {
            if (sys.Dir.open(sys.cwd, sessions_dir, .follow)) |d| return .{ .sessions = .{ .dir = d } } else |_| {}
        } else |_| {}
        for ([_][]const u8{ "/run/utmp", "/var/run/utmp" }) |p| {
            return Reader.open(p) catch continue;
        }
        return .none;
    }

    /// The next entry, whose texts hold until the call after.
    pub fn next(r: *Reader) sys.Error!?Entry {
        return switch (r.*) {
            .file => |*f| f.next(),
            .sessions => |*s| s.next(),
            .darwin => if (sys.is_linux) null else Darwin.next(),
            .none => null,
        };
    }

    /// Whether the source leaves out when the system started.
    pub fn lacksBoot(r: *const Reader) bool {
        return r.* == .sessions or r.* == .none;
    }

    pub fn close(r: *Reader) void {
        switch (r.*) {
            .file => |f| sys.close(f.fd),
            .sessions => |*s| s.dir.deinit(),
            else => {},
        }
        r.* = .none;
    }
};

/// How many people's sessions there are, as uptime counts them.
pub fn countUsers() usize {
    var r = Reader.open(null) catch return 0;
    defer r.close();
    var n: usize = 0;
    while (r.next() catch null) |e| n += @intFromBool(e.isPresent());
    return n;
}

// ── Showing ─────────────────────────────────────────────────────────────────

/// Text from a record with '?' for whatever could work on a terminal or break a line.
pub const Clean = struct {
    s: []const u8,

    pub fn format(x: Clean, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const valid = core.utf8 and std.unicode.utf8ValidateSlice(x.s);
        var i: usize = 0;
        while (i < x.s.len) : (i += 1) {
            const c = x.s[i];
            // C1 control characters are written C2 80 to C2 9F.
            const c1 = c == 0xc2 and i + 1 < x.s.len and x.s[i + 1] < 0xa0;
            if (c < 32 or c == 127 or (c > 127 and (!valid or c1))) {
                try w.writeByte('?');
                if (c1 and valid) i += 1;
            } else try w.writeByte(c);
        }
    }
};

pub fn clean(s: []const u8) Clean {
    return .{ .s = s };
}

/// "2026-12-23 18:01", or in the C locale "Dec 23 18:01".
pub fn timeText(b: *[32]u8, zone: core.time.Zone, sec: i64) []const u8 {
    // The years that a date can be worked out for.
    const t = zone.tm(.{ .sec = std.math.clamp(sec, -60000000000, 250000000000) });
    if (isoTimes()) return std.fmt.bufPrint(b, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(@max(t.year, 0))), t.month, t.day, t.hour, t.min }) catch b[0..0];
    return std.fmt.bufPrint(b, "{s} {d: >2} {d:0>2}:{d:0>2}", .{ core.time.month_names[t.month - 1][0..3], t.day, t.hour, t.min }) catch b[0..0];
}

/// Columns that `timeText` takes.
pub fn timeWidth() usize {
    return if (isoTimes()) 16 else 12;
}

fn isoTimes() bool {
    for ([_][]const u8{ "LC_ALL", "LC_TIME", "LANG" }) |k| {
        const v = core.getenv(k) orelse continue;
        if (v.len > 0) return !std.mem.eql(u8, v, "C") and !std.mem.eql(u8, v, "POSIX");
    }
    return false;
}

pub const Terminal = struct {
    /// Whether others may write to it, as mesg sets it; null if it is not there.
    writable: ?bool = null,
    /// When it was last read from.
    used: i64 = 0,
};

/// Look at the terminal of an entry. The name must lead to a device within /dev.
pub fn lookAt(e: *const Entry) Terminal {
    var name = e.terminal();
    if (std.mem.startsWith(u8, name, "/dev/")) name = name[5..];
    if (name.len == 0 or name[0] == '/') return .{};
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |p| if (std.mem.eql(u8, p, "..")) return .{};
    const st = sys.stat(core.join("/dev", name)) catch return .{};
    if (st.kind() != sys.S.IFCHR) return .{};
    return .{ .writable = st.mode & 0o020 != 0, .used = st.atime.sec };
}

// ── Tests ───────────────────────────────────────────────────────────────────

fn record(b: []u8, l: Layout, kind: i16, line: []const u8, user: []const u8, host: []const u8, time: i64) void {
    const e = builtin.cpu.arch.endian();
    @memset(b, 0);
    std.mem.writeInt(i16, b[0..2], kind, e);
    std.mem.writeInt(i32, b[4..8], 42, e);
    @memcpy(b[8..][0..line.len], line);
    @memcpy(b[44..][0..user.len], user);
    @memcpy(b[76..][0..host.len], host);
    if (l == .short) {
        std.mem.writeInt(u32, b[340..344], @truncate(@as(u64, @bitCast(time))), e);
        std.mem.writeInt(i32, b[344..348], 7, e);
    } else {
        std.mem.writeInt(i64, b[344..352], time, e);
        std.mem.writeInt(i64, b[352..360], 7, e);
    }
}

test "records of both layouts, with texts that fill their fields" {
    // Offsets as in glibc's utmp.h; the same file on x86_64 is read by GNU who in
    // audit/cases/zwho.t.
    const long_name: [32]u8 = @splat('u');
    const long_host: [256]u8 = @splat('h');
    for ([_]Layout{ .short, .long }) |l| {
        const size = @intFromEnum(l);
        var b: [800]u8 = undefined;
        record(b[0..size], l, 2, "~", "reboot", "6.1", 1700000000);
        record(b[size..][0..size], l, 7, "pts/0", &long_name, &long_host, 1700000300);
        try std.testing.expectEqual(l, layoutOf(b[0 .. 2 * size], 2 * size).?);
        const e = decode(b[size..][0..size], l);
        try std.testing.expectEqual(.user, e.kind);
        try std.testing.expectEqualStrings(&long_name, e.user);
        try std.testing.expectEqualStrings(&long_host, e.host);
        try std.testing.expectEqualStrings("pts/0", e.line);
        try std.testing.expectEqual(1700000300, e.time);
        try std.testing.expectEqual(42, e.pid);
    }
    // One record, and one with the start of another, whichever processor this is.
    for ([_]Layout{ .short, .long }) |l| {
        const size = @intFromEnum(l);
        var b: [800]u8 = undefined;
        record(b[0..size], l, 7, "pts/0", "root", "", 1700000000);
        try std.testing.expectEqual(l, layoutOf(b[0..size], size).?);
        record(b[size..][0..size], l, 7, "pts/1", "root", "", 1700000000);
        try std.testing.expectEqual(l, layoutOf(b[0 .. size + 390], size + 390).?);
    }
    const junk: [800]u8 = @splat('x');
    try std.testing.expectEqual(null, layoutOf(&junk, 800));
}

test "a session as systemd 257 writes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    const text = "# This is private data. Do not parse.\nUID=4294967000\nUSER=alice\nACTIVE=1\nSTATE=active\nREMOTE=1\n" ++
        "TYPE=tty\nCLASS=user\nREMOTE_HOST=192.0.2.7\nSERVICE=sshd\nLEADER=2189108\nAUDIT=680\nREALTIME=1798048329726923\n";
    const e = session(text).?;
    try std.testing.expectEqualStrings("alice", e.user);
    try std.testing.expectEqualStrings("sshd", e.line);
    try std.testing.expectEqualStrings("192.0.2.7", e.host);
    try std.testing.expectEqual(1798048329, e.time);
    try std.testing.expectEqual(2189108, e.pid);
    try std.testing.expectEqual(null, session("UID=1\nCLASS=manager\nUSER=x\n"));
    try std.testing.expectEqual(null, session("CLASS=user\n"));
    try std.testing.expectEqual(null, session(""));
}

test "who has left is not counted" {
    const me: i32 = @intCast(if (sys.is_linux) std.os.linux.getpid() else std.c.getpid());
    // Above every process number there is.
    const nobody = std.math.maxInt(i32);
    const cases = [_]struct { e: Entry, present: bool }{
        .{ .e = .{ .kind = .user, .user = "u", .pid = me }, .present = true },
        .{ .e = .{ .kind = .user, .user = "u", .pid = nobody }, .present = false },
        // Another's process, which may not be sent a signal.
        .{ .e = .{ .kind = .user, .user = "u", .pid = 1 }, .present = true },
        // No process is told.
        .{ .e = .{ .kind = .user, .user = "u" }, .present = true },
        .{ .e = .{ .kind = .user, .pid = me }, .present = false },
        .{ .e = .{ .kind = .dead, .user = "u", .pid = me }, .present = false },
    };
    for (cases) |c| try std.testing.expectEqual(c.present, c.e.isPresent());
}

test "what a record may not do" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a?[2J?b", try std.fmt.bufPrint(&b, "{f}", .{clean("a\x1b[2J\nb")}));
    for ([_][]const u8{ "../etc/passwd", "pts/../../etc/passwd", "/etc/passwd", "", "/dev/../etc/passwd" }) |l| {
        try std.testing.expectEqual(null, lookAt(&.{ .kind = .user, .line = l }).writable);
    }
    // Any bytes at all.
    var prng: std.Random.DefaultPrng = .init(384);
    var r: [400]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&r);
        _ = decode(&r, .short);
        _ = decode(&r, .long);
        var t: [32]u8 = undefined;
        _ = timeText(&t, .utc, prng.random().int(i64));
        _ = layoutOf(&r, 400);
    }
}
