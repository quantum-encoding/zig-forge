//! Where a body is written: standard output, a device or pipe, or a file. A file gets
//! its name only when the whole transfer has succeeded; until then what was there stays.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const Error = error{ Link, Directory, Binary, Neighbour } || sys.Error;

pub const Sink = struct {
    /// Without a buffer when someone may be watching the bytes arrive.
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    fd: sys.fd_t = -1,
    /// The name to give the file, and the one it has until then.
    path: []const u8 = "",
    temp: ?[]const u8 = null,
    /// The file that is to be replaced.
    old: ?sys.Stat = null,
    /// Refuse binary data, which can upset a terminal.
    text_only: bool = false,
    written: u64 = 0,
    err: ?Error = null,

    var buffer: [128 << 10]u8 = undefined;

    pub fn stdout(asked: bool) Sink {
        return .{ .fd = 1, .text_only = !asked and sys.isatty(1) };
    }

    pub fn file(path: []const u8) Error!Sink {
        // These names are links to whatever the stream is, a file too.
        if (std.mem.eql(u8, path, "/dev/stdout")) return .{ .fd = 1 };
        if (std.mem.eql(u8, path, "/dev/stderr")) return .{ .fd = 2 };
        var s: Sink = .{ .path = path };
        s.old = sys.lstat(path) catch |e| if (e == error.ENOENT) null else return e;
        if (s.old) |st| if (!st.isReg()) {
            const to = if (st.isLink()) sys.stat(path) catch |e| return if (e == error.ENOENT) error.Link else e else st;
            if (to.isDir()) return error.Directory;
            // Whoever can put a link here would choose the file that is overwritten.
            if (to.isReg()) return error.Link;
            s.old = null;
            s.fd = try sys.open(path, .{ .mode = .w, .noctty = true });
            return s;
        };
        try checkNeighbour(path);
        var r: [12]u8 = undefined;
        try core.fs.randomName(&r);
        const temp = std.mem.concat(core.arena, u8, &.{ path[0 .. path.len - base(path).len], ".z", &r }) catch core.oom();
        s.fd = try sys.open(temp, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = if (s.old == null) 0o666 else 0o600 });
        s.temp = temp;
        temporary = temp;
        s.writer.buffer = &buffer;
        return s;
    }

    /// Give a complete file its name.
    pub fn finish(s: *Sink) error{Failed}!void {
        s.writer.flush() catch return error.Failed;
        const temp = s.temp orelse return;
        s.place(temp) catch |e| {
            s.err = e;
            return error.Failed;
        };
        s.temp = null;
        temporary = null;
    }

    fn place(s: *Sink, temp: []const u8) Error!void {
        if (s.old) |st| {
            var perm = st.perm() & 0o777;
            sys.fchown(s.fd, sys.keep, st.gid) catch {
                // Rights meant for that group must not go to another.
                perm &= ~@as(u32, 0o070);
            };
            sys.fchown(s.fd, st.uid, sys.keep) catch {};
            try sys.fchmod(s.fd, perm);
            // The old contents go for good, so the new ones have to be on the disk.
            try sys.flushDrive(s.fd);
        }
        const fd = s.fd;
        s.fd = -1;
        try sys.closeChecked(fd);
        try checkNeighbour(s.path);
        try sys.renameAt(sys.cwd, temp, sys.cwd, s.path, .replace);
    }

    /// On FAT and exFAT macOS would overwrite "._f" along with f.
    fn checkNeighbour(path: []const u8) Error!void {
        if (try core.moved.besideOther(sys.cwd, path)) |other| if (!core.moved.isLeftOver(other)) return error.Neighbour;
    }

    /// Drop what `finish` has not made permanent.
    pub fn close(s: *Sink) void {
        if (s.temp) |t| sys.unlinkAt(sys.cwd, t) catch {};
        temporary = null;
        if (s.fd > 2) sys.close(s.fd);
        s.* = .{};
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const s: *Sink = @alignCast(@fieldParentPtr("writer", w));
        try s.send(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try s.send(d);
            n += d.len;
        }
        for (0..splat) |_| try s.send(data[data.len - 1]);
        return n + splat * data[data.len - 1].len;
    }

    fn send(s: *Sink, d: []const u8) std.Io.Writer.Error!void {
        if (d.len == 0) return;
        if (s.text_only and std.mem.indexOfScalar(u8, d, 0) != null) {
            s.err = error.Binary;
            return error.WriteFailed;
        }
        sys.writeAll(s.fd, d) catch |e| {
            s.err = e;
            return error.WriteFailed;
        };
        s.written += d.len;
    }

    pub fn reason(s: *const Sink) []const u8 {
        return message(s.err orelse error.EIO);
    }
};

pub fn message(e: Error) []const u8 {
    return switch (e) {
        error.Link => "it is a symbolic link, which zcurl does not write through",
        error.Neighbour => "macOS would overwrite the file beside it whose name starts with ._",
        error.Directory => "Is a directory",
        error.Binary => "binary output can upset a terminal; use -o FILE, or -o - to have it anyway",
        else => core.errno.message(e),
    };
}

fn base(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
}

/// The unfinished file, which a signal that ends the program has to remove.
var temporary: ?[]const u8 = null;

fn onSignal(n: c_int) callconv(.c) void {
    if (temporary) |t| sys.unlinkAt(sys.cwd, t) catch {};
    // The default action again, so that whoever waits learns of the signal.
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

pub fn catchSignals() void {
    inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
}
