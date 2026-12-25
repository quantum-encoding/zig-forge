//! One entry for everything that is run, before it is run, and for what is refused.
//!
//! It goes to a file of this program's own, which only root can write to, and nothing is run
//! unless it is there. The system's log is offered a copy. That log alone would not do: anybody
//! can write to it, make it drop entries by sending many, and write some that look like these.

const std = @import("std");
const os = @import("os.zig");
const files = @import("files.zig");

pub const folder = "/var/lib/zsudo";
pub const file = folder ++ "/log";
/// The longest entry.
pub const max_entry = 64 * 1024;
/// Old loggers cut an entry after 1024 bytes.
const part_size = 800;

pub const Level = enum(u8) { notice = 5, warning = 4 };

/// Bytes that could end an entry, start another or confuse a reader become \xNN.
pub fn escape(out: anytype, s: []const u8) void {
    for (s) |c| switch (c) {
        '\\', '"' => out.add(&.{ '\\', c }),
        ' '...'!', '#'...'[', ']'...'~' => out.add(&.{c}),
        else => {
            const d = "0123456789abcdef";
            out.add(&.{ '\\', 'x', d[c >> 4], d[c & 15] });
        },
    };
}

pub fn quote(out: anytype, s: []const u8) void {
    out.add("\"");
    escape(out, s);
    out.add("\"");
}

/// Text that grows up to `max` bytes, in memory from `gpa`. What does not fit is left out, and
/// then `full` is set.
pub const Text = struct {
    gpa: std.mem.Allocator,
    max: usize = std.math.maxInt(usize),
    list: std.ArrayListUnmanaged(u8) = .empty,
    full: bool = false,

    pub fn add(t: *Text, s: []const u8) void {
        if (t.full or s.len > t.max - t.list.items.len) {
            t.full = true;
            return;
        }
        t.list.appendSlice(t.gpa, s) catch {
            t.full = true;
        };
    }

    pub fn number(t: *Text, n: u64) void {
        var b: [20]u8 = undefined;
        t.add(std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    }
};

/// Cut `text` where no escape is split, and hand each piece to `each`.
fn pieces(text: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), []const u8, usize, usize) os.Failed!void) os.Failed!void {
    const total = count(text);
    var rest = text;
    var n: usize = 1;
    while (true) : (n += 1) {
        const k = cut(rest);
        try each(ctx, rest[0..k], n, total);
        rest = rest[k..];
        if (rest.len == 0) return;
    }
}

fn count(text: []const u8) usize {
    var rest = text;
    var n: usize = 1;
    while (rest.len > part_size) : (n += 1) rest = rest[cut(rest)..];
    return n;
}

fn cut(s: []const u8) usize {
    if (s.len <= part_size) return s.len;
    var k: usize = part_size;
    // An escape has at most four bytes and starts with a backslash that is not itself escaped.
    var i: usize = 0;
    while (i < k) {
        const n: usize = if (s[i] != '\\') 1 else if (i + 1 < s.len and s[i + 1] == 'x') 4 else 2;
        if (i + n > k) {
            k = i;
            break;
        }
        i += n;
    }
    return k;
}

pub const Kind = enum {
    /// A command that is about to run: it may use the space that is kept for these.
    ran,
    refused,
    note,
};

/// What is set aside on the disk for commands that run.
const reserve = 1 << 20;
/// A file that has grown to this is put away under another name.
const full_size = 8 << 20;

/// The process that the caller started. Entries of the others that belong to it carry its number.
var first: i32 = 0;

fn number() i32 {
    if (first == 0) first = std.os.linux.getpid();
    return first;
}

fn stamp(b: []u8, when: u64, comptime fmt: []const u8) []const u8 {
    const d = Date.of(when);
    return std.fmt.bufPrint(b, fmt, .{ d.year, d.month, d.day, d.hour, d.minute, d.second, number() }) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
}

/// Add an entry to this program's own log. When this succeeds the system has the entry; it is
/// not waited for until the disk has it too. Nothing here waits for another process: a caller
/// can stop this one at any point.
pub fn record(gpa: std.mem.Allocator, kind: Kind, text: []const u8) os.Failed!void {
    var real: files.Path = .{};
    const lib = files.walk("/var/lib", &real) catch return error.Failed;
    if (!lib.isDir()) return error.Failed;
    if (os.call(.mkdirat, .{ os.cwd, folder, 0o700 })) |_| {} else |e| if (os.last != .EXIST) return e;
    const d = try os.lstat(folder);
    if (!d.isDir() or !isPrivate(d)) return error.Failed;

    const when = try os.realTime();
    var fd = try openFile();
    defer os.close(fd);
    var s = try os.fstat(fd);
    if (s.size >= full_size and putAway(s, when)) {
        os.close(fd);
        fd = try openFile();
        s = try os.fstat(fd);
    }
    var b: [64]u8 = undefined;
    const head = stamp(&b, when, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z zsudo[{d}]: ");
    os.last = .NOMEM;
    const line = std.mem.concat(gpa, u8, &.{ head, text, "\n" }) catch return error.Failed;
    defer gpa.free(line);
    // Whoever is only refused may not eat into what is set aside.
    if (!setAside(fd, s.size, line.len) and kind != .ran) return error.Failed;
    // One call, at the end of the file wherever that is by then.
    if (try os.write(fd, line) != line.len) {
        _ = os.write(fd, "\n") catch {};
        os.last = .NOSPC;
        return error.Failed;
    }
}

fn isPrivate(s: os.Stat) bool {
    return s.uid == 0 and s.mode & 0o077 == 0;
}

fn openFile() os.Failed!os.fd_t {
    const fd = try os.openAt(os.cwd, file, os.O.WRONLY | os.O.CREAT | os.O.APPEND | os.O.NOFOLLOW | os.O.NONBLOCK | os.O.NOCTTY, 0o600);
    errdefer os.close(fd);
    const s = try os.fstat(fd);
    os.last = .PERM;
    if (!s.isFile() or !isPrivate(s)) return error.Failed;
    return fd;
}

/// Have disk space for this entry and the reserve after it. True also where a file system
/// cannot do that.
fn setAside(fd: os.fd_t, size: u64, entry: usize) bool {
    // FALLOC_FL_KEEP_SIZE
    if (os.call(.fallocate, .{ fd, 1, size, entry + reserve })) |_| return true else |_| return os.last == .OPNOTSUPP or os.last == .NOSYS;
}

/// The file that takes the place of a full one. There is only ever one, so that a caller who
/// ends this process over and over leaves no more than that behind.
const next = file ++ ".next";

/// Give the full file `old` another name and a new one its own, in one step, so that there is
/// always one. Nothing is ever removed or written over, also if several do this at once or are
/// stopped half-way: at worst the names change once more. False: go on with the old.
fn putAway(old: os.Stat, when: u64) bool {
    nameFull(when);
    const fd = os.openAt(os.cwd, next, os.O.WRONLY | os.O.CREAT | os.O.NOFOLLOW | os.O.NONBLOCK | os.O.NOCTTY, 0o600) catch return false;
    defer os.close(fd);
    const s = os.fstat(fd) catch return false;
    if (!s.isFile() or !isPrivate(s) or s.size != 0 or !setAside(fd, 0, 0)) return false;
    const now = os.lstat(file) catch return false;
    if (now.ino != old.ino) return false;
    // RENAME_EXCHANGE
    _ = os.call(.renameat2, .{ os.cwd, next, os.cwd, file, 2 }) catch return false;
    nameFull(when);
    trim(when);
    return true;
}

/// Give back what full files still have set aside. Only those that nobody has written to for an
/// hour: a process that is slow may still have one open.
fn trim(now: u64) void {
    const dir = os.openAt(os.cwd, folder, os.O.RDONLY | os.O.DIRECTORY | os.O.NOFOLLOW, 0) catch return;
    defer os.close(dir);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const n = os.call(.getdents64, .{ dir, &b, b.len }) catch return;
        if (n == 0) return;
        var at: usize = 0;
        while (at < n) {
            const len = std.mem.readInt(u16, b[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(b[at + 19 .. at + len], 0);
            at += len;
            if (!std.mem.startsWith(u8, name, "log.") or !std.ascii.isDigit(name[@min(4, name.len - 1)])) continue;
            var p: [folder.len + 260]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&p, folder ++ "/{s}", .{name}, 0) catch continue;
            const s = os.lstat(path) catch continue;
            if (!s.isFile() or s.blocks * 512 < s.size + reserve / 2 or s.mtime.sec < 0 or @as(u64, @intCast(s.mtime.sec)) + 3600 > now) continue;
            const fd = os.openAt(os.cwd, path, os.O.WRONLY | os.O.NOFOLLOW | os.O.NONBLOCK, 0) catch continue;
            defer os.close(fd);
            _ = os.call(.ftruncate, .{ fd, s.size }) catch {};
        }
    }
}

/// If the full file is waiting for its last name, give it that.
fn nameFull(when: u64) void {
    const s = os.lstat(next) catch return;
    if (s.size == 0) return;
    var b: [96]u8 = undefined;
    const name = stamp(b[0 .. b.len - 1], when, file ++ ".{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z.{d}");
    b[name.len] = 0;
    // RENAME_NOREPLACE
    _ = os.call(.renameat2, .{ os.cwd, next, os.cwd, b[0..name.len :0], 1 }) catch {};
}

/// More than this in all the files is worth a word.
pub const worth_saying = 100 << 20;

/// The bytes of all files in the folder; null if it cannot be read.
pub fn sizeOfAll() ?u64 {
    const dir = os.openAt(os.cwd, folder, os.O.RDONLY | os.O.DIRECTORY | os.O.NOFOLLOW, 0) catch return null;
    defer os.close(dir);
    var sum: u64 = 0;
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const n = os.call(.getdents64, .{ dir, &b, b.len }) catch return null;
        if (n == 0) return sum;
        var at: usize = 0;
        while (at < n) {
            const len = std.mem.readInt(u16, b[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(b[at + 19 .. at + len], 0);
            at += len;
            var p: [folder.len + 260]u8 = undefined;
            const s = os.lstat(std.fmt.bufPrintSentinel(&p, folder ++ "/{s}", .{name}, 0) catch continue) catch continue;
            if (s.isFile()) sum += s.size;
        }
    }
}

/// Offer an entry to the system's log, once and without waiting. False: it did not take all.
/// That it took it does not mean that it kept it.
pub fn copy(level: Level, text: []const u8) bool {
    var real: files.Path = .{};
    if (files.walk("/dev/log", &real)) |s| {
        if (!s.isSocket()) return false;
    } else |x| switch (x) {
        error.Missing => return true,
        // The socket itself is writable by all: that is how programs log.
        error.NotRoots => if (!(os.lstat(real.z()) catch return false).isSocket()) return false,
        else => return false,
    }
    const fd = connect(real.slice()) catch return false;
    defer os.close(fd);
    pieces(text, Copy{ .fd = fd, .level = level, .when = os.realTime() catch return false }, Copy.put) catch return false;
    return true;
}

const Copy = struct {
    fd: os.fd_t,
    level: Level,
    when: u64,

    fn put(c: Copy, text: []const u8, n: usize, total: usize) os.Failed!void {
        var b: [part_size + 200]u8 = undefined;
        const d = Date.of(c.when);
        // LOG_AUTHPRIV
        var w = (std.fmt.bufPrint(&b, "<{d}>{s} {d: >2} {d:0>2}:{d:0>2}:{d:0>2} zsudo[{d}]: ", .{ 10 << 3 | @as(u32, @intFromEnum(c.level)), months[d.month - 1], d.day, d.hour, d.minute, d.second, number() }) catch unreachable).len; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        if (total > 1) w += (std.fmt.bufPrint(b[w..], "(part {d} of {d}) ", .{ n, total }) catch unreachable).len; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        @memcpy(b[w..][0..text.len], text);
        w += text.len;
        // MSG_DONTWAIT | MSG_NOSIGNAL
        if (try os.call(.sendto, .{ c.fd, &b, w, 0x4040, 0, 0 }) != w) return error.Failed;
    }
};

fn connect(path: []const u8) os.Failed!os.fd_t {
    var a: extern struct { family: u16 = 1, path: [108]u8 = @splat(0) } = .{};
    if (path.len >= a.path.len) return error.Failed;
    @memcpy(a.path[0..path.len], path);
    // SOCK_DGRAM, not waiting, closed on exec.
    const fd: os.fd_t = @intCast(try os.call(.socket, .{ 1, 2 | os.O.CLOEXEC | os.O.NONBLOCK, 0 }));
    errdefer os.close(fd);
    _ = try os.call(.connect, .{ fd, &a, @as(u32, @sizeOf(@TypeOf(a))) });
    return fd;
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

const Date = struct {
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,

    fn of(t: u64) Date {
        const e = std.time.epoch.EpochSeconds{ .secs = t };
        const y = e.getEpochDay().calculateYearDay();
        const m = y.calculateMonthDay();
        const s = e.getDaySeconds();
        return .{ .year = y.year, .month = m.month.numeric(), .day = @as(u32, m.day_index) + 1, .hour = s.getHoursIntoDay(), .minute = s.getMinutesIntoHour(), .second = s.getSecondsIntoMinute() };
    }
};

test "escaping" {
    var t: Text = .{ .gpa = std.testing.allocator };
    defer t.list.deinit(t.gpa);
    quote(&t, "a b\n\x1b[2J\"\\\xc3\xa9\x7f\x00~");
    try std.testing.expectEqualStrings("\"a b\\x0a\\x1b[2J\\\"\\\\\\xc3\\xa9\\x7f\\x00~\"", t.list.items);
}

test "a long entry is cut between escapes, and nothing is lost" {
    const T = struct {
        text: std.ArrayListUnmanaged(u8) = .empty,
        n: usize = 0,
        fn put(x: *@This(), s: []const u8, n: usize, total: usize) os.Failed!void {
            x.n += 1;
            std.testing.expectEqual(x.n, n) catch return error.Failed;
            if (s.len > part_size or n > total) return error.Failed;
            // The first bytes are never the inside of an escape.
            if (n > 1 and s[0] != '\\' and s[0] != 'a') return error.Failed;
            x.text.appendSlice(std.testing.allocator, s) catch return error.Failed;
        }
    };
    for (0..8) |shift| {
        var t: Text = .{ .gpa = std.testing.allocator };
        defer t.list.deinit(t.gpa);
        for (0..shift) |_| t.add("a");
        for (0..700) |i| escape(&t, if (i % 3 == 0) "\\" else "\n");
        var got: T = .{};
        defer got.text.deinit(std.testing.allocator);
        try pieces(t.list.items, &got, T.put);
        try std.testing.expectEqualStrings(t.list.items, got.text.items);
        try std.testing.expectEqual(count(t.list.items), got.n);
    }
}

test "dates" {
    try std.testing.expectEqual(Date{ .year = 2026, .month = 12, .day = 23, .hour = 13, .minute = 5, .second = 9 }, Date.of(1798031109));
}
