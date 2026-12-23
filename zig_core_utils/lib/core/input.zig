//! Buffered reading of whole files, lines and other delimited records.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Reads records of any length from a descriptor. The buffer grows only for a
/// record longer than it.
pub const Lines = struct {
    fd: sys.fd_t,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    eof: bool = false,
    delim: u8 = '\n',
    /// Most to ask for at once; 1 leaves what follows a record unread.
    chunk: usize = std.math.maxInt(usize),

    pub fn init(fd: sys.fd_t, delim: u8) Lines {
        return .{ .fd = fd, .buf = core.alloc(u8, 65536), .delim = delim };
    }

    pub const Line = struct {
        text: []const u8,
        /// False only for a last record without a delimiter.
        ended: bool,
    };

    /// Start on another descriptor, keeping the buffer.
    pub fn reopen(l: *Lines, fd: sys.fd_t) void {
        l.fd = fd;
        l.start = 0;
        l.end = 0;
        l.eof = false;
    }

    /// Whether no record is left. Reads ahead, so earlier records become invalid.
    pub fn atEnd(l: *Lines) sys.Error!bool {
        if (l.start < l.end) return false;
        if (!l.eof) {
            l.start = 0;
            l.end = 0;
            const n = try sys.read(l.fd, l.buf[0..@min(l.chunk, l.buf.len)]);
            if (n == 0) l.eof = true;
            l.end = n;
        }
        return l.start == l.end;
    }

    /// The next record without its delimiter, valid until the following call.
    pub fn next(l: *Lines) sys.Error!?Line {
        var scanned: usize = 0;
        while (true) {
            const have = l.buf[l.start..l.end];
            if (std.mem.indexOfScalarPos(u8, have, scanned, l.delim)) |i| {
                l.start += i + 1;
                return .{ .text = have[0..i], .ended = true };
            }
            if (l.eof) {
                if (have.len == 0) return null;
                l.start = l.end;
                return .{ .text = have, .ended = false };
            }
            scanned = have.len;
            if (l.start > 0) {
                std.mem.copyForwards(u8, l.buf[0..have.len], have);
                l.start = 0;
                l.end = have.len;
            }
            if (l.end == l.buf.len) {
                const bigger = core.alloc(u8, l.buf.len * 2);
                @memcpy(bigger[0..l.end], l.buf[0..l.end]);
                l.buf = bigger;
            }
            const n = try sys.read(l.fd, l.buf[l.end..][0..@min(l.chunk, l.buf.len - l.end)]);
            if (n == 0) l.eof = true;
            l.end += n;
        }
    }
};

/// Everything from the current position to the end, in arena memory.
pub fn readAll(fd: sys.fd_t) sys.Error![]u8 {
    var cap: usize = 65536;
    if (sys.fstat(fd)) |st| {
        // One spare byte lets the end be seen without growing. /proc files say 0.
        if (st.isReg() and st.size > 0 and st.size < 1 << 40) cap = @as(usize, @intCast(st.size)) + 1;
    } else |_| {}
    var buf = core.alloc(u8, cap);
    var n: usize = 0;
    while (true) {
        if (n == buf.len) {
            const bigger = core.alloc(u8, buf.len * 2);
            @memcpy(bigger[0..n], buf);
            buf = bigger;
        }
        const r = try sys.read(fd, buf[n..]);
        if (r == 0) return buf[0..n];
        n += r;
    }
}

/// The contents of a file, in arena memory.
pub fn readFile(path: []const u8) sys.Error![]u8 {
    const fd = try sys.open(path, .{});
    defer sys.close(fd);
    return readAll(fd);
}

/// Read a small file into `buf`; longer contents are cut. For /proc and /sys.
pub fn readInto(dir: sys.fd_t, path: []const u8, buf: []u8) sys.Error![]u8 {
    const fd = try sys.openAt(dir, path, .{});
    defer sys.close(fd);
    return buf[0..try sys.readFull(fd, buf)];
}
