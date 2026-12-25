//! The thin layer over Linux and macOS: image files as storage, the system's randomness, and
//! memory that stays out of swap and core dumps where the OS allows it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const luks = @import("zig_luks");

pub const OpenError = error{
    /// Not a regular file. Block devices are refused on purpose: this tool is for images.
    NotAnImageFile,
    /// Another process has the image locked.
    Busy,
};

/// A regular file as `luks.Storage`, held under an advisory lock (`flock` on the file, the same
/// one cryptsetup takes on images) from open to close.
pub const FileStorage = struct {
    io: Io,
    file: Io.File,

    pub const Access = enum { read, write };

    pub fn open(io: Io, path: []const u8, access: Access) !FileStorage {
        // Looked at before opening, because opening a FIFO or a tape drive already does things;
        // and again after, because the name may point elsewhere by then.
        const before = try Io.Dir.cwd().statFile(io, path, .{});
        if (before.kind != .file) return error.NotAnImageFile;
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = if (access == .read) .read_only else .read_write });
        errdefer file.close(io);
        return adopt(io, file, access);
    }

    /// Create a new image; an existing file is an error. Only the owner can read it.
    pub fn create(io: Io, path: []const u8, length: u64) !FileStorage {
        const file = try Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        errdefer file.close(io);
        try file.setLength(io, length);
        return adopt(io, file, .write);
    }

    fn adopt(io: Io, file: Io.File, access: Access) !FileStorage {
        if ((try file.stat(io)).kind != .file) return error.NotAnImageFile;
        if (!try file.tryLock(io, if (access == .read) .shared else .exclusive)) return error.Busy;
        return .{ .io = io, .file = file };
    }

    pub fn close(f: *FileStorage) void {
        f.file.close(f.io);
        f.* = undefined;
    }

    pub fn storage(f: *FileStorage) luks.Storage {
        return .{ .ptr = f, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size } };
    }

    fn read(p: *anyopaque, offset: u64, buf: []u8) luks.Storage.Error!void {
        const f: *FileStorage = @ptrCast(@alignCast(p));
        const n = f.file.readPositionalAll(f.io, buf, offset) catch return error.InputOutput;
        if (n != buf.len) return error.EndOfStorage;
    }
    fn write(p: *anyopaque, offset: u64, bytes: []const u8) luks.Storage.Error!void {
        const f: *FileStorage = @ptrCast(@alignCast(p));
        // A write past the end would silently grow the image.
        const end = std.math.add(u64, offset, bytes.len) catch return error.EndOfStorage;
        if (end > try size(p)) return error.EndOfStorage;
        f.file.writePositionalAll(f.io, bytes, offset) catch return error.InputOutput;
    }
    fn sync(p: *anyopaque) luks.Storage.Error!void {
        const f: *FileStorage = @ptrCast(@alignCast(p));
        if (comptime builtin.os.tag.isDarwin()) {
            // fsync on macOS stops at the drive's cache; the order of header writes must not.
            if (std.c.fcntl(f.file.handle, std.c.F.FULLFSYNC, @as(c_int, 0)) == 0) return;
        }
        f.file.sync(f.io) catch return error.InputOutput;
    }
    fn size(p: *anyopaque) luks.Storage.Error!u64 {
        const f: *FileStorage = @ptrCast(@alignCast(p));
        return f.file.length(f.io) catch error.InputOutput;
    }
};

/// The operating system's random source; never the weaker process-local one.
pub const SystemEntropy = struct {
    io: Io,

    pub fn entropy(e: *SystemEntropy) luks.Entropy {
        return .{ .ptr = e, .fillFn = fill };
    }
    fn fill(p: *anyopaque, buf: []u8) luks.Entropy.Error!void {
        const e: *SystemEntropy = @ptrCast(@alignCast(p));
        e.io.randomSecure(buf) catch return error.EntropyUnavailable;
    }
};

/// Whole pages for secrets: locked into RAM and left out of core dumps when the OS agrees,
/// zeroed when released.
pub const SecretPages = struct {
    memory: []align(std.heap.page_size_min) u8,
    /// False when the OS refused (usually RLIMIT_MEMLOCK); the pages may then reach swap.
    locked: bool,

    pub fn init(len: usize) error{OutOfMemory}!SecretPages {
        const n = std.mem.alignForward(usize, @max(len, 1), std.heap.pageSize());
        const memory = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), n);
        @memset(memory, 0);
        const locked = if (std.process.lockMemory(memory, .{})) |_| true else |_| false;
        if (builtin.os.tag == .linux) posix.madvise(memory.ptr, memory.len, posix.MADV.DONTDUMP) catch {};
        return .{ .memory = memory, .locked = locked };
    }

    pub fn warn(s: *const SecretPages) void {
        if (!s.locked) std.debug.print("zluks: warning: cannot lock memory; keys may reach swap\n", .{});
    }

    pub fn deinit(s: *SecretPages) void {
        std.crypto.secureZero(u8, s.memory);
        if (s.locked) std.process.unlockMemory(s.memory) catch {};
        std.heap.page_allocator.free(s.memory);
        s.* = undefined;
    }
};

/// No core dumps from this process, and on Linux no reading it through ptrace or /proc by other
/// processes of the same user. Best effort.
pub fn hardenProcess() void {
    posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
    if (builtin.os.tag == .linux) _ = posix.prctl(.SET_DUMPABLE, .{@as(usize, 0)}) catch {};
}

pub const PromptError = error{ NotATerminal, Canceled, PassphraseTooLong, InputOutput };

/// Read one line from the terminal without echo into `buf`. Ctrl-C and end of input cancel, and
/// the terminal is put back in every case, which is why signals are off while typing.
pub fn prompt(io: Io, text: []const u8, buf: []u8) PromptError![]u8 {
    const tty = Io.File.stdin();
    const saved = posix.tcgetattr(tty.handle) catch return error.NotATerminal;
    var raw = saved;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;
    posix.tcsetattr(tty.handle, .FLUSH, raw) catch return error.NotATerminal;
    defer posix.tcsetattr(tty.handle, .FLUSH, saved) catch {};
    Io.File.stderr().writeStreamingAll(io, text) catch return error.InputOutput;
    defer Io.File.stderr().writeStreamingAll(io, "\n") catch {};
    var n: usize = 0;
    errdefer std.crypto.secureZero(u8, buf);
    while (true) {
        var c: [1]u8 = undefined;
        if ((posix.read(tty.handle, &c) catch return error.InputOutput) == 0) return error.Canceled;
        switch (c[0]) {
            '\r', '\n' => return buf[0..n],
            3, 4 => return error.Canceled,
            8, 127 => while (n > 0) { // one UTF-8 character
                n -= 1;
                if (buf[n] & 0xc0 != 0x80) break;
            },
            21 => n = 0, // Ctrl-U
            else => {
                if (n == buf.len) return error.PassphraseTooLong;
                buf[n] = c[0];
                n += 1;
            },
        }
    }
}
