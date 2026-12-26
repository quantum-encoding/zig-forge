//! What Zigix's kernel says about the maps of a filesystem: /proc/fs/ext4/DEVICE/maps holds one word.
//! `checked` means that, as of now, nothing a file has is free to the maps or another file's.
//! Everything else means no: another word, no such file (every other system), one that cannot be read, or
//! one that does not come from the kernel.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// PROC_SUPER_MAGIC of linux/magic.h; Zigix has the same.
const proc_magic = 0x9fa0;

pub const Maps = struct {
    /// What folders are relative to.
    root: std.posix.fd_t,
    proc: [*:0]const u8 = "/proc",
    magic: u64 = proc_magic,
    /// The filesystem of the first question. The answer for any other is no: nothing is mounted
    /// inside what zpkg made.
    device: ?Device = null,

    const Device = struct { major: u32, minor: u32 };

    pub fn ask(ctx: *anyopaque, folder: []const u8) bool {
        if (builtin.os.tag != .linux) return false;
        const m: *Maps = @ptrCast(@alignCast(ctx));
        return m.checked(folder) catch false;
    }

    /// Whether the kernel has nothing for this disk, as on every system but Zigix. A folder without the word is not that.
    pub fn silent(ctx: *anyopaque, folder: []const u8) bool {
        if (builtin.os.tag != .linux) return true;
        const m: *Maps = @ptrCast(@alignCast(ctx));
        _ = m.checked(folder) catch |e| return e == error.NoWord;
        return false;
    }

    /// The kernel's name for a device in /proc/fs/ext4.
    fn nameOf(buf: []u8, d: Device) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{d}:{d}", .{ d.major, d.minor }, 0);
    }

    fn checked(m: *Maps, folder: []const u8) !bool {
        var path_buf: [4096]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{folder}, 0);
        const at = try look(m.root, path);
        const device: Device = .{ .major = at.dev_major, .minor = at.dev_minor };
        if (m.device) |d| {
            if (!std.meta.eql(d, device)) return false;
        } else m.device = device;

        var name_buf: [32]u8 = undefined;
        const name = try nameOf(&name_buf, device);
        // One step at a time, so that no link is followed on the way either.
        var fd = try open(linux.AT.FDCWD, m.proc, true);
        defer _ = linux.close(fd);
        // An empty folder, where procfs is not mounted, says nothing about the kernel.
        if (try kindOf(fd) != m.magic) return error.NotThere;
        for ([_][*:0]const u8{ "fs", "ext4", name, "maps" }, 0..) |part, i| {
            const next = open(fd, part, i != 3) catch |e| return if (e == error.NoName and i != 3) error.NoWord else e;
            _ = linux.close(fd);
            fd = next;
        }
        const st = try look(fd, "");
        if (st.mode & linux.S.IFMT != linux.S.IFREG) return false;
        if (st.dev_major == device.major and st.dev_minor == device.minor) return false;
        if (try kindOf(fd) != m.magic) return false;

        var word: [32]u8 = undefined;
        var n: usize = 0;
        while (n < word.len) {
            const got = linux.read(fd, word[n..].ptr, word.len - n);
            if (linux.errno(got) != .SUCCESS) return false;
            if (got == 0) break;
            n += got;
        }
        return std.mem.eql(u8, word[0..n], "checked\n") or std.mem.eql(u8, word[0..n], "checked");
    }

    fn open(dir: linux.fd_t, name: [*:0]const u8, is_dir: bool) !linux.fd_t {
        // A pipe in its place is not waited for.
        const r = linux.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .DIRECTORY = is_dir, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0);
        return switch (linux.errno(r)) {
            .SUCCESS => @intCast(r),
            .NOENT => error.NoName,
            else => error.NotThere,
        };
    }

    fn look(dir: linux.fd_t, path: [*:0]const u8) !linux.Statx {
        var st: linux.Statx = undefined;
        const r = linux.statx(dir, path, linux.AT.EMPTY_PATH | linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
        return if (linux.errno(r) == .SUCCESS) st else error.NotThere;
    }

    /// The first word of struct statfs: which kind of filesystem.
    fn kindOf(fd: linux.fd_t) !u64 {
        var b: [32]u64 = @splat(0);
        const r = linux.syscall2(.fstatfs, @as(usize, @intCast(fd)), @intFromPtr(&b));
        return if (linux.errno(r) == .SUCCESS) b[0] else error.NotThere;
    }
};

const testing = std.testing;

/// /proc stands for the filesystem that is asked about, and a tree below /tmp for /proc.
const Planted = struct {
    dir_buf: [64]u8 = undefined,
    dir: [:0]const u8 = "",
    names: [32]u8 = undefined,
    device: [:0]const u8 = "",
    root: linux.fd_t = -1,
    maps: Maps = undefined,

    fn start(p: *Planted) !void {
        p.dir = try std.fmt.bufPrintSentinel(&p.dir_buf, "/tmp/zpkg-sound-{d}", .{linux.getpid()}, 0);
        p.root = try Maps.open(linux.AT.FDCWD, "/", true);
        const st = try Maps.look(p.root, "proc");
        p.device = try Maps.nameOf(&p.names, .{ .major = st.dev_major, .minor = st.dev_minor });
        try p.folder("");
        try p.folder("/fs");
        try p.folder("/fs/ext4");
        try p.folder("/fs/ext4/DEV");
        const fd = try Maps.open(linux.AT.FDCWD, p.dir, true);
        defer _ = linux.close(fd);
        p.maps = .{ .root = p.root, .proc = p.dir, .magic = try Maps.kindOf(fd) };
    }
    fn at(p: *Planted, buf: *[160]u8, below: []const u8) ![:0]const u8 {
        const cut = std.mem.indexOf(u8, below, "DEV") orelse return std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ p.dir, below }, 0);
        return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}{s}", .{ p.dir, below[0..cut], p.device, below[cut + 3 ..] }, 0);
    }
    fn folder(p: *Planted, below: []const u8) !void {
        var buf: [160]u8 = undefined;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(try p.at(&buf, below), 0o700)));
    }
    fn move(p: *Planted, from: []const u8, to: []const u8) !void {
        var a: [160]u8 = undefined;
        var b: [160]u8 = undefined;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.rename(try p.at(&a, from), try p.at(&b, to))));
    }
    fn link(p: *Planted, to: [*:0]const u8, below: []const u8) !void {
        var buf: [160]u8 = undefined;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.symlink(to, try p.at(&buf, below))));
    }
    fn drop(p: *Planted, below: []const u8) void {
        var buf: [160]u8 = undefined;
        const path = p.at(&buf, below) catch return;
        if (linux.errno(linux.unlink(path)) != .SUCCESS) _ = linux.rmdir(path);
    }
    fn say(p: *Planted, word: []const u8) !void {
        p.drop("/fs/ext4/DEV/maps");
        var buf: [160]u8 = undefined;
        const fd = linux.open(try p.at(&buf, "/fs/ext4/DEV/maps"), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        try testing.expectEqual(.SUCCESS, linux.errno(fd));
        defer _ = linux.close(@intCast(fd));
        try testing.expectEqual(word.len, linux.write(@intCast(fd), word.ptr, word.len));
    }
    fn end(p: *Planted) void {
        for ([_][]const u8{ "/fs/ext4/DEV/maps", "/fs/ext4/DEV", "/fs/ext4", "/fs", "" }) |d| p.drop(d);
        _ = linux.close(p.root);
    }
};

test "the maps' word: one means yes, and it is read again each time" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p: Planted = .{};
    try p.start();
    defer p.end();
    try testing.expect(!Maps.ask(&p.maps, "proc"));
    for ([_][]const u8{ "checked\n", "checked" }) |yes| {
        try p.say(yes);
        try testing.expect(Maps.ask(&p.maps, "proc"));
        for ([_][]const u8{ "unchecked\n", "damaged\n", "", "\n", "checke", "checked\n\n", "checked damaged\n", "Checked\n", " checked\n", "checked\nand forty more characters, which is too many" }) |no| {
            try p.say(no);
            try testing.expect(!Maps.ask(&p.maps, "proc"));
        }
    }
}

test "the maps' word counts only from the kernel, and for one filesystem" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p: Planted = .{};
    try p.start();
    defer p.end();
    try p.say("checked\n");
    try testing.expect(Maps.ask(&p.maps, "proc"));
    // Somebody's file, on an ordinary filesystem.
    var planted = p.maps;
    planted.magic = proc_magic;
    try testing.expect(!Maps.ask(&planted, "proc"));
    // Another filesystem than the first time, though the kernel vouches for it too.
    var sys: Planted = p;
    const its = try Maps.look(p.root, "sys");
    sys.device = try Maps.nameOf(&sys.names, .{ .major = its.dev_major, .minor = its.dev_minor });
    try sys.folder("/fs/ext4/DEV");
    try sys.say("checked\n");
    var fresh = p.maps;
    fresh.device = null;
    const alone = Maps.ask(&fresh, "sys");
    const second = Maps.ask(&p.maps, "sys");
    sys.drop("/fs/ext4/DEV/maps");
    sys.drop("/fs/ext4/DEV");
    try testing.expect(alone);
    try testing.expect(!second);
    try testing.expect(!Maps.ask(&p.maps, "there/is/none"));
    try testing.expect(Maps.ask(&p.maps, "proc"));
    // The file is on the filesystem that it speaks of.
    var other: Planted = p;
    const st = try Maps.look(linux.AT.FDCWD, p.dir);
    other.device = try Maps.nameOf(&other.names, .{ .major = st.dev_major, .minor = st.dev_minor });
    try p.move("/fs/ext4/DEV", "/kept");
    try p.folder("/fs/ext4/DEV");
    p.drop("/fs/ext4/DEV");
    try other.folder("/fs/ext4/DEV");
    try other.say("checked\n");
    var own = p.maps;
    own.device = null;
    try testing.expect(!Maps.ask(&own, p.dir[1..]));
    other.drop("/fs/ext4/DEV/maps");
    other.drop("/fs/ext4/DEV");
    try p.move("/kept", "/fs/ext4/DEV");
    try testing.expect(Maps.ask(&p.maps, "proc"));
}

test "the maps' word is not found through links, nor in what is no file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p: Planted = .{};
    try p.start();
    defer p.end();
    try p.say("checked\n");
    for ([_][]const u8{ "/fs/ext4/DEV/maps", "/fs/ext4/DEV", "/fs/ext4", "/fs" }) |part| {
        try p.move(part, "/kept");
        var up: [16]u8 = undefined;
        const depth = std.mem.count(u8, part, "/") - 1;
        for (0..depth) |i| @memcpy(up[i * 3 ..][0..3], "../");
        @memcpy(up[depth * 3 ..][0..5], "kept\x00");
        try p.link(@ptrCast(&up), part);
        try testing.expect(!Maps.ask(&p.maps, "proc"));
        p.drop(part);
        try p.move("/kept", part);
        try testing.expect(Maps.ask(&p.maps, "proc"));
    }
    p.drop("/fs/ext4/DEV/maps");
    // A kernel that has the folder and says nothing in it is not one that never says anything.
    try testing.expect(!Maps.silent(&p.maps, "proc"));
    try p.move("/fs/ext4", "/kept");
    try testing.expect(Maps.silent(&p.maps, "proc"));
    try p.move("/kept", "/fs/ext4");
    try p.folder("/fs/ext4/DEV/maps");
    try testing.expect(!Maps.silent(&p.maps, "proc"));
    try testing.expect(!Maps.ask(&p.maps, "proc"));
    p.drop("/fs/ext4/DEV/maps");
    var buf: [160]u8 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknod(try p.at(&buf, "/fs/ext4/DEV/maps"), linux.S.IFIFO | 0o600, 0)));
    try testing.expect(!Maps.ask(&p.maps, "proc"));
    // Not even one that says the word, and then ends as a file does.
    const path = try p.at(&buf, "/fs/ext4/DEV/maps");
    const reader = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(reader));
    defer _ = linux.close(@intCast(reader));
    const writer = linux.open(path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(writer));
    try testing.expectEqual(8, linux.write(@intCast(writer), "checked\n", 8));
    _ = linux.close(@intCast(writer));
    try testing.expect(!Maps.ask(&p.maps, "proc"));
}

test "this kernel, which has no such file, says no" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const root = try Maps.open(linux.AT.FDCWD, "/", true);
    defer _ = linux.close(root);
    for ([_][]const u8{ "", "tmp", "usr", "proc" }) |f| {
        var m: Maps = .{ .root = root };
        try testing.expect(!Maps.ask(&m, f));
        try testing.expect(Maps.silent(&m, f));
    }
}
