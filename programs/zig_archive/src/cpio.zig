//! cpio in the "new ASCII" format, with (070702) and without (070701) check sums: what
//! Linux takes as an initramfs. After Documentation/driver-api/early-userspace/buffer-format.rst
//! of Linux.
//!
//! Files with several names stand in the archive once for every name, with the same `ino`,
//! `dev_major` and `dev_minor`. Only the last of them has the contents.

const std = @import("std");
const Allocator = std.mem.Allocator;

const header_len = 110;
const trailer = "TRAILER!!!";

pub const Kind = enum { file, symlink, char_device, block_device, dir, fifo, socket, other };

pub const Entry = struct {
    /// As the archive has it: it may be absolute or hold "..".
    name: []const u8,
    /// Type and permissions, as st_mode of Linux.
    mode: u32 = 0o100644,
    ino: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u32 = 1,
    /// Seconds since 1970.
    mtime: u32 = 0,
    size: u32 = 0,
    /// Of the file system that the file was on.
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    /// Of the device that the file is.
    major: u32 = 0,
    minor: u32 = 0,

    pub fn kind(e: *const Entry) Kind {
        return switch (e.mode & 0o170000) {
            0o100000 => .file,
            0o120000 => .symlink,
            0o020000 => .char_device,
            0o060000 => .block_device,
            0o040000 => .dir,
            0o010000 => .fifo,
            0o140000 => .socket,
            else => .other,
        };
    }
};

pub const Error = error{
    /// No header where one has to be, or one that makes no sense.
    BadHeader,
    /// The contents do not have the sum that 070702 gives.
    BadChecksum,
    /// Programs would disagree on what this is, such as a directory with contents.
    Ambiguous,
    /// A name longer than the options allow.
    LimitExceeded,
    /// The input ends before the archive does.
    Truncated,
    /// Something that the options do not allow follows the archive.
    TrailingData,
    /// The caller's reader failed.
    ReadFailed,
    OutOfMemory,
};

pub const Options = struct {
    max_name: u32 = 4096,
    /// What may follow the end mark.
    trailing: enum {
        /// Zeros only, which programs write to fill the last record.
        zeros,
        /// Anything. It is left unread.
        leave,
        /// Zeros and other archives, whose entries follow as in an initramfs.
        join,
    } = .zeros,
};

pub const Reader = struct {
    gpa: Allocator,
    in: *std.Io.Reader,
    options: Options,
    /// Bytes of the archive taken from `in`.
    at: u64 = 0,
    /// Which of several joined archives the present entry is in. An `ino` of one means
    /// nothing in the next.
    archive: u32 = 0,
    left: u32 = 0,
    padding: u32 = 0,
    name: []u8 = &.{},
    /// Whether this archive's entries have sums.
    summed: ?bool = null,
    /// What the present entry's bytes have to add up to.
    want: ?u32 = null,
    sum: u32 = 0,
    ended: bool = false,
    failure: ?Error = null,

    pub fn init(gpa: Allocator, in: *std.Io.Reader, options: Options) Reader {
        return .{ .gpa = gpa, .in = in, .options = options };
    }

    pub fn deinit(r: *Reader) void {
        r.gpa.free(r.name);
        r.* = undefined;
    }

    /// The next entry, or null after the end mark. Its name is valid until the next call.
    /// Contents that were not read are passed over; the sum of 070702 is checked all the same.
    pub fn next(r: *Reader) Error!?Entry {
        if (r.failure) |e| return e;
        if (r.ended) return null;
        return r.advance() catch |e| r.fail(e);
    }

    /// The next bytes of the entry's contents. 0 at their end, or if `buf` is empty. For a
    /// symbolic link they are what it leads to. With the last bytes the sum is checked.
    pub fn read(r: *Reader, buf: []u8) Error!usize {
        if (r.failure) |e| return e;
        const n: usize = @min(buf.len, r.left);
        if (n == 0) return 0;
        r.take(buf[0..n]) catch |e| return r.fail(e);
        r.left -= @intCast(n);
        if (r.want) |want| {
            for (buf[0..n]) |c| r.sum +%= c;
            if (r.left == 0 and r.sum != want) return r.fail(error.BadChecksum);
        }
        return n;
    }

    /// Give the rest of the entry's contents to `out`.
    pub fn stream(r: *Reader, out: *std.Io.Writer) (Error || error{WriteFailed})!void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try r.read(&buf);
            if (n == 0) return;
            try out.writeAll(buf[0..n]);
        }
    }

    fn fail(r: *Reader, e: Error) Error {
        r.failure = e;
        return e;
    }

    fn take(r: *Reader, buf: []u8) Error!void {
        r.in.readSliceAll(buf) catch |e| return switch (e) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => error.ReadFailed,
        };
        r.at += buf.len;
    }

    fn skip(r: *Reader, n: u32) Error!void {
        r.in.discardAll64(n) catch |e| return switch (e) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => error.ReadFailed,
        };
        r.at += n;
    }

    /// Up to the next multiple of 4, counted from the start.
    fn alignment(r: *const Reader) u32 {
        return @intCast((4 - r.at % 4) % 4);
    }

    fn advance(r: *Reader) Error!?Entry {
        if (r.want != null) {
            var buf: [4096]u8 = undefined;
            while (try r.read(&buf) > 0) {}
        }
        try r.skip(r.left);
        r.left = 0;
        try r.skip(r.padding);
        r.padding = 0;

        var h: [header_len]u8 = undefined;
        try r.take(&h);
        while (true) {
            const e = try r.entry(&h);
            if (!std.mem.eql(u8, e.name, trailer)) return e;
            if (e.size != 0) return error.Ambiguous;
            // Linux and other programs do not agree on whether this belongs to the mark.
            if (!try r.another(&h)) {
                r.ended = true;
                return null;
            }
            r.archive +%= 1;
            r.summed = null;
        }
    }

    /// Whether another archive follows the end mark. Its first header is then in `h`.
    fn another(r: *Reader, h: *[header_len]u8) Error!bool {
        if (r.options.trailing == .leave) return false;
        while (true) {
            const c = r.in.takeByte() catch |e| return switch (e) {
                error.EndOfStream => false,
                error.ReadFailed => error.ReadFailed,
            };
            r.at += 1;
            if (c == 0) continue;
            if (r.options.trailing != .join or r.at % 4 != 1) return error.TrailingData;
            h[0] = c;
            try r.take(h[1..]);
            return true;
        }
    }

    fn entry(r: *Reader, h: *const [header_len]u8) Error!Entry {
        const summed = std.mem.eql(u8, h[0..6], "070702");
        if (!summed and !std.mem.eql(u8, h[0..6], "070701")) return error.BadHeader;
        // GNU cpio goes by the first header, and passes over entries of the other kind.
        if (summed != (r.summed orelse summed)) return error.Ambiguous;
        r.summed = summed;
        var f: [13]u32 = undefined;
        for (&f, 0..) |*v, i| v.* = hex(h[6 + i * 8 ..][0..8]) orelse return error.BadHeader;
        const name_len = f[11];
        if (name_len < 2) return error.BadHeader;
        if (name_len - 1 > r.options.max_name) return error.LimitExceeded;
        if (r.name.len < name_len) {
            r.gpa.free(r.name);
            r.name = &.{};
            r.name = try r.gpa.alloc(u8, @max(name_len, 256));
        }
        const name = r.name[0..name_len];
        try r.take(name);
        // With a NUL inside, programs that count and programs that look for it differ.
        if (std.mem.indexOfScalar(u8, name, 0) != name_len - 1) return error.BadHeader;
        try r.skip(r.alignment());
        const e: Entry = .{
            .name = name[0 .. name_len - 1],
            .ino = f[0],
            .mode = f[1],
            .uid = f[2],
            .gid = f[3],
            .nlink = f[4],
            .mtime = f[5],
            .size = f[6],
            .dev_major = f[7],
            .dev_minor = f[8],
            .major = f[9],
            .minor = f[10],
        };
        switch (e.kind()) {
            .file, .symlink => {},
            else => if (e.size != 0) return error.Ambiguous,
        }
        r.left = e.size;
        r.padding = (4 - e.size % 4) % 4;
        r.sum = 0;
        // For all but these GNU cpio writes 0, and it does so for names without contents.
        r.want = if (summed and e.kind() == .file and e.size > 0) f[12] else null;
        return e;
    }
};

fn hex(s: *const [8]u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| v = v << 4 | (std.fmt.charToDigit(c, 16) catch return null);
    return v;
}

pub const WriteError = error{
    /// An entry that the format cannot hold.
    BadEntry,
    /// More or less data than `size` announced.
    WrongSize,
    /// The caller's writer failed.
    WriteFailed,
};

pub const WriteOptions = struct {
    /// The archive's length becomes a multiple of this, itself a multiple of 4.
    record: u32 = 512,
};

/// Writes 070701.
pub const Writer = struct {
    out: *std.Io.Writer,
    options: WriteOptions,
    /// Bytes written so far.
    at: u64 = 0,
    left: u32 = 0,

    pub fn init(out: *std.Io.Writer, options: WriteOptions) Writer {
        std.debug.assert(options.record > 0 and options.record % 4 == 0);
        return .{ .out = out, .options = options };
    }

    /// Write an entry's header. `e.size` bytes have to follow through `write`. The caller
    /// chooses `ino`; readers take files with `nlink` over 1 and the same one for the same.
    pub fn begin(w: *Writer, e: Entry) WriteError!void {
        if (w.left != 0) return error.WrongSize;
        if (std.mem.eql(u8, e.name, trailer)) return error.BadEntry;
        switch (e.kind()) {
            .file => {},
            .symlink => if (e.size == 0) return error.BadEntry,
            .other => return error.BadEntry,
            else => if (e.size != 0) return error.BadEntry,
        }
        try w.header(e);
        w.left = e.size;
    }

    /// Some of the present entry's contents.
    pub fn write(w: *Writer, bytes: []const u8) WriteError!void {
        if (bytes.len > w.left) return error.WrongSize;
        try w.raw(bytes);
        w.left -= @intCast(bytes.len);
    }

    /// An entry whose contents are all there. `e.size` is set from them.
    pub fn add(w: *Writer, e: Entry, contents: []const u8) WriteError!void {
        var x = e;
        x.size = std.math.cast(u32, contents.len) orelse return error.BadEntry;
        try w.begin(x);
        try w.write(contents);
    }

    /// The end mark. The caller's writer is not flushed.
    pub fn finish(w: *Writer) WriteError!void {
        if (w.left != 0) return error.WrongSize;
        try w.header(.{ .name = trailer, .mode = 0 });
        const n: u64 = w.options.record;
        try w.zeros((n - w.at % n) % n);
    }

    fn header(w: *Writer, e: Entry) WriteError!void {
        if (e.name.len == 0 or e.name.len >= std.math.maxInt(u32) or std.mem.indexOfScalar(u8, e.name, 0) != null) return error.BadEntry;
        try w.zeros((4 - w.at % 4) % 4);
        try w.raw("070701");
        for ([13]u32{
            e.ino,       e.mode,      e.uid,   e.gid,   e.nlink,                  e.mtime, e.size,
            e.dev_major, e.dev_minor, e.major, e.minor, @intCast(e.name.len + 1), 0,
        }) |v| {
            var b: [8]u8 = undefined;
            _ = std.fmt.bufPrint(&b, "{X:0>8}", .{v}) catch return error.BadEntry;
            try w.raw(&b);
        }
        try w.raw(e.name);
        try w.zeros(1);
        try w.zeros((4 - w.at % 4) % 4);
    }

    fn raw(w: *Writer, bytes: []const u8) WriteError!void {
        try w.out.writeAll(bytes);
        w.at += bytes.len;
    }

    fn zeros(w: *Writer, n: u64) WriteError!void {
        try w.out.splatByteAll(0, @intCast(n));
        w.at += n;
    }
};
