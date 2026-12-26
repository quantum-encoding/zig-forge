//! proxy-fuzz <seconds> [seed] [threads]
//!
//! Heads of requests and responses put together from pieces, and paths. What is taken is read
//! again by a reader that ends lines at any CR or LF and names at any blank, as the most
//! lenient server might: it has to find the same framing.
const std = @import("std");
const http = @import("proxy").http;

var failed: std.atomic.Value(bool) = .init(false);
var count: std.atomic.Value(u64) = .init(0);
var taken: std.atomic.Value(u64) = .init(0);

fn now() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const until = now() + try std.fmt.parseInt(i64, args[1], 10);
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1;
    const n = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 1;
    const threads = try init.arena.allocator().alloc(std.Thread, n);
    for (threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, work, .{ seed + i, until });
    for (threads) |t| t.join();
    std.debug.print("{d} heads and paths, {d} taken\n", .{ count.load(.monotonic), taken.load(.monotonic) });
    if (failed.load(.monotonic)) std.process.exit(1);
}

const starts = [_][]const u8{ "GET / HTTP/1.1", "POST /a%2e?b HTTP/1.1", "HEAD http://h/ HTTP/1.1", "GET / HTTP/1.0", "HTTP/1.1 200 OK", "HTTP/1.1 304 ", "HTTP/1.0 500 x y" };
const pieces = [_][]const u8{ "Host: a", "host:b", "Content-Length: 5", "content-length:5", "Content-Length", "Transfer-Encoding: chunked", "transfer-encoding", "chunked", ":", " ", "\t", "\r", "\n", "\r\n", "\x00", "\x0b", ",", "5", "+", "X", "Connection: close", "_", "GET / HTTP/1.1", "%", "\xff" };
const path_pieces = [_][]const u8{ "/", "/", ".", "..", "%2e", "%2E", "%2f", "%5c", "\\", "%25", "2e", "2f", "5c", ";", "a", "b", "%61", "%00", "%0a", "%", "%4", "//", "=" };

fn work(seed: u64, until: i64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    while (now() < until and !failed.load(.monotonic)) {
        var ok: u64 = 0;
        for (0..5000) |_| {
            var buf: [2048]u8 = undefined;
            var len = put(&buf, 0, starts[r.uintLessThan(usize, starts.len)]);
            const request = buf[0] != 'H' or buf[1] != 'T';
            len = put(&buf, len, "\r\n");
            if (r.uintLessThan(u8, 8) != 0) len = put(&buf, len, "Host: a\r\n");
            for (0..r.uintLessThan(usize, 5)) |_| {
                for (0..1 + r.uintLessThan(usize, 3) * r.uintLessThan(usize, 2)) |_| len = put(&buf, len, pieces[r.uintLessThan(usize, pieces.len)]);
                if (r.uintLessThan(u8, 12) != 0) len = put(&buf, len, "\r\n");
            }
            if (r.uintLessThan(u8, 6) == 0) buf[r.uintLessThan(usize, len)] = r.int(u8);
            len = put(&buf, len, "\r\n");
            // `readHead` gives nothing beyond the first empty line.
            const end = (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n") orelse continue) + 4;
            ok += @intFromBool(head(buf[0..end], request) catch |e| fail(seed, e, buf[0..end]));

            len = 0;
            for (0..r.uintLessThan(usize, 12)) |_| len = put(&buf, len, path_pieces[r.uintLessThan(usize, path_pieces.len)]);
            path(buf[0..len]) catch |e| {
                _ = fail(seed, e, buf[0..len]);
            };
        }
        _ = count.fetchAdd(10000, .monotonic);
        _ = taken.fetchAdd(ok, .monotonic);
    }
}

fn fail(seed: u64, e: anyerror, bytes: []const u8) bool {
    if (!failed.swap(true, .monotonic)) std.debug.print("seed {d}: {t}: {x}\n", .{ seed, e, bytes });
    return false;
}

fn put(buf: []u8, at: usize, text: []const u8) usize {
    @memcpy(buf[at..][0..text.len], text);
    return at + text.len;
}

fn head(bytes: []const u8, request: bool) !bool {
    var path_buf: [4096]u8 = undefined;
    var body: http.Body = undefined;
    var bodiless = false;
    if (request) {
        body = (http.parseRequest(bytes, &path_buf) catch return false).body;
    } else {
        const r = http.parseResponse(bytes, false) catch return false;
        body = r.body;
        bodiless = r.status == 304 or r.status == 204 or r.status < 200;
    }
    var hosts: usize = 0;
    var length: ?usize = null;
    var chunked = false;
    var lines = std.mem.splitAny(u8, bytes[0 .. bytes.len - 4], "\r\n\x00\x0b\x0c");
    _ = lines.first();
    while (lines.next()) |line| {
        const text = std.mem.trimStart(u8, line, " \t");
        const n = std.mem.indexOfAny(u8, text, ": \t") orelse text.len;
        const value = std.mem.trim(u8, text[n..], ": \t");
        if (std.ascii.eqlIgnoreCase(text[0..n], "host")) hosts += 1;
        if (std.ascii.eqlIgnoreCase(text[0..n], "transfer-encoding")) {
            if (chunked) return error.TwoCodings;
            chunked = true;
        }
        if (std.ascii.eqlIgnoreCase(text[0..n], "content-length")) {
            const v = std.fmt.parseInt(usize, value, 10) catch return error.Length;
            if (length != null and (request or length.? != v)) return error.TwoLengths;
            length = v;
        }
    }
    if (request and hosts > 1) return error.Hosts;
    if (chunked and length != null) return error.Both;
    switch (body) {
        .none => if (!bodiless and (chunked or length != null)) return error.NoBody,
        .length => |v| if (chunked or length == null or length.? != v) return error.OtherLength,
        .chunked => if (!chunked) return error.NotChunked,
        .until_close => if (request or chunked or length != null) return error.UntilClose,
    }
    return true;
}

/// Undoes escapes up to three times, and looks for dot segments after each.
fn path(bytes: []const u8) !void {
    var out: [4096]u8 = undefined;
    const got = http.routePath(bytes, &out) orelse return;
    if (std.mem.indexOf(u8, got, "//") != null or std.mem.indexOfAny(u8, got, "\\;\x00\r\n") != null) return error.Path;
    var a: [2048]u8 = undefined;
    @memcpy(a[0..bytes.len], bytes);
    var len = bytes.len;
    for (0..4) |_| {
        for (a[0..len]) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        var it = std.mem.splitScalar(u8, a[0..len], '/');
        while (it.next()) |s| {
            const name = std.mem.sliceTo(s, ';');
            if (std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".")) return error.Dots;
        }
        var n: usize = 0;
        var i: usize = 0;
        while (i < len) : (n += 1) {
            if (a[i] == '%' and i + 2 < len and std.ascii.isHex(a[i + 1]) and std.ascii.isHex(a[i + 2])) {
                a[n] = std.fmt.parseInt(u8, a[i + 1 ..][0..2], 16) catch return error.Escape;
                i += 3;
            } else {
                a[n] = a[i];
                i += 1;
            }
        }
        if (n == len) return;
        len = n;
    }
}
