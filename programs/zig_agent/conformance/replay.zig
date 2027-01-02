//! zig-agent-replay: serve the recorded conformance scenarios to a candidate
//! and compare what it sends and reports with the goldens.
//!
//!   zig-agent-replay --scenarios DIR --cli PATH [--ffi-driver PATH] [--keep] [NAME ...]
//!
//! Single-threaded: one poll loop serves the scripted provider on
//! 127.0.0.1:0 while the candidate runs as a child process. Loopback only:
//! every base URL the candidate is given must be this server, and proxy
//! variables point at a dead loopback port. The two documented adapters of
//! `README.md` (run_command input shape, quantum reasoning tokens) and the
//! documented known divergences are the only translations applied.

const std = @import("std");
const builtin = @import("builtin");
const toml = @import("zig_toml");
const os = @import("agent_os");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

// ------------------------------------------------------------------ tiny JSON helpers

fn parse(ar: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, ar, text, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last });
}
fn get(v: Value, k: []const u8) ?Value {
    return if (v == .object) v.object.get(k) else null;
}
fn getStr(v: Value, k: []const u8) ?[]const u8 {
    const x = get(v, k) orelse return null;
    return if (x == .string) x.string else null;
}
fn getArr(v: Value, k: []const u8) ?[]Value {
    const x = get(v, k) orelse return null;
    return if (x == .array) x.array.items else null;
}

fn writeStr(ar: Allocator, l: *std.ArrayList(u8), s: []const u8) !void {
    try l.append(ar, '"');
    for (s) |c| switch (c) {
        '"' => try l.appendSlice(ar, "\\\""),
        '\\' => try l.appendSlice(ar, "\\\\"),
        '\n' => try l.appendSlice(ar, "\\n"),
        '\r' => try l.appendSlice(ar, "\\r"),
        '\t' => try l.appendSlice(ar, "\\t"),
        0x08 => try l.appendSlice(ar, "\\b"),
        0x0c => try l.appendSlice(ar, "\\f"),
        else => if (c < 0x20) try l.print(ar, "\\u{x:0>4}", .{c}) else try l.append(ar, c),
    };
    try l.append(ar, '"');
}

/// Compact JSON, keys in order (the way Python's json.dumps(separators=…) spells it).
fn stringify(ar: Allocator, v: Value) ![]u8 {
    var l: std.ArrayList(u8) = .empty;
    try writeValue(ar, &l, v);
    return l.toOwnedSlice(ar);
}
fn writeValue(ar: Allocator, l: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .null => try l.appendSlice(ar, "null"),
        .bool => |b| try l.appendSlice(ar, if (b) "true" else "false"),
        .integer => |i| try l.print(ar, "{d}", .{i}),
        .float => |f| try l.print(ar, "{d}", .{f}),
        .number_string => |s| try l.appendSlice(ar, s),
        .string => |s| try writeStr(ar, l, s),
        .array => |a| {
            try l.append(ar, '[');
            for (a.items, 0..) |x, i| {
                if (i > 0) try l.append(ar, ',');
                try writeValue(ar, l, x);
            }
            try l.append(ar, ']');
        },
        .object => |o| {
            try l.append(ar, '{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try l.append(ar, ',');
                first = false;
                try writeStr(ar, l, e.key_ptr.*);
                try l.append(ar, ':');
                try writeValue(ar, l, e.value_ptr.*);
            }
            try l.append(ar, '}');
        },
    }
}

/// JSON values equal (key order free; numbers by value).
fn equal(a: Value, b: Value) bool {
    switch (a) {
        .object => |ao| {
            if (b != .object) return false;
            if (ao.count() != b.object.count()) return false;
            var it = ao.iterator();
            while (it.next()) |e| {
                const bv = b.object.get(e.key_ptr.*) orelse return false;
                if (!equal(e.value_ptr.*, bv)) return false;
            }
            return true;
        },
        .array => |aa| {
            if (b != .array or aa.items.len != b.array.items.len) return false;
            for (aa.items, b.array.items) |x, y| if (!equal(x, y)) return false;
            return true;
        },
        .string => |s| return b == .string and std.mem.eql(u8, s, b.string),
        .bool => |x| return b == .bool and x == b.bool,
        .null => return b == .null,
        else => {
            const x = num(a) orelse return false;
            const y = num(b) orelse return false;
            return x == y;
        },
    }
}
fn num(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

// ------------------------------------------------------------------ the masker

const Masker = struct {
    ar: Allocator,
    literals: []const [2][]const u8,
    uuids: std.StringArrayHashMapUnmanaged(usize) = .empty,
    nonces: std.StringArrayHashMapUnmanaged(usize) = .empty,
    spans: std.StringArrayHashMapUnmanaged(usize) = .empty,
    traces: std.StringArrayHashMapUnmanaged(usize) = .empty,

    fn isHex(c: u8) bool {
        return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
    }
    fn hexRun(s: []const u8, i: usize, n: usize) bool {
        if (i + n > s.len) return false;
        for (s[i .. i + n]) |c| if (!isHex(c)) return false;
        return true;
    }
    fn isUuid(s: []const u8, i: usize) bool {
        return hexRun(s, i, 8) and i + 36 <= s.len and s[i + 8] == '-' and hexRun(s, i + 9, 4) and s[i + 13] == '-' and hexRun(s, i + 14, 4) and s[i + 18] == '-' and hexRun(s, i + 19, 4) and s[i + 23] == '-' and hexRun(s, i + 24, 12);
    }

    fn number(m: *Masker, map: *std.StringArrayHashMapUnmanaged(usize), v: []const u8) !usize {
        const g = try map.getOrPut(m.ar, try m.ar.dupe(u8, v));
        if (!g.found_existing) g.value_ptr.* = map.count();
        return g.value_ptr.*;
    }

    fn text(m: *Masker, input: []const u8) ![]const u8 {
        const ar = m.ar;
        var s: []const u8 = input;
        for (m.literals) |lit| if (lit[0].len > 0) {
            s = try std.mem.replaceOwned(u8, ar, s, lit[0], lit[1]);
        };
        // uuids, xmltool nonces
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            if (isUuid(s, i)) {
                try o.print(ar, "<UUID_{d}>", .{try m.number(&m.uuids, s[i .. i + 36])});
                i += 36;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "xmltool_") and hexRun(s, i + 8, 20) and i + 29 <= s.len and s[i + 28] == '_') {
                try o.print(ar, "xmltool_<NONCE_{d}>_", .{try m.number(&m.nonces, s[i .. i + 29])});
                i += 29;
                continue;
            }
            try o.append(ar, s[i]);
            i += 1;
        }
        s = o.items;
        s = try m.keyed(s, &.{ "duration_ms", "ttft_ms", "quiet_ms", "elapsed_ms", "latency_ms", "prefill_ms", "gen_ms", "wall_ms", "started_at_ms", "ended_at_ms", "ts_ms", "time_ms", "durationMs", "ttftMs" }, "<MS>", true);
        s = try m.keyed(s, &.{ "timestamp", "lastUpdateTime", "last_update_time", "create_time", "update_time" }, "<TS_SECS>", true);
        s = try m.keyed(s, &.{ "start_time", "end_time" }, "<TS_NS>", false);
        s = try m.ids(s);
        s = try m.iso(s);
        s = try m.loopback(s);
        return s;
    }

    /// `"key": <number>` → `"key":"<PH>"`.
    fn keyed(m: *Masker, s: []const u8, keys: []const []const u8, ph: []const u8, frac: bool) ![]const u8 {
        const ar = m.ar;
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        outer: while (i < s.len) {
            if (s[i] == '"') {
                for (keys) |k| {
                    if (!std.mem.startsWith(u8, s[i + 1 ..], k) or i + 1 + k.len + 2 > s.len) continue;
                    var j = i + 1 + k.len;
                    if (s[j] != '"' or s[j + 1] != ':') continue;
                    j += 2;
                    while (j < s.len and (s[j] == ' ' or s[j] == '\t' or s[j] == '\n')) j += 1;
                    const st = j;
                    if (frac and j < s.len and s[j] == '-') j += 1;
                    const ds = j;
                    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
                    if (j == ds) continue;
                    if (frac) {
                        if (j < s.len and s[j] == '.' and j + 1 < s.len and std.ascii.isDigit(s[j + 1])) {
                            j += 1;
                            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
                        }
                        if (j < s.len and (s[j] == 'e' or s[j] == 'E')) {
                            var q = j + 1;
                            if (q < s.len and (s[q] == '+' or s[q] == '-')) q += 1;
                            if (q < s.len and std.ascii.isDigit(s[q])) {
                                while (q < s.len and std.ascii.isDigit(s[q])) q += 1;
                                j = q;
                            }
                        }
                    }
                    _ = st;
                    // zig-lens-ignore: JSON-IN-FMT both are constants of this file
                    try o.print(ar, "\"{s}\":\"{s}\"", .{ k, ph });
                    i = j;
                    continue :outer;
                }
            }
            try o.append(ar, s[i]);
            i += 1;
        }
        return o.items;
    }

    fn ids(m: *Masker, s: []const u8) ![]const u8 {
        const ar = m.ar;
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        outer: while (i < s.len) {
            inline for (.{ .{ "\"span_id\":\"", 16, "SPAN_ID" }, .{ "\"parent_span_id\":\"", 16, "SPAN_ID" }, .{ "\"trace_id\":\"", 32, "TRACE_ID" } }) |spec| {
                const pre = spec[0];
                const n = spec[1];
                if (std.mem.startsWith(u8, s[i..], pre) and hexRun(s, i + pre.len, n) and i + pre.len + n < s.len and s[i + pre.len + n] == '"') {
                    const v = s[i + pre.len .. i + pre.len + n];
                    const map = if (n == 16) &m.spans else &m.traces;
                    try o.print(ar, "{s}<{s}_{d}>\"", .{ pre, spec[2], try m.number(map, v) });
                    i += pre.len + n + 1;
                    continue :outer;
                }
            }
            try o.append(ar, s[i]);
            i += 1;
        }
        return o.items;
    }

    fn iso(m: *Masker, s: []const u8) ![]const u8 {
        const ar = m.ar;
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            // \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})
            const d = std.ascii.isDigit;
            if (i + 20 <= s.len and d(s[i]) and d(s[i + 1]) and d(s[i + 2]) and d(s[i + 3]) and s[i + 4] == '-' and d(s[i + 5]) and d(s[i + 6]) and s[i + 7] == '-' and d(s[i + 8]) and d(s[i + 9]) and s[i + 10] == 'T' and d(s[i + 11]) and d(s[i + 12]) and s[i + 13] == ':' and d(s[i + 14]) and d(s[i + 15]) and s[i + 16] == ':' and d(s[i + 17]) and d(s[i + 18])) {
                var j = i + 19;
                if (j < s.len and s[j] == '.') {
                    j += 1;
                    while (j < s.len and d(s[j])) j += 1;
                }
                if (j < s.len and s[j] == 'Z') {
                    try o.appendSlice(ar, "<TS>");
                    i = j + 1;
                    continue;
                }
                if (j + 6 <= s.len and (s[j] == '+' or s[j] == '-') and d(s[j + 1]) and d(s[j + 2]) and s[j + 3] == ':' and d(s[j + 4]) and d(s[j + 5])) {
                    try o.appendSlice(ar, "<TS>");
                    i = j + 6;
                    continue;
                }
            }
            try o.append(ar, s[i]);
            i += 1;
        }
        return o.items;
    }

    fn loopback(m: *Masker, s: []const u8) ![]const u8 {
        const ar = m.ar;
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            if (std.mem.startsWith(u8, s[i..], "127.0.0.1:")) {
                var j = i + 10;
                while (j < s.len and j - (i + 10) < 5 and std.ascii.isDigit(s[j])) j += 1;
                if (j - (i + 10) >= 2) {
                    try o.appendSlice(ar, "127.0.0.1:<PORT>");
                    i = j;
                    continue;
                }
            }
            try o.append(ar, s[i]);
            i += 1;
        }
        return o.items;
    }
};

// ------------------------------------------------------------------ the scripted provider

const Chunk = struct { after_ms: u64, text: ?[]const u8, hold: bool };
const Response = struct { status: u16, reason: []const u8, headers: []const [2][]const u8, chunks: []const Chunk, aborted: bool };
const Matcher = struct { method: ?[]const u8, path: ?[]const u8, prefix: ?[]const u8, contains: ?[]const u8 };
const Side = struct { m: Matcher, r: Response };

const Recorded = struct { seq: usize, method: []const u8, path: []const u8, headers: []const [2][]const u8, body: []const u8, served_by: []const u8 };

const Conn = struct {
    fd: os.fd_t,
    in: std.ArrayList(u8) = .empty,
    resp: ?Response = null,
    seq: usize = 0,
    chunk: usize = 0,
    due_ns: u64 = 0,
    holding: bool = false,
    head_sent: bool = false,
    closed: bool = false,
};

const Server = struct {
    ar: Allocator,
    listener: os.Listener,
    main: Matcher,
    side: []const Side,
    responses: []const Response,
    main_index: usize = 0,
    seq: usize = 0,
    conns: std.ArrayList(*Conn) = .empty,
    recorded: std.ArrayList(Recorded) = .empty,
    triggers_fd: os.fd_t,
    unanswered: usize = 0,

    fn trigger(s: *Server, line: []const u8) void {
        os.writeAll(s.triggers_fd, line) catch {};
        os.writeAll(s.triggers_fd, "\n") catch {};
    }

    fn matches(m: Matcher, method: []const u8, path: []const u8) bool {
        if (m.method) |x| if (!std.mem.eql(u8, x, method)) return false;
        const bare = path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
        if (m.path) |x| if (!std.mem.eql(u8, x, bare)) return false;
        if (m.prefix) |x| if (!std.mem.startsWith(u8, path, x)) return false;
        if (m.contains) |x| if (std.mem.indexOf(u8, path, x) == null) return false;
        return true;
    }

    fn pick(s: *Server, method: []const u8, path: []const u8) struct { []const u8, Response } {
        for (s.side) |sd| if (matches(sd.m, method, path)) return .{ "side", sd.r };
        if (matches(s.main, method, path)) {
            if (s.main_index < s.responses.len) {
                const r = s.responses[s.main_index];
                s.main_index += 1;
                return .{ std.fmt.allocPrint(s.ar, "main#{d}", .{s.main_index}) catch "main", r };
            }
            s.unanswered += 1;
            return .{ "exhausted", .{ .status = 500, .reason = "Internal Server Error", .headers = &.{.{ "content-type", "text/plain" }}, .chunks = &.{.{ .after_ms = 0, .text = "fake provider: script exhausted", .hold = false }}, .aborted = false } };
        }
        s.unanswered += 1;
        return .{ "unmatched", .{ .status = 404, .reason = "Not Found", .headers = &.{.{ "content-type", "text/plain" }}, .chunks = &.{.{ .after_ms = 0, .text = "fake provider: no rule for this request", .hold = false }}, .aborted = false } };
    }

    fn closeConn(s: *Server, c: *Conn) void {
        if (c.closed) return;
        c.closed = true;
        os.close(c.fd);
        if (c.resp != null) s.trigger(std.fmt.allocPrint(s.ar, "closed {d}", .{c.seq}) catch "closed");
        c.resp = null;
    }

    /// Parse a complete request from the buffer, if any.
    fn takeRequest(s: *Server, c: *Conn, now: u64) !void {
        const end = std.mem.indexOf(u8, c.in.items, "\r\n\r\n") orelse return;
        const head = c.in.items[0..end];
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const req_line = lines.next() orelse return;
        var parts = std.mem.splitScalar(u8, req_line, ' ');
        const method = try s.ar.dupe(u8, parts.next() orelse "");
        const path = try s.ar.dupe(u8, parts.next() orelse "");
        var headers: std.ArrayList([2][]const u8) = .empty;
        var clen: usize = 0;
        while (lines.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const name = try std.ascii.allocLowerString(s.ar, std.mem.trim(u8, l[0..colon], " "));
            const value = try s.ar.dupe(u8, std.mem.trim(u8, l[colon + 1 ..], " "));
            if (std.mem.eql(u8, name, "content-length")) clen = std.fmt.parseInt(usize, value, 10) catch 0;
            try headers.append(s.ar, .{ name, value });
        }
        if (c.in.items.len < end + 4 + clen) return;
        const body = try s.ar.dupe(u8, c.in.items[end + 4 .. end + 4 + clen]);
        const rest = c.in.items[end + 4 + clen ..];
        std.mem.copyForwards(u8, c.in.items[0..rest.len], rest);
        c.in.shrinkRetainingCapacity(rest.len);
        s.seq += 1;
        const picked = s.pick(method, path);
        try s.recorded.append(s.ar, .{ .seq = s.seq, .method = method, .path = path, .headers = headers.items, .body = body, .served_by = picked[0] });
        s.trigger(try std.fmt.allocPrint(s.ar, "request {d} {s} {s}", .{ s.seq, picked[0], path }));
        c.resp = picked[1];
        c.seq = s.seq;
        c.chunk = 0;
        c.head_sent = false;
        c.holding = false;
        c.due_ns = now;
    }

    fn send(c: *Conn, bytes: []const u8) bool {
        os.writeAll(c.fd, bytes) catch return false;
        return true;
    }

    /// Advance a connection's response as far as its timing allows.
    fn pump(s: *Server, c: *Conn, now: u64) !void {
        const r = c.resp orelse return;
        if (!c.head_sent) {
            var h: std.ArrayList(u8) = .empty;
            try h.print(s.ar, "HTTP/1.1 {d} {s}\r\n", .{ r.status, r.reason });
            for (r.headers) |kv| try h.print(s.ar, "{s}: {s}\r\n", .{ kv[0], kv[1] });
            try h.appendSlice(s.ar, "transfer-encoding: chunked\r\n\r\n");
            if (!send(c, h.items)) return s.closeConn(c);
            c.head_sent = true;
            if (r.chunks.len > 0) c.due_ns = now + r.chunks[0].after_ms * std.time.ns_per_ms;
        }
        while (c.chunk < r.chunks.len) {
            if (c.holding) return;
            if (now < c.due_ns) return;
            const ch = r.chunks[c.chunk];
            if (ch.hold) {
                c.holding = true;
                s.trigger(try std.fmt.allocPrint(s.ar, "hold {d} {d}", .{ c.seq, c.chunk }));
                return;
            }
            const t = ch.text orelse "";
            var frame: std.ArrayList(u8) = .empty;
            try frame.print(s.ar, "{x}\r\n", .{t.len});
            try frame.appendSlice(s.ar, t);
            try frame.appendSlice(s.ar, "\r\n");
            if (!send(c, frame.items)) return s.closeConn(c);
            s.trigger(try std.fmt.allocPrint(s.ar, "chunk {d} {d}", .{ c.seq, c.chunk }));
            c.chunk += 1;
            if (c.chunk < r.chunks.len) c.due_ns = now + r.chunks[c.chunk].after_ms * std.time.ns_per_ms;
        }
        if (r.aborted) {
            os.shutdownBoth(c.fd);
            return s.closeConn(c);
        }
        if (!send(c, "0\r\n\r\n")) return s.closeConn(c);
        c.resp = null;
    }

    fn busy(s: *Server) bool {
        for (s.conns.items) |c| if (!c.closed and c.resp != null and !c.holding) return true;
        return false;
    }

    /// One turn of the loop: accept, read, respond. `wait_ms` bounds the poll.
    fn step(s: *Server, wait_ms: i32) !void {
        const now = os.monotonicNs();
        var fds: std.ArrayList(os.pollfd) = .empty;
        try fds.append(s.ar, .{ .fd = s.listener.fd, .events = os.POLL.IN, .revents = 0 });
        var wait = wait_ms;
        for (s.conns.items) |c| {
            if (c.closed) continue;
            try fds.append(s.ar, .{ .fd = c.fd, .events = os.POLL.IN, .revents = 0 });
            if (c.resp != null and !c.holding) {
                const left: i64 = @divTrunc(@as(i64, @intCast(c.due_ns)) - @as(i64, @intCast(now)), std.time.ns_per_ms);
                wait = @intCast(@max(0, @min(wait, left)));
            }
        }
        _ = os.poll(fds.items, wait) catch 0;
        if (fds.items[0].revents != 0) {
            if (os.accept(s.listener.fd)) |fd| {
                const c = try s.ar.create(Conn);
                c.* = .{ .fd = fd };
                try s.conns.append(s.ar, c);
            } else |_| {}
        }
        var k: usize = 1;
        for (s.conns.items) |c| {
            if (c.closed) continue;
            if (k < fds.items.len and fds.items[k].fd == c.fd) {
                const pf = fds.items[k];
                k += 1;
                if (pf.revents != 0) {
                    var buf: [16384]u8 = undefined;
                    const n = os.read(c.fd, &buf) catch 0;
                    if (n == 0) {
                        s.closeConn(c);
                        continue;
                    }
                    if (!c.holding) try c.in.appendSlice(s.ar, buf[0..n]);
                }
            }
            if (c.resp == null) try s.takeRequest(c, os.monotonicNs());
            if (c.resp != null) try s.pump(c, os.monotonicNs());
            if (c.resp == null and c.in.items.len > 0) try s.takeRequest(c, os.monotonicNs());
        }
    }
};

fn parseResponse(ar: Allocator, v: Value) !Response {
    var headers: std.ArrayList([2][]const u8) = .empty;
    if (getArr(v, "headers")) |hs| for (hs) |h| {
        if (h != .array or h.array.items.len != 2) continue;
        try headers.append(ar, .{ h.array.items[0].string, h.array.items[1].string });
    };
    var chunks: std.ArrayList(Chunk) = .empty;
    if (getArr(v, "chunks")) |cs| for (cs) |c| {
        const after: u64 = if (get(c, "after_ms")) |x| @intCast(@as(i64, if (x == .integer) x.integer else 0)) else 0;
        if (get(c, "hold") != null) {
            try chunks.append(ar, .{ .after_ms = after, .text = null, .hold = true });
        } else if (getStr(c, "text")) |t| {
            try chunks.append(ar, .{ .after_ms = after, .text = t, .hold = false });
        } else if (get(c, "sse")) |x| {
            try chunks.append(ar, .{ .after_ms = after, .text = try std.fmt.allocPrint(ar, "data: {s}\n\n", .{try stringify(ar, x)}), .hold = false });
        } else if (getStr(c, "sse_raw")) |x| {
            try chunks.append(ar, .{ .after_ms = after, .text = try std.fmt.allocPrint(ar, "data: {s}\n\n", .{x}), .hold = false });
        }
    };
    const aborted = if (get(v, "aborted")) |x| x == .bool and x.bool else if (get(v, "abort_after_chunks")) |x| x == .bool and x.bool else false;
    return .{
        .status = @intCast(if (get(v, "status")) |x| x.integer else 200),
        .reason = getStr(v, "reason") orelse "OK",
        .headers = headers.items,
        .chunks = chunks.items,
        .aborted = aborted,
    };
}

fn parseMatcher(v: Value) Matcher {
    return .{ .method = getStr(v, "method"), .path = getStr(v, "path"), .prefix = getStr(v, "path_prefix"), .contains = getStr(v, "path_contains") };
}

// ------------------------------------------------------------------ the run_command adapter

const Adapt = struct { scenario: []const u8, id: []const u8, command: []const u8, v1: []const u8 };
const adapters = [_]Adapt{
    .{ .scenario = "builtins_tour", .id = "call_09", .command = "echo hello | tr a-z A-Z", .v1 = "{\"pipeline\":[[\"echo\",\"hello\"],[\"tr\",\"a-z\",\"A-Z\"]]}" },
    .{ .scenario = "builtins_tour", .id = "call_10", .command = "cat missing.txt", .v1 = "{\"argv\":[\"cat\",\"missing.txt\"]}" },
    .{ .scenario = "builtins_tour", .id = "call_11", .command = "sleep 1", .v1 = "{\"argv\":[\"sleep\",\"1\"]}" },
    .{ .scenario = "builtins_tour", .id = "call_12", .command = "cat docs/a.md", .v1 = "{\"argv\":[\"cat\",\"docs/a.md\"]}" },
    .{ .scenario = "approval_allow", .id = "call_r", .command = "python3 -c 'print(1)'", .v1 = "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}" },
    .{ .scenario = "approval_deny", .id = "call_r", .command = "python3 -c 'print(1)'", .v1 = "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}" },
    .{ .scenario = "tier_change_mid_turn", .id = "call_a", .command = "python3 -c 'print(1)'", .v1 = "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}" },
    .{ .scenario = "tier_change_mid_turn", .id = "call_b", .command = "python3 -c 'print(2)'", .v1 = "{\"argv\":[\"python3\",\"-c\",\"print(2)\"]}" },
    .{ .scenario = "approval_tier_auto", .id = "call_r", .command = "mkdir out", .v1 = "{\"argv\":[\"mkdir\",\"out\"]}" },
};

fn adaptFor(scenario: []const u8, id: []const u8) ?Adapt {
    for (adapters) |a| if (std.mem.eql(u8, a.scenario, scenario) and std.mem.eql(u8, a.id, id)) return a;
    return null;
}

/// Serve adapted calls with the v1 input as one arguments fragment.
fn adaptResponse(ar: Allocator, scenario: []const u8, r: Response) !Response {
    var adapted_ix = std.AutoHashMap(i64, void).init(ar);
    var chunks: std.ArrayList(Chunk) = .empty;
    var touched = false;
    for (r.chunks) |c| {
        const t = c.text orelse {
            try chunks.append(ar, c);
            continue;
        };
        if (!std.mem.startsWith(u8, t, "data: ") or std.mem.indexOf(u8, t, "tool_calls") == null) {
            try chunks.append(ar, c);
            continue;
        }
        const data = std.mem.trim(u8, t["data: ".len..], "\r\n ");
        var v = parse(ar, data) catch {
            try chunks.append(ar, c);
            continue;
        };
        var changed = false;
        if (getArr(v, "choices")) |chs| for (chs) |*ch| {
            const delta = get(ch.*, "delta") orelse continue;
            const calls = getArr(delta, "tool_calls") orelse continue;
            for (calls) |*tc| {
                const ix: i64 = if (get(tc.*, "index")) |x| x.integer else 0;
                if (getStr(tc.*, "id")) |id| if (adaptFor(scenario, id)) |ad| {
                    try adapted_ix.put(ix, {});
                    if (get(tc.*, "function")) |f| {
                        var fo = f.object;
                        try putStr(ar, &fo, "arguments", ad.v1);
                        try putVal(ar, &tc.object, "function", .{ .object = fo });
                    }
                    changed = true;
                    continue;
                };
                if (adapted_ix.contains(ix) and getStr(tc.*, "id") == null) {
                    if (get(tc.*, "function")) |f| {
                        var fo = f.object;
                        try putStr(ar, &fo, "arguments", "");
                        try putVal(ar, &tc.object, "function", .{ .object = fo });
                    }
                    changed = true;
                }
            }
        };
        if (changed) {
            touched = true;
            try chunks.append(ar, .{ .after_ms = c.after_ms, .text = try std.fmt.allocPrint(ar, "data: {s}\n\n", .{try stringify(ar, v)}), .hold = false });
        } else try chunks.append(ar, c);
        _ = &v;
    }
    if (!touched) return r;
    var out = r;
    out.chunks = chunks.items;
    return out;
}

const managed_map = @hasField(std.json.ObjectMap, "allocator");
fn putVal(ar: Allocator, m: *std.json.ObjectMap, k: []const u8, v: Value) !void {
    if (managed_map) try m.put(k, v) else try m.put(ar, k, v);
}
fn putStr(ar: Allocator, m: *std.json.ObjectMap, k: []const u8, v: []const u8) !void {
    try putVal(ar, m, k, .{ .string = v });
}

// ------------------------------------------------------------------ files and dirs

fn readAll(ar: Allocator, path: []const u8) ![]u8 {
    return os.readFile(ar, try ar.dupeSentinel(u8, path, 0), 64 << 20);
}

fn exists(ar: Allocator, path: []const u8) bool {
    const z = ar.dupeSentinel(u8, path, 0) catch return false;
    _ = os.fstatat(os.AT_FDCWD, z, true) catch return false;
    return true;
}

pub fn mkdirP(ar: Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            os.mkdirat(os.AT_FDCWD, try ar.dupeSentinel(u8, path[0..i], 0), 0o755) catch |e| if (e != error.EXIST) return e;
        }
    }
}

fn copyTree(ar: Allocator, from: []const u8, to: []const u8) !void {
    const entries = os.listDir(ar, try ar.dupeSentinel(u8, from, 0)) catch return;
    for (entries) |e| {
        const a = try std.fmt.allocPrint(ar, "{s}/{s}", .{ from, e.name });
        const b = try std.fmt.allocPrint(ar, "{s}/{s}", .{ to, e.name });
        if (e.kind == .dir) {
            try mkdirP(ar, b);
            try copyTree(ar, a, b);
        } else if (e.kind == .file) {
            try os.writeFile(try ar.dupeSentinel(u8, b, 0), try readAll(ar, a), false);
        }
    }
}

/// A program's path, for a child that starts in another directory.
fn absolute(ar: Allocator, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '/') return path;
    var buf: [4096]u8 = undefined;
    return std.fmt.allocPrint(ar, "{s}/{s}", .{ try os.getcwd(&buf), path });
}

fn canonical(ar: Allocator, path: []const u8) ![]const u8 {
    // walk symlinks (macOS /var → /private/var)
    var cur: []const u8 = path;
    var hops: usize = 0;
    while (hops < 40) : (hops += 1) {
        var changed = false;
        var acc: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, cur, '/');
        _ = it.next();
        var rest_start: usize = 1;
        while (it.next()) |comp| {
            rest_start += comp.len + 1;
            if (comp.len == 0) continue;
            try acc.append(ar, '/');
            try acc.appendSlice(ar, comp);
            const z = try ar.dupeSentinel(u8, acc.items, 0);
            const st = os.fstatat(os.AT_FDCWD, z, false) catch break;
            if (st.kind == .symlink) {
                var lb: [4096]u8 = undefined;
                const target = try os.readlinkat(os.AT_FDCWD, z, &lb);
                const parent = acc.items[0 .. std.mem.lastIndexOfScalar(u8, acc.items, '/') orelse 0];
                const base = if (target.len > 0 and target[0] == '/') try ar.dupe(u8, target) else try std.fmt.allocPrint(ar, "{s}/{s}", .{ parent, target });
                const rest = if (rest_start <= cur.len) cur[@min(cur.len, rest_start - 1)..] else "";
                cur = try std.fmt.allocPrint(ar, "{s}{s}", .{ base, rest });
                changed = true;
                break;
            }
        }
        if (!changed) return cur;
    }
    return cur;
}

// ------------------------------------------------------------------ one scenario

/// Runs the CLI in a forked copy of this process instead of exec'ing `cli`:
/// argv (argv[0] included) and the environment, returns the exit code.
pub const InProcess = *const fn (ar: Allocator, argv: []const []const u8, env: []const [2][]const u8) u8;

pub const Opts = struct {
    scenarios: []const u8,
    cli: []const u8,
    ffi_driver: ?[]const u8,
    keep: bool,
    tmp: []const u8,
    verbose: bool,
    in_process: ?InProcess = null,
    run_timeout_s: u64 = 120,
};

const Candidate = struct { events: []const []const u8, stdout: []const u8, exit: u8, adk: [3]?[]const u8 = .{ null, null, null } };

pub const Outcome = struct { pass: bool, notes: std.ArrayList([]const u8) = .empty };

fn note(ar: Allocator, o: *Outcome, comptime fmt: []const u8, args: anytype) void {
    o.pass = false;
    if (o.notes.items.len < 12) o.notes.append(ar, std.fmt.allocPrint(ar, fmt, args) catch "?") catch {};
}

fn expandAll(ar: Allocator, s: []const u8, subst: []const [2][]const u8) ![]const u8 {
    var cur = s;
    for (subst) |kv| cur = try std.mem.replaceOwned(u8, ar, cur, kv[0], kv[1]);
    return cur;
}

/// Spawn the candidate and serve until it exits.
fn runChild(ar: Allocator, opts: Opts, srv: *Server, argv: []const []const u8, env: []const []const u8, cwd: []const u8, stdout_path: []const u8, stderr_path: []const u8) !u8 {
    var av: std.ArrayList(?[*:0]const u8) = .empty;
    for (argv) |a| try av.append(ar, try ar.dupeSentinel(u8, a, 0));
    try av.append(ar, null);
    var ev: std.ArrayList(?[*:0]const u8) = .empty;
    for (env) |e| try ev.append(ar, try ar.dupeSentinel(u8, e, 0));
    try ev.append(ar, null);
    const out = try os.openat(os.AT_FDCWD, try ar.dupeSentinel(u8, stdout_path, 0), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer os.close(out);
    const err = try os.openat(os.AT_FDCWD, try ar.dupeSentinel(u8, stderr_path, 0), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer os.close(err);
    const devnull = try os.openat(os.AT_FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer os.close(devnull);
    const cwd_z = try ar.dupeSentinel(u8, cwd, 0);
    const pid = if (opts.in_process != null and std.mem.eql(u8, argv[0], opts.cli)) blk: {
        const p = try os.forkChild(cwd_z, devnull, out, err);
        if (p == 0) {
            var pairs: std.ArrayList([2][]const u8) = .empty;
            for (env) |e| {
                const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
                pairs.append(ar, .{ e[0..eq], e[eq + 1 ..] }) catch os.exitNow(125);
            }
            os.exitNow(opts.in_process.?(ar, argv, pairs.items));
        }
        break :blk p;
    } else try os.spawn(.{ .argv = @ptrCast(av.items.ptr), .envp = @ptrCast(ev.items.ptr), .cwd = cwd_z, .stdin = devnull, .stdout = out, .stderr = err });
    const start = os.monotonicNs();
    var status: ?os.Status = null;
    while (true) {
        try srv.step(10);
        if (status == null) status = os.waitpid(pid, true) catch .{ .signaled = 0 };
        if (status != null and !srv.busy()) break;
        if (os.monotonicNs() - start > opts.run_timeout_s * std.time.ns_per_s) {
            os.killGroup(pid);
            os.killPid(pid);
            _ = os.waitpid(pid, false) catch {};
            return 124;
        }
    }
    // drop the candidate's connections
    for (srv.conns.items) |c| if (!c.closed) {
        c.resp = null;
        srv.closeConn(c);
    };
    return switch (status.?) {
        .exited => |c| c,
        .signaled => 128,
    };
}

fn eventLines(ar: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (l.len > 0) try out.append(ar, l);
    return out.toOwnedSlice(ar);
}

/// The comparator's normalisations (README "What a conforming implementation must match" 2).
fn normalizeEvents(ar: Allocator, scenario: []const u8, lines: []const []const u8, golden: bool) ![]const []const u8 {
    var parsed: std.ArrayList(Value) = .empty;
    for (lines) |l| try parsed.append(ar, parse(ar, l) catch .null);
    // the last tool_input_progress per id
    var last_progress = std.StringHashMap(usize).init(ar);
    for (parsed.items, 0..) |v, i| if (std.mem.eql(u8, getStr(v, "type") orelse "", "tool_input_progress")) try last_progress.put(getStr(v, "id") orelse "", i);
    var out: std.ArrayList([]const u8) = .empty;
    var last_start: ?[]const u8 = null;
    for (parsed.items, 0..) |v, i| {
        const ty = getStr(v, "type") orelse "";
        var line = lines[i];
        if (std.mem.eql(u8, ty, "generating")) continue;
        if (std.mem.eql(u8, ty, "tool_input_progress")) {
            const id = getStr(v, "id") orelse "";
            if (adaptFor(scenario, id) != null) continue;
            if (last_progress.get(id).? != i) continue;
        }
        if (std.mem.eql(u8, ty, "tool_start")) {
            const id = getStr(v, "id") orelse "";
            if (last_start) |ls| if (std.mem.eql(u8, ls, id)) continue;
            last_start = id;
        }
        if (std.mem.eql(u8, ty, "compaction") or std.mem.eql(u8, ty, "tool_results_cleared")) {
            var o = v.object;
            try putVal(ar, &o, "tokens_before", .{ .integer = 0 });
            try putVal(ar, &o, "tokens_after", .{ .integer = 0 });
            line = try stringify(ar, .{ .object = o });
        }
        if (golden and (std.mem.eql(u8, ty, "tool_executing") or std.mem.eql(u8, ty, "action_staged"))) {
            const id = getStr(v, "id") orelse "";
            if (adaptFor(scenario, id)) |ad| {
                const recorded = try std.mem.concat(ar, u8, &.{ "\"input\":{\"command\":", try stringify(ar, .{ .string = ad.command }), "}" });
                line = try std.mem.replaceOwned(u8, ar, line, recorded, try std.mem.concat(ar, u8, &.{ "\"input\":", ad.v1 }));
            }
        }
        try out.append(ar, line);
    }
    return out.toOwnedSlice(ar);
}

const allowlist_tail = " — an operator extends the list with `extra_allow` under `[agent.exec]` in their own config.toml ($BATON_HOME/config.toml); a project's copy does not grant it, and is not yours to write. This is direct exec, not a shell, so a wrapper or builtin (`env VAR=x cmd`, `which`, `for`, `xargs`) is not a way round it";

/// Known divergences (README table): applied to the golden side only.
fn goldenText(ar: Allocator, scenario: []const u8, kind: enum { events, result, body }, s: []const u8) ![]const u8 {
    var t = s;
    // The list of tools for an unknown name has this runtime's own at its end.
    if (std.mem.eql(u8, scenario, "tool_error")) t = try std.mem.replaceOwned(u8, ar, t, "glob, grep, list_dir.", "glob, grep, list_dir, " ++ own_tools[0] ++ ", " ++ own_tools[1] ++ ", " ++ own_tools[2] ++ ".");
    if (std.mem.eql(u8, scenario, "builtins_tour")) t = try std.mem.replaceOwned(u8, ar, t, allowlist_tail, "");
    if (std.mem.eql(u8, scenario, "quantum_plain_text")) {
        if (kind == .events) {
            t = try std.mem.replaceOwned(u8, ar, t, "\"tokens_out\":3,", "\"tokens_out\":7,");
            t = try std.mem.replaceOwned(u8, ar, t, "\"output_tokens\":3,", "\"output_tokens\":7,");
        }
        if (kind == .result) t = try std.mem.replaceOwned(u8, ar, t, "\"output\":3,", "\"output\":7,");
    }
    if (std.mem.startsWith(u8, scenario, "gemini_") and kind == .result)
        t = try std.mem.replaceOwned(u8, ar, t, "\"backend\":\"vertex\",\"provider\":\"vertex\"", "\"backend\":\"gemini\",\"provider\":\"gemini\"");
    return t;
}

fn compareLines(ar: Allocator, o: *Outcome, what: []const u8, want: []const []const u8, got: []const []const u8) void {
    const n = @max(want.len, got.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const w = if (i < want.len) want[i] else "<missing>";
        const g = if (i < got.len) got[i] else "<missing>";
        if (!std.mem.eql(u8, w, g)) {
            note(ar, o, "{s} line {d}:\n      want {s}\n      got  {s}", .{ what, i + 1, w[0..@min(w.len, 900)], g[0..@min(g.len, 900)] });
            return;
        }
    }
}

/// Compare a candidate model request body with the golden one.
fn compareBody(ar: Allocator, o: *Outcome, scenario: []const u8, k: usize, want_text: []const u8, got_text: []const u8) !void {
    const want0 = parse(ar, try goldenText(ar, scenario, .body, want_text)) catch return note(ar, o, "request main#{d}: golden body unparsable", .{k});
    const got = parse(ar, got_text) catch return note(ar, o, "request main#{d}: candidate body is not JSON", .{k});
    const want = want0;
    // the run_command adapter, in reverse: replayed arguments carry the v1 input
    if (getArr(want, "messages")) |msgs| for (msgs) |*m| {
        const calls = getArr(m.*, "tool_calls") orelse continue;
        for (calls) |*tc| {
            const id = getStr(tc.*, "id") orelse continue;
            const ad = adaptFor(scenario, id) orelse continue;
            if (get(tc.*, "function")) |f| {
                var fo = f.object;
                try putStr(ar, &fo, "arguments", ad.v1);
                try putVal(ar, &tc.object, "function", .{ .object = fo });
            }
        }
    };
    var wo = want.object;
    var go = got.object;
    // tools: names in order and schemas; descriptions are spec-11's, not compared
    const wt = wo.get("tools");
    const gt = go.get("tools");
    if ((wt == null) != (gt == null)) return note(ar, o, "request main#{d}: tools present {} vs {}", .{ k, wt != null, gt != null });
    if (wt) |wtools| {
        const a = toolList(ar, wtools);
        const b = withoutOwnTools(toolList(ar, gt.?)) orelse return note(ar, o, "request main#{d}: only some of this runtime's own tools are offered", .{k});
        if (a.len != b.len) return note(ar, o, "request main#{d}: {d} tools vs {d}", .{ k, a.len, b.len });
        for (a, b) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name)) return note(ar, o, "request main#{d}: tool {s} vs {s}", .{ k, x.name, y.name });
            if (std.mem.eql(u8, x.name, "run_command")) continue;
            if (!equal(x.schema, try withoutOwn(ar, x.name, y.schema))) return note(ar, o, "request main#{d}: schema of {s} differs", .{ k, x.name });
        }
        _ = wo.orderedRemove("tools");
        _ = go.orderedRemove("tools");
    }
    if (!equal(.{ .object = wo }, .{ .object = go })) {
        note(ar, o, "request main#{d} body differs:\n      want {s}\n      got  {s}", .{ k, (try stringify(ar, .{ .object = wo }))[0..@min(1500, (try stringify(ar, .{ .object = wo })).len)], (try stringify(ar, .{ .object = go }))[0..@min(1500, (try stringify(ar, .{ .object = go })).len)] });
    }
}

const ToolEntry = struct { name: []const u8, schema: Value };

/// Options that this runtime's tools have and the recorded runtime's had not. Each has to be offered exactly so, and is
/// then left out of the comparison; anything else that differs is an error.
const own_options = [_]struct { tool: []const u8, option: []const u8, kind: []const u8 }{
    .{ .tool = "grep", .option = "regex", .kind = "boolean" },
};

/// Tools that the recorded runtime had not. All are offered, or none where the run names its tools;
/// they are then left out.
const own_tools = [_][]const u8{ "outline", "web_page", "helper" };

fn withoutOwnTools(list: []ToolEntry) ?[]const ToolEntry {
    if (list.len == 0) return list;
    var n: usize = 0;
    for (list) |t| {
        const own = for (own_tools) |name| {
            if (std.mem.eql(u8, name, t.name)) break true;
        } else false;
        if (own) continue;
        list[n] = t;
        n += 1;
    }
    // A host of the C interface has helpers only when it names a program for them.
    return if (list.len == n or list.len - n == own_tools.len or list.len - n == own_tools.len - 1) list[0..n] else null;
}

fn withoutOwn(ar: Allocator, tool: []const u8, schema: Value) !Value {
    for (own_options) |own| {
        if (!std.mem.eql(u8, own.tool, tool)) continue;
        const props = get(schema, "properties") orelse return schema;
        const option = get(props, own.option) orelse return .null;
        if (!std.mem.eql(u8, getStr(option, "type") orelse "", own.kind)) return .null;
        var p = try props.object.clone(ar);
        _ = p.orderedRemove(own.option);
        var s = try schema.object.clone(ar);
        try putVal(ar, &s, "properties", .{ .object = p });
        return .{ .object = s };
    }
    return schema;
}

fn toolList(ar: Allocator, v: Value) []ToolEntry {
    var out: std.ArrayList(ToolEntry) = .empty;
    if (v == .array) for (v.array.items) |t| {
        if (get(t, "function")) |f| {
            out.append(ar, .{ .name = getStr(f, "name") orelse "", .schema = get(f, "parameters") orelse .null }) catch {};
        } else if (getArr(t, "functionDeclarations")) |fds| {
            for (fds) |fd| out.append(ar, .{ .name = getStr(fd, "name") orelse "", .schema = get(fd, "parametersJsonSchema") orelse .null }) catch {};
        } else {
            out.append(ar, .{ .name = getStr(t, "name") orelse "", .schema = get(t, "parameters") orelse get(t, "input_schema") orelse .null }) catch {};
        }
    };
    return out.items;
}

fn hasHeader(hs: []const [2][]const u8, name: []const u8) ?[]const u8 {
    for (hs) |h| if (std.ascii.eqlIgnoreCase(h[0], name)) return h[1];
    return null;
}

const proxy_env = [_][]const u8{ "HTTP_PROXY=http://127.0.0.1:9", "HTTPS_PROXY=http://127.0.0.1:9", "ALL_PROXY=http://127.0.0.1:9", "NO_PROXY=127.0.0.1,localhost" };

/// Loopback-only guard: every http(s) URL the candidate is handed must be this server.
fn guardLoopback(argv: []const []const u8, env: []const []const u8, extra: []const u8, port: u16) ?[]const u8 {
    var buf: [32]u8 = undefined;
    const mine = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return "port";
    const texts = [_][]const []const u8{ argv, env };
    for (texts) |list| for (list) |s| {
        if (!urlsOk(s, mine)) return s;
    };
    if (!urlsOk(extra, mine)) return "ffi config";
    return null;
}

fn urlsOk(s: []const u8, mine: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "://")) |at| {
        const host_start = at + 3;
        var end = host_start;
        while (end < s.len and s[end] != '/' and s[end] != '"' and s[end] != ' ' and s[end] != ',') end += 1;
        const host = s[host_start..end];
        if (!std.mem.eql(u8, host, mine) and !std.mem.eql(u8, host, "127.0.0.1:9")) return false;
        i = end;
    }
    return true;
}

pub fn runScenario(gpa: Allocator, opts: Opts, name: []const u8) !Outcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    // the arena outlives the outcome notes; freed by the process
    const ar = arena_state.allocator();
    var o: Outcome = .{ .pass = true };
    const sdir = try std.fmt.allocPrint(ar, "{s}/{s}", .{ opts.scenarios, name });
    const scenario = try parse(ar, try readAll(ar, try std.fmt.allocPrint(ar, "{s}/scenario.json", .{sdir})));
    const script = try parse(ar, try readAll(ar, try std.fmt.allocPrint(ar, "{s}/script.json", .{sdir})));
    const runjson = try parse(ar, try readAll(ar, try std.fmt.allocPrint(ar, "{s}/run.json", .{sdir})));

    // scratch dirs
    var rnd: [8]u8 = undefined;
    os.randomBytes(&rnd);
    const root0 = try std.fmt.allocPrint(ar, "{s}/zab-replay-{s}-{s}", .{ opts.tmp, name, std.fmt.bytesToHex(rnd, .lower) });
    try mkdirP(ar, root0);
    const root = try canonical(ar, root0);
    const home = try std.fmt.allocPrint(ar, "{s}/home", .{root});
    const baton = try std.fmt.allocPrint(ar, "{s}/baton-home", .{root});
    const work = try std.fmt.allocPrint(ar, "{s}/work", .{root});
    const raw = try std.fmt.allocPrint(ar, "{s}/raw", .{root});
    for ([_][]const u8{ home, baton, work, raw, try std.fmt.allocPrint(ar, "{s}/tmp", .{root}) }) |d| try mkdirP(ar, d);
    const fixtures = try std.fmt.allocPrint(ar, "{s}/fixtures", .{sdir});
    if (exists(ar, fixtures)) try copyTree(ar, fixtures, work);

    // the provider: main responses as recorded (exact bytes), side rules from the script
    const listener = try os.listenLoopback();
    defer os.close(listener.fd);
    const port = listener.port;
    var main_resps: std.ArrayList(Response) = .empty;
    var golden_reqs: std.ArrayList(struct { k: usize, body: []const u8, headers: []const [2][]const u8 }) = .empty;
    const ex_dir = try std.fmt.allocPrint(ar, "{s}/exchanges", .{sdir});
    var seq: usize = 1;
    while (true) : (seq += 1) {
        const rq_path = try std.fmt.allocPrint(ar, "{s}/{d:0>3}.request.json", .{ ex_dir, seq });
        if (!exists(ar, rq_path)) break;
        const rq = try parse(ar, try readAll(ar, rq_path));
        const by = getStr(rq, "served_by") orelse "";
        if (!std.mem.startsWith(u8, by, "main#")) continue;
        const k = try std.fmt.parseInt(usize, by[5..], 10);
        const rs = try parse(ar, try readAll(ar, try std.fmt.allocPrint(ar, "{s}/{d:0>3}.response.json", .{ ex_dir, seq })));
        try main_resps.append(ar, try adaptResponse(ar, name, try parseResponse(ar, rs)));
        const body_path = try std.fmt.allocPrint(ar, "{s}/{d:0>3}.request.body", .{ ex_dir, seq });
        var hs: std.ArrayList([2][]const u8) = .empty;
        if (getArr(rq, "headers")) |hh| for (hh) |h| try hs.append(ar, .{ h.array.items[0].string, h.array.items[1].string });
        try golden_reqs.append(ar, .{ .k = k, .body = if (exists(ar, body_path)) try readAll(ar, body_path) else "", .headers = hs.items });
    }
    var sides: std.ArrayList(Side) = .empty;
    if (getArr(script, "side")) |ss| for (ss) |sd| try sides.append(ar, .{ .m = parseMatcher(get(sd, "match").?), .r = try parseResponse(ar, get(sd, "response").?) });
    const triggers_path = try std.fmt.allocPrint(ar, "{s}/triggers.log", .{raw});
    const tfd = try os.openat(os.AT_FDCWD, try ar.dupeSentinel(u8, triggers_path, 0), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .APPEND = true, .CLOEXEC = true }, 0o644);
    defer os.close(tfd);
    var srv: Server = .{ .ar = ar, .listener = listener, .main = parseMatcher(get(script, "main").?), .side = sides.items, .responses = main_resps.items, .triggers_fd = tfd };

    const port_s = try std.fmt.allocPrint(ar, "{d}", .{port});
    const dialect = getStr(scenario, "dialect") orelse "openai_chat";
    var subst: std.ArrayList([2][]const u8) = .empty;
    try subst.appendSlice(ar, &.{ .{ "{PORT}", port_s }, .{ "{WORKDIR}", work }, .{ "{HOME}", home }, .{ "{BATON_HOME}", baton }, .{ "{RAW}", raw }, .{ "{SCENARIO}", sdir } });
    // the environment run.json records, with this machine's directories
    var env: std.ArrayList([]const u8) = .empty;
    if (get(runjson, "env")) |e| {
        var it = e.object.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (std.mem.eql(u8, k, "PATH") or std.mem.endsWith(u8, k, "_PROXY")) continue;
            var v = kv.value_ptr.*.string;
            v = try std.mem.replaceOwned(u8, ar, v, "<ROOT>", root);
            v = try std.mem.replaceOwned(u8, ar, v, "<HOME>", home);
            v = try std.mem.replaceOwned(u8, ar, v, "<BATON_HOME>", baton);
            v = try std.mem.replaceOwned(u8, ar, v, "<WORKDIR>", work);
            v = try std.mem.replaceOwned(u8, ar, v, "<RAW>", raw);
            v = try std.mem.replaceOwned(u8, ar, v, "<PORT>", port_s);
            if (std.mem.eql(u8, v, "<KEY>")) v = "test-key";
            if (std.mem.startsWith(u8, k, "GCP_") or std.mem.startsWith(u8, k, "GCE_")) continue;
            try env.append(ar, try std.fmt.allocPrint(ar, "{s}={s}", .{ k, v }));
        }
    }
    try env.append(ar, "PATH=/usr/bin:/bin");
    try env.appendSlice(ar, &proxy_env);
    if (get(scenario, "env")) |e| {
        var it = e.object.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (std.mem.startsWith(u8, k, "GCP_") or std.mem.startsWith(u8, k, "GCE_") or std.mem.eql(u8, k, "AGENT_CONFIG_HOME")) continue;
            var v = try expandAll(ar, kv.value_ptr.*.string, subst.items);
            if (std.mem.endsWith(u8, k, "_API_KEY")) v = "test-key";
            const entry = try std.fmt.allocPrint(ar, "{s}={s}", .{ k, v });
            var replaced = false;
            for (env.items) |*x| if (std.mem.startsWith(u8, x.*, k) and x.*.len > k.len and x.*[k.len] == '=') {
                x.* = entry;
                replaced = true;
            };
            if (!replaced) try env.append(ar, entry);
        }
    }
    const gemini = std.mem.eql(u8, dialect, "generate_content");
    if (gemini) try env.append(ar, "GEMINI_API_KEY=test-key");

    var runs_list: std.ArrayList(Value) = .empty;
    if (getArr(scenario, "runs")) |rs| try runs_list.appendSlice(ar, rs) else try runs_list.append(ar, scenario);
    const multi = runs_list.items.len > 1;
    var cands: std.ArrayList(Candidate) = .empty;
    var session_id: ?[]const u8 = null;
    var action_id: ?[]const u8 = null;
    for (runs_list.items, 1..) |run, n| {
        const events_path = try std.fmt.allocPrint(ar, "{s}/events.{d}.jsonl", .{ raw, n });
        const stdout_path = try std.fmt.allocPrint(ar, "{s}/stdout.{d}", .{ raw, n });
        const stderr_path = try std.fmt.allocPrint(ar, "{s}/stderr.{d}", .{ raw, n });
        var cur_subst: std.ArrayList([2][]const u8) = .empty;
        try cur_subst.appendSlice(ar, subst.items);
        try cur_subst.append(ar, .{ "{EVENTS}", events_path });
        if (session_id) |s| try cur_subst.append(ar, .{ "{SESSION_ID}", s });
        if (action_id) |s| try cur_subst.append(ar, .{ "{ACTION_ID}", s });
        var argv: std.ArrayList([]const u8) = .empty;
        var extra_check: []const u8 = "";
        var adk_files: [3]?[]const u8 = .{ null, null, null };
        if (getArr(run, "args")) |args| {
            try argv.append(ar, opts.cli);
            for (args) |a| try argv.append(ar, try expandAll(ar, a.string, cur_subst.items));
            if (gemini) {
                try argv.appendSlice(ar, &.{ "--base-url", try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1beta", .{port}), "--api-format", "gemini" });
            }
        } else if (get(run, "ffi")) |ffi| {
            const drv = opts.ffi_driver orelse {
                note(ar, &o, "needs --ffi-driver", .{});
                return o;
            };
            const cfg = try expandAll(ar, try stringify(ar, get(ffi, "config").?), cur_subst.items);
            extra_check = cfg;
            const cfg_path = try std.fmt.allocPrint(ar, "{s}/ffi-config.{d}.json", .{ raw, n });
            try os.writeFile(try ar.dupeSentinel(u8, cfg_path, 0), cfg, false);
            var plan: std.ArrayList(u8) = .empty;
            for (getArr(ffi, "plan").?) |p| {
                try plan.appendSlice(ar, try expandAll(ar, p.string, cur_subst.items));
                try plan.append(ar, '\n');
            }
            const plan_path = try std.fmt.allocPrint(ar, "{s}/ffi-plan.{d}.txt", .{ raw, n });
            try os.writeFile(try ar.dupeSentinel(u8, plan_path, 0), plan.items, false);
            try argv.appendSlice(ar, &.{ drv, cfg_path, plan_path, events_path, triggers_path });
        } else if (get(run, "launcher")) |l| {
            // an ADK host on the CLI: the profile's model, tools and tier
            const profile = try expandAll(ar, getStr(l, "profile_toml").?, cur_subst.items);
            const doc = toml.parseToml(ar, profile) catch {
                note(ar, &o, "profile TOML did not parse", .{});
                return o;
            };
            var model: []const u8 = "conf-model";
            if (doc.get("model")) |m| if (m == .table) if (m.table.get("model")) |mm| if (mm == .string) {
                model = mm.string;
            };
            var tools_csv: std.ArrayList(u8) = .empty;
            if (doc.get("tools")) |t| if (t == .table) if (t.table.get("builtin")) |b| if (b == .array) for (b.array.items.items, 0..) |x, i| {
                if (i > 0) try tools_csv.append(ar, ',');
                if (x == .string) try tools_csv.appendSlice(ar, x.string);
            };
            var tier: []const u8 = "ro";
            if (doc.get("guardrails")) |g| if (g == .table) if (g.table.get("tier")) |x| if (x == .string) {
                tier = x.string;
            };
            var text: []const u8 = "";
            for (getArr(l, "requests").?) |rq| if (get(rq, "body")) |b| if (get(b, "newMessage")) |nm| {
                for (getArr(nm, "parts").?) |p| if (getStr(p, "text")) |t| {
                    text = t;
                };
            };
            for (0..3) |fi| adk_files[fi] = try std.fmt.allocPrint(ar, "{s}/adk.{d}.{d}", .{ raw, n, fi });
            try env.append(ar, "SPLASH_API_KEY=test-key");
            try argv.appendSlice(ar, &.{ opts.cli, "--base-url", try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1", .{port}), "--api-format", "openai", "--api-key-env", "SPLASH_API_KEY", "--model", model, "--db", try std.fmt.allocPrint(ar, "{s}/adk-db", .{raw}), "--events", events_path, "--adk", "conf:u1", "--adk-sse", adk_files[0].?, "--adk-trace", adk_files[1].?, "--adk-session", adk_files[2].? });
            if (tools_csv.items.len > 0) try argv.appendSlice(ar, &.{ "--tools", tier, "--only-tools", tools_csv.items }) else try argv.appendSlice(ar, &.{ "--tools", "none" });
            try argv.appendSlice(ar, &.{ "-p", text });
        }
        if (guardLoopback(argv.items, env.items, extra_check, port)) |bad| {
            note(ar, &o, "loopback guard refused the run: {s}", .{bad});
            return o;
        }
        const code = try runChild(ar, opts, &srv, argv.items, env.items, work, stdout_path, stderr_path);
        const stdout = readAll(ar, stdout_path) catch "";
        const events_text = readAll(ar, events_path) catch "";
        if (opts.verbose) {
            os.writeAll(2, readAll(ar, stderr_path) catch "") catch {};
        }
        var cand: Candidate = .{ .events = try eventLines(ar, events_text), .stdout = stdout, .exit = code };
        for (0..3) |fi| if (adk_files[fi]) |p| {
            cand.adk[fi] = readAll(ar, p) catch "";
        };
        try cands.append(ar, cand);
        // what later runs name
        if (parse(ar, stdout)) |res| {
            if (getStr(res, "session_id")) |s| session_id = s;
            if (get(res, "parked")) |p| {
                if (getStr(p, "action_id")) |x| action_id = x;
                if (getStr(p, "session_id")) |x| session_id = x;
            }
        } else |_| {}
    }

    // mask the candidate in the goldens' order: exchanges, then per run events, stdout, adk files
    var masker: Masker = .{ .ar = ar, .literals = &.{} };
    const work_real = try canonical(ar, work);
    var lits: std.ArrayList([2][]const u8) = .empty;
    try lits.appendSlice(ar, &.{ .{ work, "<WORKDIR>" }, .{ work_real, "<WORKDIR>" }, .{ baton, "<BATON_HOME>" }, .{ home, "<HOME>" }, .{ raw, "<RAW>" }, .{ root, "<ROOT>" }, .{ root0, "<ROOT>" }, .{ try std.fmt.allocPrint(ar, "127.0.0.1:{d}", .{port}), "127.0.0.1:<PORT>" } });
    std.mem.sort([2][]const u8, lits.items, {}, struct {
        fn lt(_: void, a: [2][]const u8, b: [2][]const u8) bool {
            return a[0].len > b[0].len;
        }
    }.lt);
    masker.literals = lits.items;

    // requests
    var got_main: std.ArrayList(Recorded) = .empty;
    for (srv.recorded.items) |r| {
        const body_m = try masker.text(r.body);
        if (std.mem.startsWith(u8, r.served_by, "main#") or std.mem.eql(u8, r.served_by, "exhausted")) try got_main.append(ar, .{ .seq = r.seq, .method = r.method, .path = r.path, .headers = r.headers, .body = body_m, .served_by = r.served_by });
    }
    if (got_main.items.len != golden_reqs.items.len) note(ar, &o, "{d} model requests, golden has {d}", .{ got_main.items.len, golden_reqs.items.len });
    for (golden_reqs.items, 0..) |g, i| {
        if (i >= got_main.items.len) break;
        const c = got_main.items[i];
        try compareBody(ar, &o, name, g.k, g.body, c.body);
        // headers: content-type, the auth header's presence, quantum accept and idempotency-key
        const ct_w = hasHeader(g.headers, "content-type");
        const ct_g = hasHeader(c.headers, "content-type");
        if (ct_w != null and (ct_g == null or !std.mem.eql(u8, ct_w.?, ct_g.?))) note(ar, &o, "request main#{d}: content-type {s} vs {s}", .{ g.k, ct_w.?, ct_g orelse "none" });
        const auth_w = hasHeader(g.headers, "authorization") != null or hasHeader(g.headers, "x-goog-api-key") != null;
        const auth_g = hasHeader(c.headers, "authorization") != null or hasHeader(c.headers, "x-goog-api-key") != null;
        if (auth_w != auth_g) note(ar, &o, "request main#{d}: auth header present {} vs {}", .{ g.k, auth_w, auth_g });
        if (std.mem.eql(u8, dialect, "quantum")) for ([_][]const u8{ "accept", "idempotency-key", "x-api-key" }) |h| {
            if ((hasHeader(g.headers, h) != null) != (hasHeader(c.headers, h) != null)) note(ar, &o, "request main#{d}: header {s} presence differs", .{ g.k, h });
        };
    }
    if (srv.unanswered > 0) note(ar, &o, "{d} requests went unanswered (unmatched or past the script)", .{srv.unanswered});

    // per run: events, stdout/result, ADK files, exit codes
    const exits = getArr(runjson, "runs").?;
    for (cands.items, 1..) |c, n| {
        const suffix = if (multi) try std.fmt.allocPrint(ar, ".{d}", .{n}) else "";
        const ev_path = try std.fmt.allocPrint(ar, "{s}/events{s}.jsonl", .{ sdir, suffix });
        const res_path0 = try std.fmt.allocPrint(ar, "{s}/result{s}.json", .{ sdir, suffix });
        const out_path0 = try std.fmt.allocPrint(ar, "{s}/stdout{s}.txt", .{ sdir, suffix });
        var masked_events: std.ArrayList([]const u8) = .empty;
        if (exists(ar, ev_path)) for (c.events) |l| try masked_events.append(ar, try masker.text(l));
        const masked_stdout = if (exists(ar, res_path0) or exists(ar, out_path0)) try masker.text(c.stdout) else "";
        var masked_adk: [3]?[]const u8 = .{ null, null, null };
        for (0..3) |fi| if (c.adk[fi]) |t| {
            masked_adk[fi] = try masker.text(t);
        };
        if (exists(ar, ev_path)) {
            const want = try normalizeEvents(ar, name, try eventLines(ar, try goldenText(ar, name, .events, try readAll(ar, ev_path))), true);
            const got = try normalizeEvents(ar, name, masked_events.items, false);
            compareLines(ar, &o, try std.fmt.allocPrint(ar, "events{s}", .{suffix}), want, got);
        }
        const res_path = try std.fmt.allocPrint(ar, "{s}/result{s}.json", .{ sdir, suffix });
        if (exists(ar, res_path)) {
            const want = try goldenText(ar, name, .result, std.mem.trimEnd(u8, try readAll(ar, res_path), "\n"));
            const got = std.mem.trimEnd(u8, masked_stdout, "\n");
            if (!std.mem.eql(u8, want, got)) note(ar, &o, "result{s}.json:\n      want {s}\n      got  {s}", .{ suffix, want[0..@min(want.len, 1500)], got[0..@min(got.len, 1500)] });
        }
        const out_path = try std.fmt.allocPrint(ar, "{s}/stdout{s}.txt", .{ sdir, suffix });
        if (exists(ar, out_path)) {
            const want = try eventLines(ar, try readAll(ar, out_path));
            const got = try eventLines(ar, masked_stdout);
            compareLines(ar, &o, "stdout (rc lines)", want, got);
        }
        const adk_names = [_][]const u8{ "adk-run.sse", "adk-trace.json", "adk-session.json" };
        for (adk_names, 0..) |an, fi| {
            const p = try std.fmt.allocPrint(ar, "{s}/{s}", .{ sdir, an });
            if (!exists(ar, p) or masked_adk[fi] == null) continue;
            const want = try eventLines(ar, try readAll(ar, p));
            const got = try eventLines(ar, masked_adk[fi].?);
            compareLines(ar, &o, an, want, got);
        }
        if (n - 1 < exits.len) {
            const want_exit = get(exits[n - 1], "exit").?.integer;
            if (want_exit != c.exit) note(ar, &o, "run {d} exit {d}, golden {d}", .{ n, c.exit, want_exit });
        }
    }
    if (o.pass and !opts.keep) {
        removeTree(ar, root);
    } else if (!o.pass) {
        o.notes.append(ar, std.fmt.allocPrint(ar, "scratch kept at {s}", .{root}) catch "") catch {};
    }
    return o;
}

/// Remove a scratch tree this program created (files it wrote, nothing else).
pub fn removeTree(ar: Allocator, path: []const u8) void {
    const entries = os.listDir(ar, ar.dupeSentinel(u8, path, 0) catch return) catch return;
    for (entries) |e| {
        const p = std.fmt.allocPrint(ar, "{s}/{s}", .{ path, e.name }) catch continue;
        if (e.kind == .dir) removeTree(ar, p) else os.unlinkat(os.AT_FDCWD, ar.dupeSentinel(u8, p, 0) catch continue, false) catch {};
    }
    os.unlinkat(os.AT_FDCWD, ar.dupeSentinel(u8, path, 0) catch return, true) catch {};
}

fn envGet(env: []const [2][]const u8, k: []const u8) ?[]const u8 {
    for (env) |kv| if (std.mem.eql(u8, kv[0], k)) return kv[1];
    return null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    const ar = arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.args);
    while (it.next()) |a| args.append(ar, a) catch return 2;
    var map = init.environ.createMap(ar) catch return 2;
    var envs: std.ArrayList([2][]const u8) = .empty;
    var mi = map.iterator();
    while (mi.next()) |e| envs.append(ar, .{ e.key_ptr.*, e.value_ptr.* }) catch return 2;
    var opts: Opts = .{ .scenarios = "", .cli = "", .ffi_driver = null, .keep = false, .tmp = envGet(envs.items, "TMPDIR") orelse "/tmp", .verbose = false };
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.items.len) : (i += 1) {
        const a = args.items[i];
        if (std.mem.eql(u8, a, "--scenarios")) {
            i += 1;
            opts.scenarios = args.items[i];
        } else if (std.mem.eql(u8, a, "--cli")) {
            i += 1;
            opts.cli = absolute(ar, args.items[i]) catch args.items[i];
        } else if (std.mem.eql(u8, a, "--ffi-driver")) {
            i += 1;
            opts.ffi_driver = absolute(ar, args.items[i]) catch args.items[i];
        } else if (std.mem.eql(u8, a, "--keep")) {
            opts.keep = true;
        } else if (std.mem.eql(u8, a, "--verbose")) {
            opts.verbose = true;
        } else names.append(ar, a) catch return 2;
    }
    opts.tmp = std.mem.trimEnd(u8, opts.tmp, "/");
    if (opts.scenarios.len == 0 or opts.cli.len == 0) {
        os.writeAll(2, "usage: zig-agent-replay --scenarios DIR --cli PATH [--ffi-driver PATH] [--keep] [NAME ...]\n") catch {};
        return 2;
    }
    if (names.items.len == 0) {
        const entries = os.listDir(ar, ar.dupeSentinel(u8, opts.scenarios, 0) catch return 2) catch return 2;
        for (entries) |e| if (e.kind == .dir) names.append(ar, e.name) catch return 2;
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
    }
    var passed: usize = 0;
    for (names.items) |n| {
        const start = os.monotonicNs();
        const o = runScenario(std.heap.smp_allocator, opts, n) catch |e| blk: {
            var x: Outcome = .{ .pass = false };
            note(ar, &x, "harness error: {s}", .{@errorName(e)});
            break :blk x;
        };
        const ms = (os.monotonicNs() - start) / std.time.ns_per_ms;
        var line: std.ArrayList(u8) = .empty;
        line.print(ar, "{s} {s} ({d} ms)\n", .{ if (o.pass) "PASS" else "FAIL", n, ms }) catch {};
        for (o.notes.items) |x| line.print(ar, "    {s}\n", .{x}) catch {};
        os.writeAll(1, line.items) catch {};
        if (o.pass) passed += 1;
    }
    const sum = std.fmt.allocPrint(ar, "{d}/{d}\n", .{ passed, names.items.len }) catch "";
    os.writeAll(1, sum) catch {};
    return if (passed == names.items.len) 0 else 1;
}

test "masker numbers uuids and masks timings" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var m: Masker = .{ .ar = a.allocator(), .literals = &.{} };
    const t = try m.text("{\"id\":\"0b6a1c2e-1111-4222-8333-444455556666\",\"ttft_ms\":12,\"x\":\"127.0.0.1:5432\"}");
    try std.testing.expectEqualStrings("{\"id\":\"<UUID_1>\",\"ttft_ms\":\"<MS>\",\"x\":\"127.0.0.1:<PORT>\"}", t);
}

test "loopback guard refuses every address but this server and the dead proxy port" {
    const mine = "127.0.0.1:5555";
    try std.testing.expect(urlsOk("--base-url http://127.0.0.1:5555/v1", mine));
    try std.testing.expect(urlsOk("HTTPS_PROXY=http://127.0.0.1:9", mine));
    try std.testing.expect(urlsOk("no url here", mine));
    try std.testing.expect(!urlsOk("https://api.example.com/v1", mine));
    try std.testing.expect(!urlsOk("http://127.0.0.1:6666/v1", mine));
    try std.testing.expect(!urlsOk("http://localhost:5555/v1", mine));
    try std.testing.expect(!urlsOk("{\"base_url\":\"http://192.0.2.1:5555\"}", mine));
    try std.testing.expect(guardLoopback(&.{ "zig-agent", "--base-url", "http://127.0.0.1:5555/v1" }, &.{"OPENAI_BASE_URL=https://api.example.com"}, "", 5555) != null);
}
