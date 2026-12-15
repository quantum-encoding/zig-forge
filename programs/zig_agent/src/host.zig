//! The capabilities a host gives the runtime (spec 12 §1.8). The runtime
//! reads no environment, no home directory and no clock of its own: every
//! such input arrives through one of these.

const std = @import("std");
const events = @import("events.zig");
const os = @import("agent_os");

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    wall_ns: *const fn (?*anyopaque) u64,
    mono_ns: *const fn (?*anyopaque) u64,
};

pub const Random = struct {
    ctx: ?*anyopaque = null,
    fill: *const fn (?*anyopaque, []u8) void,
};

pub const Header = struct { name: []const u8, value: []const u8 };

/// What a streamed HTTP exchange reports back as it goes.
pub const HttpSink = struct {
    ctx: *anyopaque,
    /// The response head arrived.
    head: *const fn (ctx: *anyopaque, status: u16, reason: []const u8, retry_after_s: ?u64, request_id: ?[]const u8) void,
    /// Body bytes; return false to stop reading.
    data: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
    /// Called on every silence of up to 2 s while waiting (heartbeats).
    tick: *const fn (ctx: *anyopaque) void,
};

/// The cancel flag and the wake pipe a blocked read polls together with its
/// socket. Another host thread may set the flag and write the pipe.
pub const Control = struct {
    cancelled: *std.atomic.Value(bool),
    wake_fd: ?os.fd_t = null,

    pub fn isCancelled(c: *const Control) bool {
        return c.cancelled.load(.acquire);
    }
};

pub const HttpRequest = struct {
    method: []const u8 = "POST",
    url: []const u8,
    headers: []const Header,
    body: []const u8 = "",
    /// No byte at all for this long after the request: error.Timeout (0: none).
    first_byte_timeout_ms: u64 = 900_000,
    /// No byte for this long once bytes flow: error.Timeout (0: none).
    idle_timeout_ms: u64 = 300_000,
    /// Hard limit on the whole exchange (0: none); used by probes.
    total_timeout_ms: u64 = 0,
    control: *const Control,
};

pub const HttpError = error{
    /// The request could not be sent (connect refused, DNS, …).
    SendFailed,
    /// The connection failed after the head arrived.
    Transport,
    Timeout,
    Cancelled,
    OutOfMemory,
};

pub const Http = struct {
    ctx: *anyopaque,
    /// Send `req`, report the head and stream the body into `sink`.
    /// `detail` receives a short text for SendFailed / Transport.
    stream: *const fn (ctx: *anyopaque, req: *const HttpRequest, sink: *const HttpSink, detail: *[256]u8) HttpError!void,
};

/// One append-only log per session (spec 10). One writer per log by
/// construction: the host guarantees no other process writes it.
pub const SessionLog = struct {
    ctx: *anyopaque,
    exists: *const fn (ctx: *anyopaque, id: []const u8) bool,
    /// Bytes of the whole log (owned by `gpa`), or error.NotFound.
    read_all: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, id: []const u8) anyerror![]u8,
    /// One whole line, `\n` included, in one write. Creates the log.
    append: *const fn (ctx: *anyopaque, id: []const u8, line: []const u8) anyerror!void,
    /// Make what was appended durable (once per turn).
    sync: *const fn (ctx: *anyopaque, id: []const u8) anyerror!void,
};

pub const Host = struct {
    clock: Clock,
    random: Random,
    http: Http,
    events: events.Sink,
    session_log: ?SessionLog = null,
    log: ?*const fn (ctx: ?*anyopaque, level: u8, text: []const u8) void = null,
    log_ctx: ?*anyopaque = null,

    pub fn wallMs(h: *const Host) u64 {
        return h.clock.wall_ns(h.clock.ctx) / std.time.ns_per_ms;
    }
    pub fn monoNs(h: *const Host) u64 {
        return h.clock.mono_ns(h.clock.ctx);
    }
    pub fn fill(h: *const Host, buf: []u8) void {
        h.random.fill(h.random.ctx, buf);
    }
    /// A lowercase hyphenated UUID v4.
    pub fn uuid(h: *const Host, out: *[36]u8) void {
        var r: [16]u8 = undefined;
        h.fill(&r);
        r[6] = (r[6] & 0x0f) | 0x40;
        r[8] = (r[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(r, .lower);
        @memcpy(out[0..8], hex[0..8]);
        out[8] = '-';
        @memcpy(out[9..13], hex[8..12]);
        out[13] = '-';
        @memcpy(out[14..18], hex[12..16]);
        out[18] = '-';
        @memcpy(out[19..23], hex[16..20]);
        out[23] = '-';
        @memcpy(out[24..36], hex[20..32]);
    }
};

// Native defaults a host may pick (the runtime never calls these itself).

fn nativeWall(_: ?*anyopaque) u64 {
    return os.wallNs();
}
fn nativeMono(_: ?*anyopaque) u64 {
    return os.monotonicNs();
}
fn nativeFill(_: ?*anyopaque, buf: []u8) void {
    os.randomBytes(buf);
}
pub const native_clock: Clock = .{ .wall_ns = nativeWall, .mono_ns = nativeMono };
pub const native_random: Random = .{ .fill = nativeFill };

/// Session logs as `<dir>/<id>.jsonl` files.
pub const DirLogs = struct {
    gpa: std.mem.Allocator,
    dir: []const u8,

    pub fn log(self: *DirLogs) SessionLog {
        return .{ .ctx = self, .exists = exists, .read_all = readAll, .append = append, .sync = sync };
    }

    fn pathFor(self: *DirLogs, buf: []u8, id: []const u8) ![:0]const u8 {
        for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') or std.mem.indexOf(u8, id, "..") != null) return error.BadSessionId;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}.jsonl", .{ self.dir, id }, 0) catch error.NameTooLong;
    }

    fn exists(ctx: *anyopaque, id: []const u8) bool {
        const self: *DirLogs = @ptrCast(@alignCast(ctx));
        var buf: [4096]u8 = undefined;
        const p = self.pathFor(&buf, id) catch return false;
        _ = os.fstatat(os.AT_FDCWD, p, true) catch return false;
        return true;
    }
    fn readAll(ctx: *anyopaque, gpa: std.mem.Allocator, id: []const u8) anyerror![]u8 {
        const self: *DirLogs = @ptrCast(@alignCast(ctx));
        var buf: [4096]u8 = undefined;
        const p = try self.pathFor(&buf, id);
        return os.readFile(gpa, p, 1 << 30) catch |e| if (e == error.NOENT) error.NotFound else e;
    }
    fn append(ctx: *anyopaque, id: []const u8, line: []const u8) anyerror!void {
        const self: *DirLogs = @ptrCast(@alignCast(ctx));
        var dbuf: [4096]u8 = undefined;
        const dz = std.fmt.bufPrintSentinel(&dbuf, "{s}", .{self.dir}, 0) catch return error.NameTooLong;
        os.mkdirat(os.AT_FDCWD, dz, 0o700) catch |e| if (e != error.EXIST) return e;
        var buf: [4096]u8 = undefined;
        const p = try self.pathFor(&buf, id);
        const fd = try os.openat(os.AT_FDCWD, p, .{ .CLOEXEC = true, .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o600);
        defer os.close(fd);
        try os.writeAll(fd, line);
    }
    fn sync(ctx: *anyopaque, id: []const u8) anyerror!void {
        const self: *DirLogs = @ptrCast(@alignCast(ctx));
        var buf: [4096]u8 = undefined;
        const p = try self.pathFor(&buf, id);
        const fd = os.openat(os.AT_FDCWD, p, .{ .CLOEXEC = true, .ACCMODE = .RDONLY }, 0) catch return;
        defer os.close(fd);
        try os.fsync(fd);
    }
};
