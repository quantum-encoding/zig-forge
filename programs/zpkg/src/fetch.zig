//! Where a repository's files come from: HTTP through http_sentinel, or a directory.

const std = @import("std");
const builtin = @import("builtin");
const tuf = @import("zpkg").tuf;
const http = @import("http-sentinel");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const metadata_timeout = 60 * std.time.ns_per_s;
/// For a whole package, however large: a stalled server must not hold the lock for ever.
const target_timeout = 60 * 60 * std.time.ns_per_s;
/// With `one_thread`: how long nothing may arrive.
const stall_timeout = 60 * std.time.ns_per_s;
const connect_timeout = 20 * std.time.ns_per_s;

/// Without a libc, which is Zigix. `std.Io.Threaded` ends a wait by sending the thread SIGIO, and
/// Zigix has been seen to end the thread itself, so that the others wait for ever. Everything is done
/// on one thread there, and the deadline is the process's own timer: SIGALRM ends zpkg, which is no worse
/// than a power cut.
pub const one_thread = builtin.os.tag == .linux and builtin.abi == .none;

/// Whether it is set. Without it nothing would end a wait.
fn alarm(timeout_ns: u64) bool {
    if (!one_thread) return true;
    const linux = std.os.linux;
    const t: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = @intCast(timeout_ns / std.time.ns_per_s), .nsec = 0 } };
    return linux.errno(linux.setitimer(0, &t, null)) == .SUCCESS;
}

fn monotonic() u64 {
    if (!one_thread) return 0;
    var t: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.MONOTONIC, &t) != 0) return std.math.maxInt(u64);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

/// Winds the alarm up again whenever something arrives, but never past `end`: a server that
/// trickles must not hold the lock either.
const Winding = struct {
    out: *Io.Writer,
    end: u64,
    writer: Io.Writer,

    fn init(out: *Io.Writer, timeout_ns: u64, buffer: []u8) Winding {
        return .{ .out = out, .end = monotonic() +| timeout_ns, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }
    fn wind(self: *Winding) error{WriteFailed}!void {
        const left = self.end -| monotonic();
        // The alarm counts whole seconds, and 0 would turn it off.
        if (left < std.time.ns_per_s) return error.WriteFailed;
        if (!alarm(@min(left, stall_timeout))) return error.WriteFailed;
    }
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Winding = @alignCast(@fieldParentPtr("writer", w));
        try self.wind();
        try self.out.writeAll(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.out.writeAll(d);
            n += d.len;
        }
        for (0..splat) |_| {
            try self.out.writeAll(data[data.len - 1]);
            n += data[data.len - 1].len;
        }
        return n;
    }
};

pub const HttpFetcher = struct {
    client: http.HttpClient,
    metadata_url: []const u8,
    targets_url: []const u8,
    /// The last failure, for people.
    last_error: ?anyerror = null,
    last_status: u16 = 0,

    pub fn init(gpa: Allocator, io: Io, metadata_url: []const u8, targets_url: []const u8) HttpFetcher {
        return .{ .client = .initWithIo(gpa, io), .metadata_url = trimmed(metadata_url), .targets_url = trimmed(targets_url) };
    }
    pub fn deinit(f: *HttpFetcher) void {
        f.client.deinit();
    }
    fn trimmed(url: []const u8) []const u8 {
        return std.mem.trimEnd(u8, url, "/");
    }
    pub fn fetcher(f: *HttpFetcher) tuf.Fetcher {
        return .{ .ctx = f, .metadata = metadata, .target = target };
    }

    const Sink = struct {
        out: *Io.Writer,
        status: u16 = 0,

        fn head(response: *const http.HttpClient.ResponseHead, ctx: ?*anyopaque) ?*Io.Writer {
            const s: *Sink = @ptrCast(@alignCast(ctx));
            s.status = @intFromEnum(response.status);
            return if (s.status == 200) s.out else null;
        }
    };

    fn get(f: *HttpFetcher, base: []const u8, name: []const u8, max: u64, out: *Io.Writer, timeout: u64) tuf.FetchError!void {
        const a = f.client.allocator;
        const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, name });
        defer a.free(url);
        var buffer: [16384]u8 = undefined;
        var winding: Winding = .init(out, timeout, &buffer);
        var sink: Sink = .{ .out = if (one_thread) &winding.writer else out };
        if (one_thread) winding.wind() catch return error.FetchFailed;
        defer _ = alarm(0);
        // The length and digest in the metadata are of the file as it is.
        _ = f.client.requestStream(.GET, url, &.{}, null, .{ .ctx = &sink, .head = Sink.head }, .{
            .decode_body = false,
            .max_stream_size = max,
            .timeout_ns = if (one_thread) 0 else timeout,
            .connect_timeout_ns = if (one_thread) 0 else connect_timeout,
        }) catch |e| {
            f.last_error = e;
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.StreamTooLong => error.TooLarge,
                else => error.FetchFailed,
            };
        };
        if (one_thread) winding.writer.flush() catch return error.FetchFailed;
        f.last_status = sink.status;
        switch (sink.status) {
            200 => {},
            // Object stores answer 403 for what is not there.
            403, 404 => return error.NotFound,
            else => return error.FetchFailed,
        }
    }

    fn metadata(ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) tuf.FetchError![]u8 {
        const f: *HttpFetcher = @ptrCast(@alignCast(ctx));
        var out: Io.Writer.Allocating = .init(arena);
        try f.get(f.metadata_url, name, max, &out.writer, metadata_timeout);
        return out.written();
    }

    fn target(ctx: *anyopaque, name: []const u8, max: u64, out: *Io.Writer) tuf.FetchError!void {
        const f: *HttpFetcher = @ptrCast(@alignCast(ctx));
        return f.get(f.targets_url, name, max, out, target_timeout);
    }
};

/// A repository in a directory, with `metadata` and `targets` in it.
pub const DirFetcher = struct {
    io: Io,
    dir: Io.Dir,

    pub fn fetcher(f: *DirFetcher) tuf.Fetcher {
        return .{ .ctx = f, .metadata = metadata, .target = target };
    }

    fn copy(f: *DirFetcher, below: []const u8, name: []const u8, max: u64, out: *Io.Writer) tuf.FetchError!void {
        var path_buf: [2048]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ below, name }) catch return error.FetchFailed;
        // Names are percent-encoded for URLs, and stored that way.
        const file = f.dir.openFile(f.io, path, .{ .allow_directory = false }) catch |e| return switch (e) {
            error.FileNotFound => error.NotFound,
            else => error.FetchFailed,
        };
        defer file.close(f.io);
        var buf: [16384]u8 = undefined;
        var at: u64 = 0;
        while (true) {
            const n = file.readPositional(f.io, &.{&buf}, at) catch return error.FetchFailed;
            if (n == 0) return;
            at += n;
            if (at > max) return error.TooLarge;
            out.writeAll(buf[0..n]) catch return error.FetchFailed;
        }
    }

    fn metadata(ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) tuf.FetchError![]u8 {
        const f: *DirFetcher = @ptrCast(@alignCast(ctx));
        var out: Io.Writer.Allocating = .init(arena);
        try f.copy("metadata", name, max, &out.writer);
        return out.written();
    }

    fn target(ctx: *anyopaque, name: []const u8, max: u64, out: *Io.Writer) tuf.FetchError!void {
        const f: *DirFetcher = @ptrCast(@alignCast(ctx));
        return f.copy("targets", name, max, out);
    }
};
