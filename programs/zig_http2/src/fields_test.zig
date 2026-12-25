//! Header validation: what RFC 9113 §8.2 and §8.3 call malformed. Each rule is one entry; the
//! smuggling ones are the shapes that turn into a second request when a proxy writes them out
//! as HTTP/1.1.

const std = @import("std");
const http2 = @import("http2");
const fields = http2.fields;
const testing = std.testing;
const F = http2.Field;

fn f(name: []const u8, value: []const u8) F {
    return .{ .name = name, .value = value };
}

const get = [_]F{ f(":method", "GET"), f(":scheme", "https"), f(":authority", "example.com"), f(":path", "/a?b") };

test "requests that are well formed" {
    const r = try fields.request(&(get ++ .{ f("te", "trailers"), f("content-length", "12"), f("host", "Example.com") }));
    try testing.expectEqualStrings("/a?b", r.path);
    try testing.expectEqual(12, r.content_length);
    const h = try fields.request(&.{ f(":method", "GET"), f(":scheme", "http"), f(":path", "/"), f("host", "h:80") });
    try testing.expectEqualStrings("h:80", h.authority);
    _ = try fields.request(&.{ f(":method", "OPTIONS"), f(":scheme", "http"), f(":path", "*"), f("host", "h") });
    const c = try fields.request(&.{ f(":method", "CONNECT"), f(":authority", "[::1]:443") });
    try testing.expect(c.isConnect());
    _ = try fields.request(&(get ++ .{ f("x", ""), f("y", "a\tb \x80\xff"), f("cookie", "a=1"), f("cookie", "b=2") }));
}

test "regular fields that make a request malformed" {
    const bad = [_]F{
        // Names.
        f("", "v"),                                  f("X-Upper", "v"),
        f("a b", "v"),                               f("a:b", "v"),
        f("a\r\nx", "v"),                            f("a\x00", "v"),
        f("caf\xe9", "v"),                           f("transfer-encoding ", "chunked"),
        // Values: the end of a line, or blanks a parser may or may not trim.
        f("x", "a\r\nGET /admin HTTP/1.1"),          f("x", "a\nb"),
        f("x", "a\rb"),                              f("x", "a\x00b"),
        f("x", " a"),                                f("x", "a "),
        f("x", "\ta"),                               f("x", "a\x7f"),
        f("x", " "),
        // HTTP/1.1 connection fields.
                                        f("connection", "close"),
        f("proxy-connection", "keep-alive"),         f("keep-alive", "1"),
        f("transfer-encoding", "chunked"),           f("upgrade", "h2c"),
        f("te", "gzip"),                             f("te", "trailers, gzip"),
        // Framing.
        f("content-length", ""),                     f("content-length", "+1"),
        f("content-length", "-1"),                   f("content-length", "1,1"),
        f("content-length", "0x10"),                 f("content-length", "1 2"),
        f("content-length", "18446744073709551616"),
        // Another host than :authority, or none a URI could have.
        f("host", "evil.example"),
        f("host", "example.com/x"),
        // Pseudo-header fields after regular ones or not of a request.
                         f(":status", "200"),
        f(":protocol", "websocket"),                 f(":path", "/again"),
    };
    for (bad) |b| {
        errdefer std.debug.print("accepted {x}: {x}\n", .{ b.name, b.value });
        try testing.expectError(error.Malformed, fields.request(&(get ++ .{b})));
    }
    try testing.expectError(error.Malformed, fields.request(&(get ++ .{ f("content-length", "1"), f("content-length", "1") })));
    try testing.expectError(error.Malformed, fields.request(&(get ++ .{ f("host", "example.com"), f("host", "example.com") })));
}

test "pseudo-header fields that make a request malformed" {
    const m = f(":method", "GET");
    const s = f(":scheme", "http");
    const p = f(":path", "/");
    const bad = [_][]const F{
        &.{},                                                      &.{ s, p },
        &.{ m, p },                                                &.{ m, s },
        &.{ m, m, s, p },                                          &.{ m, s, s, p },
        &.{ m, s, p, f("x", "y"), f(":authority", "a") },          &.{ m, s, p, f(":unknown", "a") },
        &.{ f(":method", ""), s, p },                              &.{ f(":method", "GET /x HTTP/1.1\r\n"), s, p },
        &.{ f(":method", "G T"), s, p },                           &.{ m, f(":scheme", ""), p },
        &.{ m, f(":scheme", "http://x/"), p },                     &.{ m, s, f(":path", "") },
        &.{ m, s, f(":path", "x") },                               &.{ m, s, f(":path", "*") },
        &.{ m, s, f(":path", "/ HTTP/1.1\r\nx: y") },              &.{ m, s, f(":path", "/a b") },
        &.{ m, s, f(":path", "/a#b") },                            &.{ m, s, f(":path", "/\x00") },
        &.{ m, s, p, f(":authority", "user@example.com") },        &.{ m, s, p, f(":authority", "a b") },
        &.{ m, s, p, f(":authority", "a\r\nb") },                  &.{ m, s, p, f(":authority", "a/b") },
        &.{ f(":method", "CONNECT"), s, p, f(":authority", "a") }, &.{f(":method", "CONNECT")},
        &.{ f(":method", "CONNECT"), f(":authority", "") },
    };
    for (bad, 0..) |b, i| {
        errdefer std.debug.print("accepted #{d}\n", .{i});
        try testing.expectError(error.Malformed, fields.request(b));
        // With an authority too, so that its absence is not what is refused.
        for (b) |x| {
            if (std.mem.eql(u8, x.name, ":authority") or std.mem.eql(u8, x.value, "CONNECT")) break;
        } else {
            var list: [8]F = undefined;
            list[0] = f(":authority", "a");
            @memcpy(list[1..][0..b.len], b);
            try testing.expectError(error.Malformed, fields.request(list[0 .. b.len + 1]));
        }
    }
}

test "an http or https request names its host (RFC 9110 §4.2.1, §4.2.2)" {
    for ([_][]const u8{ "http", "https", "HTTPS" }) |scheme| {
        const list = [_]F{ f(":method", "GET"), f(":scheme", scheme), f(":path", "/") };
        try testing.expectError(error.Malformed, fields.request(&list));
        try testing.expectError(error.Malformed, fields.request(&(list ++ .{f(":authority", "")})));
        try testing.expectError(error.Malformed, fields.request(&(list ++ .{f("host", "")})));
        _ = try fields.request(&(list ++ .{f("host", "h")}));
    }
    // Another scheme may have none, but not an empty one.
    try testing.expectError(error.Malformed, fields.request(&.{ f(":method", "GET"), f(":scheme", "coap"), f(":authority", ""), f(":path", "/") }));
    _ = try fields.request(&.{ f(":method", "GET"), f(":scheme", "coap"), f(":path", "/") });
}

test "responses and trailers" {
    try testing.expectEqual(204, (try fields.response(&.{f(":status", "204")})).status);
    for ([_][]const u8{ "", "20", "2000", "abc", "099", "101", "+20" }) |s| {
        try testing.expectError(error.Malformed, fields.response(&.{f(":status", s)}));
    }
    try testing.expectError(error.Malformed, fields.response(&.{}));
    try testing.expectError(error.Malformed, fields.response(&.{ f(":status", "200"), f(":status", "200") }));
    try testing.expectError(error.Malformed, fields.response(&.{ f("x", "y"), f(":status", "200") }));
    try testing.expectError(error.Malformed, fields.response(&.{ f(":status", "200"), f(":path", "/") }));
    try testing.expectError(error.Malformed, fields.response(&.{ f(":status", "200"), f("x", "a\r\nb") }));
    try fields.trailers(&.{f("grpc-status", "0")});
    try testing.expectError(error.Malformed, fields.trailers(&.{f(":status", "200")}));
    try testing.expectError(error.Malformed, fields.trailers(&.{f("transfer-encoding", "chunked")}));
    // RFC 9110 §6.5.1: not a place for framing or routing.
    try testing.expectError(error.Malformed, fields.trailers(&.{f("content-length", "0")}));
    try testing.expectError(error.Malformed, fields.trailers(&.{f("host", "x")}));
}
