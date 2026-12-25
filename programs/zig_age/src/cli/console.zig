//! What the tools share: messages, options in the style of Go's flag package, which age uses,
//! the terminal, and files.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const Console = struct {
    io: Io,
    /// Before every message.
    name: []const u8,

    pub fn say(c: *const Console, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        // The other kind of writer starts at the beginning of a file, over what is there.
        var w = Io.File.stderr().writerStreaming(c.io, &buf);
        w.interface.print(fmt ++ "\n", args) catch return;
        w.interface.flush() catch return;
    }

    pub fn warning(c: *const Console, comptime fmt: []const u8, args: anytype) void {
        c.say("{s}: warning: " ++ fmt, .{c.name} ++ args);
    }

    pub fn hint(c: *const Console, comptime fmt: []const u8, args: anytype) void {
        c.say("{s}: hint: " ++ fmt, .{c.name} ++ args);
    }

    pub fn fail(c: *const Console, comptime fmt: []const u8, args: anytype) error{Reported} {
        c.say("{s}: error: " ++ fmt, .{c.name} ++ args);
        return error.Reported;
    }

    pub fn failHint(c: *const Console, comptime fmt: []const u8, args: anytype, hints: []const []const u8) error{Reported} {
        c.say("{s}: error: " ++ fmt, .{c.name} ++ args);
        for (hints) |h| c.hint("{s}", .{h});
        return error.Reported;
    }
};

/// Text of others in messages: in quotes, and without anything a terminal would act on.
pub const Quoted = struct {
    text: []const u8,

    pub fn format(q: Quoted, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeByte('"');
        var rest = q.text;
        while (rest.len > 0) {
            const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
            const c = rest[0..@min(n, rest.len)];
            rest = rest[c.len..];
            if (c.len == 1) {
                switch (c[0]) {
                    '"', '\\' => try w.print("\\{c}", .{c[0]}),
                    ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(c[0]),
                    '\n' => try w.writeAll("\\n"),
                    '\t' => try w.writeAll("\\t"),
                    else => try w.print("\\x{x:0>2}", .{c[0]}),
                }
            } else if (std.unicode.utf8Decode(c) catch null) |point| {
                // The control characters after ASCII, and those that change the direction.
                const unseen = point < 0xa0 or (point >= 0x200b and point <= 0x200f) or (point >= 0x2028 and point <= 0x202e) or (point >= 0x2060 and point <= 0x206f) or point == 0xfeff;
                if (unseen) try w.print("\\u{x:0>4}", .{point}) else try w.writeAll(c);
            } else for (c) |b| try w.print("\\x{x:0>2}", .{b});
        }
        try w.writeByte('"');
    }
};

pub fn quoted(text: []const u8) Quoted {
    return .{ .text = text };
}

/// The next of the arguments, as an option or not.
pub const Options = struct {
    args: []const [:0]const u8,
    at: usize = 1,
    console: *const Console,

    pub const Item = struct {
        name: []const u8,
        inline_value: ?[]const u8,
    };

    /// Null at the first argument that is no option, and after "--".
    pub fn next(o: *Options) error{Usage}!?Item {
        if (o.at == o.args.len) return null;
        const arg = o.args[o.at];
        if (arg.len < 2 or arg[0] != '-') return null;
        o.at += 1;
        const name = arg[if (arg[1] == '-') 2 else 1..];
        if (name.len == 0) return null;
        if (name[0] == '-' or name[0] == '=') {
            o.console.say("bad flag syntax: {f}", .{quoted(arg)});
            return error.Usage;
        }
        const eq = std.mem.indexOfScalar(u8, name, '=') orelse return .{ .name = name, .inline_value = null };
        return .{ .name = name[0..eq], .inline_value = name[eq + 1 ..] };
    }

    pub fn value(o: *Options, item: Item) error{Usage}![]const u8 {
        if (item.inline_value) |v| return v;
        if (o.at == o.args.len) {
            o.console.say("flag needs an argument: -{s}", .{item.name});
            return error.Usage;
        }
        o.at += 1;
        return o.args[o.at - 1];
    }

    pub fn boolean(o: *Options, item: Item) error{Usage}!bool {
        const v = item.inline_value orelse return true;
        for ([_][]const u8{ "1", "t", "T", "true", "TRUE", "True" }) |yes| if (std.mem.eql(u8, v, yes)) return true;
        for ([_][]const u8{ "0", "f", "F", "false", "FALSE", "False" }) |no| if (std.mem.eql(u8, v, no)) return false;
        o.console.say("invalid boolean value {f} for -{s}", .{ quoted(v), item.name });
        return error.Usage;
    }

    pub fn unknown(o: *Options, item: Item) error{Usage} {
        o.console.say("flag provided but not defined: -{f}", .{quoted(item.name)});
        return error.Usage;
    }

    pub fn rest(o: *const Options) []const [:0]const u8 {
        return o.args[o.at..];
    }
};

/// No core dumps. Making the process unreadable to others altogether (PR_SET_DUMPABLE) would
/// also take away its own /dev/fd, and with it `-i <(command)`.
pub fn hardenProcess() void {
    posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
}

pub const max_passphrase = 1024;

/// The terminal the user sits at, whatever the standard streams are.
pub const Terminal = struct {
    io: Io,
    in: Io.File,
    out: Io.File,
    opened: bool,

    pub fn open(io: Io) error{NoTerminal}!Terminal {
        if (Io.Dir.cwd().openFile(io, "/dev/tty", .{ .mode = .read_write })) |tty| {
            return .{ .io = io, .in = tty, .out = tty, .opened = true };
        } else |_| {}
        const stdin = Io.File.stdin();
        if (stdin.isTty(io) catch false) return .{ .io = io, .in = stdin, .out = .stderr(), .opened = false };
        return error.NoTerminal;
    }

    pub fn close(t: *Terminal) void {
        if (t.opened) t.in.close(t.io);
    }

    pub fn print(t: *const Terminal, comptime fmt: []const u8, args: anytype) error{WriteFailed}!void {
        var buf: [1024]u8 = undefined;
        var w = t.out.writerStreaming(t.io, &buf);
        try w.interface.print(fmt, args);
        try w.interface.flush();
    }

    pub const ReadError = error{ NoTerminal, Canceled, PassphraseTooLong, InputOutput };

    /// One line, without echo. What was typed ahead counts, and what comes after the line is
    /// left for others to read. Signals are off meanwhile, so that Ctrl-C cannot leave the
    /// terminal without echo.
    pub fn readSecret(t: *const Terminal, buf: *[max_passphrase]u8) ReadError![]u8 {
        const saved = posix.tcgetattr(t.in.handle) catch return error.NoTerminal;
        var raw = saved;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(posix.V.MIN)] = 1;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;
        posix.tcsetattr(t.in.handle, .DRAIN, raw) catch return error.NoTerminal;
        defer posix.tcsetattr(t.in.handle, .DRAIN, saved) catch {};
        errdefer std.crypto.secureZero(u8, buf);
        // The prompt disappears where the terminal can do that.
        defer t.print("\r\n\x1b[F\x1b[K", .{}) catch {};
        var n: usize = 0;
        while (true) {
            var c: [1]u8 = undefined;
            defer std.crypto.secureZero(u8, &c);
            if ((posix.read(t.in.handle, &c) catch return error.InputOutput) == 0) return error.Canceled;
            switch (c[0]) {
                '\r', '\n' => return buf[0..n],
                // Ctrl-C, Ctrl-D, Ctrl-\.
                3, 4, 28 => return error.Canceled,
                // Ctrl-Z.
                26 => {},
                8, 127 => while (n > 0) {
                    // One UTF-8 character.
                    n -= 1;
                    if (buf[n] & 0xc0 != 0x80) break;
                },
                // Ctrl-U.
                21 => n = 0,
                else => {
                    if (n == buf.len) return error.PassphraseTooLong;
                    buf[n] = c[0];
                    n += 1;
                },
            }
        }
    }
};

/// Which file it is, whatever its name.
pub const FileId = struct {
    device: u64,
    inode: u64,
    regular: bool,

    /// Null if there is no such file, or nobody can tell.
    pub fn ofPath(path: []const u8) ?FileId {
        var buf: [posix.PATH_MAX]u8 = undefined;
        if (path.len >= buf.len or std.mem.indexOfScalar(u8, path, 0) != null) return null;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return look(posix.AT.FDCWD, buf[0..path.len :0], false);
    }

    pub fn ofFile(file: Io.File) ?FileId {
        return look(file.handle, "", true);
    }

    fn look(dir: posix.fd_t, path: [:0]const u8, itself: bool) ?FileId {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var s: linux.Statx = undefined;
            const flags: u32 = if (itself) linux.AT.EMPTY_PATH else 0;
            const rc = linux.syscall5(.statx, @bitCast(@as(isize, dir)), @intFromPtr(path.ptr), flags, 0x7ff, @intFromPtr(&s));
            if (linux.errno(rc) != .SUCCESS) return null;
            return .{
                .device = @as(u64, s.dev_major) << 32 | s.dev_minor,
                .inode = s.ino,
                .regular = s.mode & posix.S.IFMT == posix.S.IFREG,
            };
        }
        var s: std.c.Stat = undefined;
        if ((if (itself) std.c.fstat(dir, &s) else std.c.fstatat(dir, path, &s, 0)) != 0) return null;
        return .{ .device = @as(u32, @bitCast(s.dev)), .inode = s.ino, .regular = s.mode & posix.S.IFMT == posix.S.IFREG };
    }

    pub fn same(a: FileId, b: FileId) bool {
        return a.device == b.device and a.inode == b.inode;
    }
};

/// Where the result goes.
pub const Output = struct {
    io: Io,
    to: union(enum) {
        stdout,
        /// Created only with the first bytes, so that a failure before them leaves everything
        /// as it was.
        path: []const u8,
        file: Io.File,
        /// Kept for the end.
        memory: std.ArrayList(u8),
    },
    gpa: std.mem.Allocator,
    failure: ?anyerror = null,
    interface: Io.Writer,

    pub fn init(io: Io, gpa: std.mem.Allocator, buffer: []u8) Output {
        return .{ .io = io, .gpa = gpa, .to = .stdout, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const o: *Output = @fieldParentPtr("interface", w);
        try o.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try o.put(bytes);
            n += bytes.len;
        }
        for (0..splat) |_| try o.put(data[data.len - 1]);
        return n + splat * data[data.len - 1].len;
    }

    fn put(o: *Output, bytes: []const u8) error{WriteFailed}!void {
        if (bytes.len == 0) return;
        o.create() catch return error.WriteFailed;
        const result: anyerror!void = switch (o.to) {
            .stdout => Io.File.stdout().writeStreamingAll(o.io, bytes),
            .file => |f| f.writeStreamingAll(o.io, bytes),
            .memory => |*m| m.appendSlice(o.gpa, bytes),
            .path => unreachable,
        };
        result catch |e| {
            o.failure = e;
            return error.WriteFailed;
        };
    }

    /// Makes the file, if that is where the result goes, even if there is nothing for it.
    pub fn create(o: *Output) error{WriteFailed}!void {
        if (o.to != .path) return;
        const f = Io.Dir.cwd().createFile(o.io, o.to.path, .{}) catch |e| {
            o.failure = e;
            return error.WriteFailed;
        };
        o.to = .{ .file = f };
    }

    pub fn deinit(o: *Output) void {
        switch (o.to) {
            .file => |f| f.close(o.io),
            .memory => |*m| m.deinit(o.gpa),
            else => {},
        }
    }
};

/// What an error of the operating system is called here.
pub fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.PathAlreadyExists => "file exists",
        error.NoSpaceLeft => "no space left on device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.BrokenPipe => "broken pipe",
        error.OutOfMemory => "out of memory",
        error.InputOutput => "input/output error",
        error.EntropyUnavailable => "the system gives no randomness",
        error.StreamTooLong => "file too long",
        else => @errorName(e),
    };
}
