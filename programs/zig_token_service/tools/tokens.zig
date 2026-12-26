//! Makes tokens, most of them wrong in some way, and prints what the service and the browser's
//! module say to each: tools/referee.py says whether that is right. tokens SEED COUNT
//!
//! One a line: service, module (1 or an error), what the module found for the subject in hex,
//! token in hex.

const std = @import("std");
const service = @import("token_service");
comptime {
    _ = @import("wasm_ffi");
}

extern fn init(ptr: [*]const u8, len: u32) i32;
extern fn verify_token(ptr: [*]const u8, len: u32) i32;
extern fn get_error_code() i32;
extern fn get_result_ptr() [*]const u8;
extern fn get_result_len() u32;

const secret = "a secret of the fuzzer, 32 bytes at least";
fn now() i64 {
    return 1_700_000_000;
}

const Out = std.ArrayList(u8);
const Maker = struct {
    a: std.mem.Allocator,
    r: std.Random,

    fn pick(m: Maker, comptime list: []const []const u8) []const u8 {
        return list[m.r.uintLessThan(usize, list.len)];
    }

    fn odd(m: Maker, n: u32) bool {
        return m.r.uintLessThan(u32, n) == 0;
    }

    fn space(m: Maker, o: *Out) !void {
        if (m.odd(12)) try o.appendSlice(m.a, m.pick(&.{ " ", "\t", "\n", "  ", "\r", "\x0b", "\x00", "/**/" }));
    }

    fn string(m: Maker, o: *Out, s: []const u8) !void {
        try o.append(m.a, '"');
        for (s) |c| if (m.odd(40)) try o.print(m.a, "\\u00{x:0>2}", .{c}) else try o.append(m.a, c);
        if (m.odd(60)) try o.appendSlice(m.a, m.pick(&.{ "\\u00e9", "\xc3\xa9", "\xff", "\\ud83d\\ude00", "\\ud800", "\\n", "\\x", "\\\"", "\n", "\\u0000", "\\/" }));
        try o.append(m.a, '"');
    }

    fn value(m: Maker, o: *Out, depth: u32) !void {
        switch (m.r.uintLessThan(u32, if (depth > 6) 6 else 8)) {
            0 => try m.string(o, m.pick(&.{ "", "a", "sub", "exp", "HS256", "access", "refresh", "i" })),
            1 => try o.print(m.a, "{d}", .{m.r.intRangeAtMost(i64, 1_699_999_998, 1_700_000_002)}),
            2 => try o.appendSlice(m.a, m.pick(&.{ "0", "-0", "-1", "1e3", "1.7e9", "1700000001.0", "1700000000.5", "01", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "99999999999999999999999999", "1E999", "+1", "NaN" })),
            3 => try o.appendSlice(m.a, m.pick(&.{ "null", "true", "false", "nul", "" })),
            4 => try o.appendSlice(m.a, "[97]"),
            5 => try m.string(o, "x"),
            6 => {
                try o.append(m.a, '[');
                for (0..m.r.uintLessThan(usize, 3)) |i| {
                    if (i > 0) try o.append(m.a, ',');
                    try m.value(o, depth + 1);
                }
                try o.append(m.a, ']');
            },
            else => try m.object(o, &.{}, depth + 1),
        }
    }

    const Member = struct { []const u8, []const u8 };

    fn object(m: Maker, o: *Out, wanted: []const Member, depth: u32) anyerror!void {
        try o.append(m.a, '{');
        var first = true;
        for (wanted) |w| {
            if (m.odd(30)) continue;
            for (0..if (m.odd(40)) 2 else 1) |_| {
                if (!first) try o.append(m.a, ',');
                first = false;
                try m.space(o);
                try m.string(o, w[0]);
                try m.space(o);
                try o.append(m.a, ':');
                try m.space(o);
                if (m.odd(12)) try m.value(o, depth) else if (w[1].len > 0 and w[1][0] == '#') try o.appendSlice(m.a, w[1][1..]) else try m.string(o, w[1]);
                try m.space(o);
            }
            if (m.odd(8)) {
                try o.append(m.a, ',');
                try m.string(o, m.pick(&.{ "x", "sub", "exp", "nbf", "crit", "alg", "typ", "aud", "iat", "jti", "token_use", "iss", "" }));
                try o.append(m.a, ':');
                try m.value(o, depth);
            }
        }
        try o.append(m.a, '}');
        if (m.odd(60)) try o.appendSlice(m.a, m.pick(&.{ " ", "{}", ",", "\x00", "\n" }));
    }

    fn encode(m: Maker, o: *Out, s: []const u8) !void {
        const e = std.base64.url_safe_no_pad.Encoder;
        _ = e.encode(try o.addManyAsSlice(m.a, e.calcSize(s.len)), s);
        // Bits that count for nothing, and other alphabets.
        if (m.odd(60) and o.items.len > 0) o.items[o.items.len - 1] = m.r.int(u8);
        if (m.odd(100)) try o.appendSlice(m.a, m.pick(&.{ "=", "==", "A", " ", "\n", ".", "+" }));
    }

    fn token(m: Maker) ![]u8 {
        var head: Out = .empty;
        var body: Out = .empty;
        const alg = if (m.odd(20)) m.pick(&.{ "none", "HS384", "hs256", "RS256", "HS256 ", "" }) else "HS256";
        try m.object(&head, &.{ .{ "alg", alg }, .{ "typ", "JWT" } }, 0);
        if (m.odd(20)) {
            // As long as a header can be.
            head.clearRetainingCapacity();
            try head.appendSlice(m.a, "{\"alg\":\"HS256\",\"x\":\"");
            try head.appendNTimes(m.a, 'A', m.r.uintLessThan(usize, 3100));
            try head.appendSlice(m.a, "\"}");
        }
        const exp = m.pick(&.{ "#1700000000", "#1700000001", "#1700000999", "#1699999999", "#1700000999", "#1700000999" });
        try m.object(&body, &.{ .{ "iss", if (m.odd(20)) "j" else "i" }, .{ "sub", m.pick(&.{ "a", "a longer name", "" }) }, .{ "exp", exp }, .{ "token_use", if (m.odd(10)) "refresh" else "access" } }, 0);
        var o: Out = .empty;
        try m.encode(&o, head.items);
        try o.append(m.a, '.');
        try m.encode(&o, body.items);
        if (m.odd(100)) for (0..3) |_| {
            if (o.items.len > 0) o.items[m.r.uintLessThan(usize, o.items.len)] = m.r.int(u8);
        };
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, o.items, if (m.odd(15)) "another" else secret);
        try o.append(m.a, '.');
        try m.encode(&o, mac[0 .. mac.len - @intFromBool(m.odd(50))]);
        if (m.odd(50) and o.items.len > 0) o.items[m.r.uintLessThan(usize, o.items.len)] ^= @as(u8, 1) << m.r.int(u3);
        if (m.odd(100)) o.shrinkRetainingCapacity(m.r.uintAtMost(usize, o.items.len));
        return o.items;
    }
};

pub fn main(p: std.process.Init) !void {
    const args = try p.minimal.args.toSlice(p.arena.allocator());
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[1], 10));
    var buf: [1 << 16]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(p.io, &buf);
    const out = &w.interface;
    if (init(secret, secret.len) != 0) return error.Init;
    var s = try service.TokenService.init(p.gpa, .{ .secret = secret, .issuer = "i", .now_fn = &now, .rate_limit = 1e9, .burst_capacity = 1e9 });
    defer s.deinit();
    for (0..try std.fmt.parseInt(usize, args[2], 10)) |_| {
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const t = try (Maker{ .a = arena.allocator(), .r = prng.random() }).token();
        if (s.verifyToken(t)) |v| {
            defer v.deinit(p.gpa);
            try out.print("1 ", .{});
        } else |e| try out.print("{s} ", .{@errorName(e)});
        const ok = verify_token(t.ptr, @intCast(t.len));
        try out.print("{d} {x} {x}\n", .{ if (ok == 1) 1 else get_error_code(), get_result_ptr()[0..get_result_len()], t });
    }
    try out.flush();
}
