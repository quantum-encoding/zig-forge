//! SFTP version 3 (draft-ietf-secsh-filexfer-02) with OpenSSH's extensions (its PROTOCOL,
//! section 4): messages both ways, and the client's bookkeeping. No I/O and no files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");

/// A message without its length, at most: what OpenSSH takes.
pub const max_message = 256 << 10;
/// What every server takes in one read or write.
pub const max_data = 32768;
/// Handles are at most this long (section 6.3 of the draft).
pub const max_handle = 256;

const Kind = enum(u8) {
    init = 1,
    version = 2,
    open = 3,
    close = 4,
    read = 5,
    write = 6,
    lstat = 7,
    fstat = 8,
    setstat = 9,
    fsetstat = 10,
    opendir = 11,
    readdir = 12,
    remove = 13,
    mkdir = 14,
    rmdir = 15,
    realpath = 16,
    stat = 17,
    rename = 18,
    readlink = 19,
    symlink = 20,
    status = 101,
    handle = 102,
    data = 103,
    name = 104,
    attrs = 105,
    extended = 200,
    extended_reply = 201,
    _,
};

pub const Status = enum(u32) {
    ok = 0,
    eof = 1,
    no_such_file = 2,
    permission_denied = 3,
    failure = 4,
    bad_message = 5,
    no_connection = 6,
    connection_lost = 7,
    op_unsupported = 8,
    _,
};

pub const OpenFlags = packed struct(u32) {
    read: bool = false,
    write: bool = false,
    append: bool = false,
    creat: bool = false,
    trunc: bool = false,
    excl: bool = false,
    _: u26 = 0,
};

pub const Attrs = struct {
    size: ?u64 = null,
    owner: ?struct { user: u32, group: u32 } = null,
    /// As st_mode has it, with the kind of file.
    permissions: ?u32 = null,
    /// Seconds since 1970.
    times: ?struct { access: u32, modification: u32 } = null,

    const has_size = 1;
    const has_owner = 2;
    const has_permissions = 4;
    const has_times = 8;
    const has_extended = 0x8000_0000;

    pub const Type = enum { file, directory, link, other, unknown };

    pub fn kind(a: Attrs) Type {
        return switch ((a.permissions orelse return .unknown) & 0o170000) {
            0o100000 => .file,
            0o040000 => .directory,
            0o120000 => .link,
            0 => .unknown,
            else => .other,
        };
    }

    fn read(r: *wire.Reader) wire.Error!Attrs {
        const flags = try r.int();
        if (flags & ~@as(u32, has_size | has_owner | has_permissions | has_times | has_extended) != 0) return error.Malformed;
        var a: Attrs = .{};
        if (flags & has_size != 0) a.size = try r.int64();
        if (flags & has_owner != 0) a.owner = .{ .user = try r.int(), .group = try r.int() };
        if (flags & has_permissions != 0) a.permissions = try r.int();
        if (flags & has_times != 0) a.times = .{ .access = try r.int(), .modification = try r.int() };
        if (flags & has_extended != 0) {
            // Each takes at least eight bytes of the message, which bounds the loop.
            for (0..try r.int()) |_| {
                _ = try r.string();
                _ = try r.string();
            }
        }
        return a;
    }

    fn write(a: Attrs, w: *wire.Writer) wire.Writer.Full!void {
        try w.int((if (a.size != null) @as(u32, has_size) else 0) | (if (a.owner != null) @as(u32, has_owner) else 0) |
            (if (a.permissions != null) @as(u32, has_permissions) else 0) | (if (a.times != null) @as(u32, has_times) else 0));
        if (a.size) |n| try w.int64(n);
        if (a.owner) |o| for ([_]u32{ o.user, o.group }) |n| try w.int(n);
        if (a.permissions) |n| try w.int(n);
        if (a.times) |t| for ([_]u32{ t.access, t.modification }) |n| try w.int(n);
    }
};

const PathAttrs = struct { path: []const u8, attrs: Attrs = .{} };
const TwoPaths = struct { from: []const u8, to: []const u8 };

/// Paths and handles are the client's bytes.
pub const Request = union(enum) {
    open: struct { path: []const u8, flags: OpenFlags, attrs: Attrs = .{} },
    close: []const u8,
    read: struct { handle: []const u8, offset: u64, len: u32 },
    write: struct { handle: []const u8, offset: u64, data: []const u8 },
    lstat: []const u8,
    fstat: []const u8,
    setstat: PathAttrs,
    fsetstat: struct { handle: []const u8, attrs: Attrs },
    opendir: []const u8,
    readdir: []const u8,
    remove: []const u8,
    mkdir: PathAttrs,
    rmdir: []const u8,
    realpath: []const u8,
    stat: []const u8,
    rename: TwoPaths,
    readlink: []const u8,
    /// In OpenSSH's order on the wire, which is not the draft's.
    symlink: struct { target: []const u8, link: []const u8 },
    // OpenSSH's extensions.
    posix_rename: TwoPaths,
    hardlink: TwoPaths,
    fsync: []const u8,
    lsetstat: PathAttrs,
    limits,
    /// Something else: to be answered with `op_unsupported`.
    unknown,
};

const Extension = enum { @"posix-rename@openssh.com", @"hardlink@openssh.com", @"fsync@openssh.com", @"lsetstat@openssh.com", @"limits@openssh.com" };

pub const Received = struct { id: u32, request: Request };

fn paths(r: *wire.Reader) wire.Error!TwoPaths {
    const from = try r.string();
    return .{ .from = from, .to = try r.string() };
}

fn pathAttrs(r: *wire.Reader) wire.Error!PathAttrs {
    const path = try r.string();
    return .{ .path = path, .attrs = try .read(r) };
}

/// What a client sent, but for its `init`.
pub fn readRequest(message: []const u8) wire.Error!Received {
    var r: wire.Reader = .init(message);
    const kind: Kind = @fromBackingInt(@intCast(try r.byte()));
    const id = try r.int();
    const request: Request = switch (kind) {
        .open => open: {
            const path = try r.string();
            const flags: OpenFlags = @bitCast(try r.int());
            break :open .{ .open = .{ .path = path, .flags = flags, .attrs = try .read(&r) } };
        },
        .read => read: {
            const handle = try r.string();
            const offset = try r.int64();
            break :read .{ .read = .{ .handle = handle, .offset = offset, .len = try r.int() } };
        },
        .write => write: {
            const handle = try r.string();
            const offset = try r.int64();
            break :write .{ .write = .{ .handle = handle, .offset = offset, .data = try r.string() } };
        },
        .fsetstat => set: {
            const handle = try r.string();
            break :set .{ .fsetstat = .{ .handle = handle, .attrs = try .read(&r) } };
        },
        .symlink => link: {
            const target = try r.string();
            break :link .{ .symlink = .{ .target = target, .link = try r.string() } };
        },
        .rename => .{ .rename = try paths(&r) },
        .setstat => .{ .setstat = try pathAttrs(&r) },
        .mkdir => .{ .mkdir = try pathAttrs(&r) },
        inline .close, .lstat, .fstat, .opendir, .readdir, .remove, .rmdir, .realpath, .stat, .readlink => |k| @unionInit(Request, @tagName(k), try r.string()),
        .extended => switch (std.meta.stringToEnum(Extension, try r.string()) orelse return .{ .id = id, .request = .unknown }) {
            .@"posix-rename@openssh.com" => .{ .posix_rename = try paths(&r) },
            .@"hardlink@openssh.com" => .{ .hardlink = try paths(&r) },
            .@"fsync@openssh.com" => .{ .fsync = try r.string() },
            .@"lsetstat@openssh.com" => .{ .lsetstat = try pathAttrs(&r) },
            .@"limits@openssh.com" => .limits,
        },
        else => return .{ .id = id, .request = .unknown },
    };
    try r.end();
    return .{ .id = id, .request = request };
}

/// The length and the message.
pub fn writeRequest(buf: []u8, id: u32, request: Request) wire.Writer.Full![]const u8 {
    var w: wire.Writer = .init(buf);
    try w.int(0);
    const kind: Kind = switch (request) {
        inline .open, .close, .read, .write, .lstat, .fstat, .setstat, .fsetstat, .opendir, .readdir, .remove, .mkdir, .rmdir, .realpath, .stat, .rename, .readlink, .symlink => |_, tag| @field(Kind, @tagName(tag)),
        .posix_rename, .hardlink, .fsync, .lsetstat, .limits, .unknown => .extended,
    };
    try w.byte(@backingInt(kind));
    try w.int(id);
    const extension: ?Extension = switch (request) {
        .posix_rename => .@"posix-rename@openssh.com",
        .hardlink => .@"hardlink@openssh.com",
        .fsync => .@"fsync@openssh.com",
        .lsetstat => .@"lsetstat@openssh.com",
        .limits => .@"limits@openssh.com",
        else => null,
    };
    if (extension) |e| try w.string(@tagName(e));
    switch (request) {
        .open => |o| {
            try w.string(o.path);
            try w.int(@bitCast(o.flags));
            try o.attrs.write(&w);
        },
        .read => |x| {
            try w.string(x.handle);
            try w.int64(x.offset);
            try w.int(x.len);
        },
        .write => |x| {
            try w.string(x.handle);
            try w.int64(x.offset);
            try w.string(x.data);
        },
        .setstat, .mkdir, .lsetstat => |x| {
            try w.string(x.path);
            try x.attrs.write(&w);
        },
        .fsetstat => |x| {
            try w.string(x.handle);
            try x.attrs.write(&w);
        },
        .rename, .posix_rename, .hardlink => |x| {
            try w.string(x.from);
            try w.string(x.to);
        },
        .symlink => |x| {
            try w.string(x.target);
            try w.string(x.link);
        },
        .close, .lstat, .fstat, .opendir, .readdir, .remove, .rmdir, .realpath, .stat, .readlink, .fsync => |text| try w.string(text),
        .limits, .unknown => {},
    }
    return finish(&w);
}

fn finish(w: *wire.Writer) []const u8 {
    std.mem.writeInt(u32, w.buf[0..4], @intCast(w.pos - 4), .big);
    return w.written();
}

pub const Name = struct {
    /// As the server has it: check it with `isPlainName` before it becomes part of a path here.
    name: []const u8,
    /// A line as of `ls -l`, for people.
    long: []const u8,
    attrs: Attrs,
};

pub const Names = struct {
    r: wire.Reader,
    left: u32,

    pub fn next(n: *Names) ?Name {
        if (n.left == 0) return null;
        n.left -= 1;
        // Read once before the reply was given out.
        const name = n.r.string() catch return null;
        const long = n.r.string() catch return null;
        return .{ .name = name, .long = long, .attrs = Attrs.read(&n.r) catch return null };
    }
};

/// Whether a name in a directory is one: not a path, nor the directory itself or the one above.
/// A server that sends others would have a client write elsewhere.
pub fn isPlainName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

pub const Limits = struct { packet: u64, read: u64, write: u64, handles: u64 };

pub const Reply = union(enum) {
    /// The text is the server's.
    status: struct { code: Status, text: []const u8 = "" },
    handle: []const u8,
    data: []const u8,
    names: Names,
    attrs: Attrs,
    extended: []const u8,

    pub fn limits(r: Reply) ?Limits {
        if (r != .extended) return null;
        var in: wire.Reader = .init(r.extended);
        var n: [4]u64 = undefined;
        for (&n) |*x| x.* = in.int64() catch return null;
        in.end() catch return null;
        return .{ .packet = n[0], .read = n[1], .write = n[2], .handles = n[3] };
    }
};

pub const Answer = struct { id: u32, reply: Reply };

/// What a server sent, but for its `version`.
pub fn readReply(message: []const u8) wire.Error!Answer {
    var r: wire.Reader = .init(message);
    const kind: Kind = @fromBackingInt(@intCast(try r.byte()));
    const id = try r.int();
    const reply: Reply = switch (kind) {
        .status => status: {
            const code: Status = @fromBackingInt(@intCast(try r.int()));
            // Servers older than version 3 have no text.
            if (r.rest().len == 0) break :status .{ .status = .{ .code = code } };
            const text = try r.string();
            _ = try r.string(); // language
            break :status .{ .status = .{ .code = code, .text = text } };
        },
        .handle => handle: {
            const handle = try r.string();
            if (handle.len > max_handle) return error.Malformed;
            break :handle .{ .handle = handle };
        },
        .data => .{ .data = try r.string() },
        .name => names: {
            const count = try r.int();
            const names: Names = .{ .r = r, .left = count };
            for (0..count) |_| {
                _ = try r.string();
                _ = try r.string();
                _ = try Attrs.read(&r);
            }
            break :names .{ .names = names };
        },
        .attrs => .{ .attrs = try .read(&r) },
        .extended_reply => return .{ .id = id, .reply = .{ .extended = r.rest() } },
        else => return error.Malformed,
    };
    try r.end();
    return .{ .id = id, .reply = reply };
}

/// Builds the messages of a server.
pub const ReplyWriter = struct {
    w: wire.Writer,
    /// Where the number of names goes.
    names: u32 = 0,

    fn begin(buf: []u8, kind: Kind, id: u32) wire.Writer.Full!wire.Writer {
        var w: wire.Writer = .init(buf);
        try w.int(0);
        try w.byte(@backingInt(kind));
        try w.int(id);
        return w;
    }

    pub fn status(buf: []u8, id: u32, code: Status, text: []const u8) wire.Writer.Full![]const u8 {
        var w = try begin(buf, .status, id);
        try w.int(@backingInt(code));
        try w.string(text);
        try w.string("");
        return finish(&w);
    }

    pub fn handle(buf: []u8, id: u32, bytes: []const u8) wire.Writer.Full![]const u8 {
        var w = try begin(buf, .handle, id);
        try w.string(bytes);
        return finish(&w);
    }

    pub fn attributes(buf: []u8, id: u32, a: Attrs) wire.Writer.Full![]const u8 {
        var w = try begin(buf, .attrs, id);
        try a.write(&w);
        return finish(&w);
    }

    pub fn limits(buf: []u8, id: u32, l: Limits) wire.Writer.Full![]const u8 {
        var w = try begin(buf, .extended_reply, id);
        for ([_]u64{ l.packet, l.read, l.write, l.handles }) |n| try w.int64(n);
        return finish(&w);
    }

    const data_head = 4 + 1 + 4 + 4;

    /// Where up to `len` bytes of a file go, for `data`.
    pub fn dataSpace(buf: []u8, len: usize) []u8 {
        return buf[data_head..][0..@min(len, buf.len - data_head)];
    }

    /// The first `len` bytes of `dataSpace` are the data.
    pub fn data(buf: []u8, id: u32, len: usize) wire.Writer.Full![]const u8 {
        var w = try begin(buf, .data, id);
        try w.int(std.math.cast(u32, len) orelse return error.MessageTooLong);
        _ = try w.space(len);
        return finish(&w);
    }

    /// Then `add` for each name, and `end`.
    pub fn nameList(buf: []u8, id: u32) wire.Writer.Full!ReplyWriter {
        var w = try begin(buf, .name, id);
        try w.int(0);
        return .{ .w = w };
    }

    /// After an error the list is as it was before.
    pub fn add(n: *ReplyWriter, name: Name) wire.Writer.Full!void {
        const before = n.w.pos;
        errdefer n.w.pos = before;
        try n.w.string(name.name);
        try n.w.string(name.long);
        try name.attrs.write(&n.w);
        n.names += 1;
    }

    pub fn end(n: *ReplyWriter) []const u8 {
        std.mem.writeInt(u32, n.w.buf[9..13], n.names, .big);
        return finish(&n.w);
    }
};

/// Cuts a stream into messages.
pub const Frames = struct {
    buf: std.ArrayList(u8) = .empty,
    /// The last message has been given out.
    done: bool = false,

    pub const Error = error{ OutOfMemory, Malformed };

    pub fn deinit(f: *Frames, gpa: Allocator) void {
        f.buf.deinit(gpa);
    }

    /// Takes from `bytes` until there is a message, which is valid until the next call; null
    /// when `bytes` is used up.
    pub fn next(f: *Frames, gpa: Allocator, bytes: *[]const u8) Error!?[]const u8 {
        if (f.done) f.buf.clearRetainingCapacity();
        f.done = false;
        if (!try f.fill(gpa, bytes, 4)) return null;
        const len = std.mem.readInt(u32, f.buf.items[0..4], .big);
        if (len == 0 or len > max_message) return error.Malformed;
        if (!try f.fill(gpa, bytes, 4 + len)) return null;
        f.done = true;
        return f.buf.items[4..];
    }

    fn fill(f: *Frames, gpa: Allocator, bytes: *[]const u8, len: usize) Error!bool {
        const n = @min(len -| f.buf.items.len, bytes.len);
        try f.buf.appendSlice(gpa, bytes.*[0..n]);
        bytes.* = bytes.*[n..];
        return f.buf.items.len >= len;
    }
};

pub const Extensions = struct {
    posix_rename: bool = false,
    hardlink: bool = false,
    fsync: bool = false,
    lsetstat: bool = false,
    limits: bool = false,
};

const version = 3;

/// What a client says first.
pub const client_hello = [9]u8{ 0, 0, 0, 5, @backingInt(Kind.init), 0, 0, 0, version };

/// A server's answer to that.
pub fn writeVersion(buf: []u8) wire.Writer.Full![]const u8 {
    var w: wire.Writer = .init(buf);
    try w.int(0);
    try w.byte(@backingInt(Kind.version));
    try w.int(version);
    for (std.enums.values(Extension)) |e| {
        try w.string(@tagName(e));
        try w.string("1");
    }
    return finish(&w);
}

/// The client's hello: any version from 3 on will do, as the server's answer says 3.
pub fn readInit(message: []const u8) error{ Malformed, UnsupportedVersion }!void {
    var r: wire.Reader = .init(message);
    if (try r.byte() != @backingInt(Kind.init)) return error.Malformed;
    if (try r.int() < version) return error.UnsupportedVersion;
}

pub fn readVersion(message: []const u8) error{ Malformed, UnsupportedVersion }!Extensions {
    var r: wire.Reader = .init(message);
    if (try r.byte() != @backingInt(Kind.version)) return error.Malformed;
    if (try r.int() != version) return error.UnsupportedVersion;
    var e: Extensions = .{};
    while (r.rest().len != 0) {
        const name = try r.string();
        const number = try r.string();
        const known = std.meta.stringToEnum(Extension, name) orelse continue;
        if (!std.mem.eql(u8, number, "1")) continue;
        switch (known) {
            .@"posix-rename@openssh.com" => e.posix_rename = true,
            .@"hardlink@openssh.com" => e.hardlink = true,
            .@"fsync@openssh.com" => e.fsync = true,
            .@"lsetstat@openssh.com" => e.lsetstat = true,
            .@"limits@openssh.com" => e.limits = true,
        }
    }
    return e;
}

/// The client's side: which requests wait for an answer. Answers may come in any order.
pub const Client = struct {
    frames: Frames = .{},
    extensions: ?Extensions = null,
    next_id: u32 = 0,
    /// 0 is a free place; else the id and one.
    waiting: [max_waiting]u64 = @splat(0),

    pub const max_waiting = 64;

    pub const Error = Frames.Error || error{ UnsupportedVersion, UnexpectedReply };

    pub const Event = union(enum) {
        /// The server is there: requests can be sent.
        ready,
        answer: Answer,
    };

    pub fn deinit(c: *Client, gpa: Allocator) void {
        c.frames.deinit(gpa);
    }

    /// The request as bytes to send, in `buf`. `id` is what its answer will have.
    pub fn request(c: *Client, buf: []u8, r: Request) (wire.Writer.Full || error{TooManyRequests})!struct { id: u32, bytes: []const u8 } {
        const place = std.mem.indexOfScalar(u64, &c.waiting, 0) orelse return error.TooManyRequests;
        const id = c.next_id;
        const bytes = try writeRequest(buf, id, r);
        c.waiting[place] = @as(u64, id) + 1;
        c.next_id +%= 1;
        return .{ .id = id, .bytes = bytes };
    }

    /// Reads from `bytes` what the server sent. What an answer holds is valid until the next call.
    pub fn next(c: *Client, gpa: Allocator, bytes: *[]const u8) Error!?Event {
        const message = try c.frames.next(gpa, bytes) orelse return null;
        if (c.extensions == null) {
            c.extensions = try readVersion(message);
            return .ready;
        }
        const answer = try readReply(message);
        const place = std.mem.indexOfScalar(u64, &c.waiting, @as(u64, answer.id) + 1) orelse return error.UnexpectedReply;
        c.waiting[place] = 0;
        return .{ .answer = answer };
    }
};
