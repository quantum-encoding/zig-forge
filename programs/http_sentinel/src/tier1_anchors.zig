// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Tier-1 externally anchored tests for the parts of http_sentinel that need
//! no socket: Base64, HTTP field grammar, the server-sent-events parser, and
//! PEM trust anchors. Inputs and expected outputs come from the sources named
//! on each test, not from this library. Loopback wire tests are in
//! `wire_test.zig`; SSRF classification in `security_test.zig`.

const std = @import("std");
const base64 = @import("encoding/base64.zig");
const http_client = @import("http_client.zig");
const sse = @import("sse.zig");
const ca = @import("ca.zig");

// ---------------------------------------------------------------------------
// RFC 4648 (https://www.rfc-editor.org/rfc/rfc4648)
// ---------------------------------------------------------------------------

/// RFC 4648 §10 test vectors, BASE64.
const rfc4648_s10 = [_][2][]const u8{
    .{ "", "" },
    .{ "f", "Zg==" },
    .{ "fo", "Zm8=" },
    .{ "foo", "Zm9v" },
    .{ "foob", "Zm9vYg==" },
    .{ "fooba", "Zm9vYmE=" },
    .{ "foobar", "Zm9vYmFy" },
};

test "RFC 4648 §10: base64 encode and decode reproduce the test vectors" {
    const a = std.testing.allocator;
    for (rfc4648_s10) |v| {
        const enc = try base64.encode(a, v[0]);
        defer a.free(enc);
        try std.testing.expectEqualStrings(v[1], enc);
        const dec = try base64.decode(a, v[1]);
        defer a.free(dec);
        try std.testing.expectEqualStrings(v[0], dec);
        try std.testing.expectEqual(v[1].len, base64.calcEncodedLen(v[0].len));
    }
}

test "RFC 4648 §5 + §3.2: base64url without padding is §10 with '=' removed" {
    const a = std.testing.allocator;
    for (rfc4648_s10) |v| {
        const unpadded = std.mem.trimEnd(u8, v[1], "=");
        const enc = try base64.encodeUrl(a, v[0]);
        defer a.free(enc);
        try std.testing.expectEqualStrings(unpadded, enc);
        const dec = try base64.decodeUrl(a, unpadded);
        defer a.free(dec);
        try std.testing.expectEqualStrings(v[0], dec);
        try std.testing.expectEqual(unpadded.len, base64.calcEncodedLenUrl(v[0].len));
    }
}

test "RFC 4648 §4/§5 alphabets: values 62 and 63 are '+' '/' in base64 and '-' '_' in base64url" {
    // 0xFB 0xFF splits into the 6-bit values 62, 63, 60 (Table 1 / Table 2).
    const a = std.testing.allocator;
    const bytes = [_]u8{ 0xfb, 0xff };
    const std_enc = try base64.encode(a, &bytes);
    defer a.free(std_enc);
    try std.testing.expectEqualStrings("+/8=", std_enc);
    const url_enc = try base64.encodeUrl(a, &bytes);
    defer a.free(url_enc);
    try std.testing.expectEqualStrings("-_8", url_enc);
}

test "RFC 4648 §3.3: characters outside the alphabet are rejected" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidCharacter, base64.decode(a, "Zm9v!A=="));
    try std.testing.expectError(error.InvalidCharacter, base64.decode(a, "-_8="));
    try std.testing.expectError(error.InvalidCharacter, base64.decodeUrl(a, "+/8"));
    // §3.2: base64 requires its padding.
    try std.testing.expect(if (base64.decode(a, "Zg")) |d| blk: {
        a.free(d);
        break :blk false;
    } else |_| true);
}

// ---------------------------------------------------------------------------
// RFC 9110 field grammar (https://www.rfc-editor.org/rfc/rfc9110)
// ---------------------------------------------------------------------------

test "RFC 9110 §5.6.2: a header name is exactly 1*tchar" {
    // tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." /
    //         "^" / "_" / "`" / "|" / "~" / DIGIT / ALPHA
    const tchar_specials = "!#$%&'*+-.^_`|~";
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        const want = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, tchar_specials, c) != null;
        if (http_client.isValidHeaderName(&[_]u8{c}) != want) {
            std.debug.print("FAIL tchar 0x{x:0>2}: expected {}\n", .{ c, want });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(!http_client.isValidHeaderName(""));
    try std.testing.expect(http_client.isValidHeaderName("X-Goog-Upload-Offset"));
    // §5.6.2 delimiters: DQUOTE and "(),/:;<=>?@[\]{}" are not tchar.
    for ("\"(),/:;<=>?@[\\]{} \t") |c| {
        try std.testing.expect(!http_client.isValidHeaderName(&[_]u8{ 'X', c, 'Y' }));
    }
}

test "RFC 9110 §5.5: a header value is VCHAR / obs-text / SP / HTAB, nothing else" {
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        const want = c == '\t' or c == ' ' or (c >= 0x21 and c <= 0x7e) or c >= 0x80;
        if (http_client.isValidHeaderValue(&[_]u8{ 'a', c, 'b' }) != want) {
            std.debug.print("FAIL field-value byte 0x{x:0>2}: expected {}\n", .{ c, want });
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------
// WHATWG HTML Living Standard §9.2.6 "Interpreting an event stream"
// (https://html.spec.whatwg.org/multipage/server-sent-events.html, fetched
// 2026-12-14). Each stream below is one of the spec's own examples; the
// expected events are the ones the spec says fire.
// ---------------------------------------------------------------------------

fn collectEvents(gpa: std.mem.Allocator, stream: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e);
        out.deinit(gpa);
    }
    var reader: std.Io.Reader = .fixed(stream);
    var s: sse.Stream = .{};
    defer s.deinit(gpa);
    while (try s.next(gpa, &reader)) |ev| try out.append(gpa, try gpa.dupe(u8, ev.data));
    return out;
}

fn expectEvents(stream: []const u8, want: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var got = try collectEvents(gpa, stream);
    defer {
        for (got.items) |e| gpa.free(e);
        got.deinit(gpa);
    }
    std.testing.expectEqual(want.len, got.items.len) catch |err| {
        std.debug.print("FAIL SSE {any}: expected {d} events, got {d}\n", .{ stream, want.len, got.items.len });
        return err;
    };
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(w, g);

    // The buffered reader must agree with the incremental one.
    var body = try gpa.dupe(u8, stream);
    var buffered: http_client.HttpClient.StreamingResponse = .{
        .status = .ok,
        .allocator = gpa,
        .body = body,
        .pos = 0,
    };
    defer {
        buffered.parser.deinit(gpa);
        gpa.free(body);
    }
    body = buffered.body;
    for (want) |w| {
        const ev = buffered.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(w, ev.data);
    }
    try std.testing.expect(buffered.next() == null);
}

test "WHATWG SSE example 1: data lines join with LF into one event" {
    try expectEvents("data: YHOO\ndata: +2\ndata: 10\n\n", &.{"YHOO\n+2\n10"});
}

test "WHATWG SSE example 2: comments ignored, one leading space stripped, last block needs a blank line" {
    const stream = ": test stream\n\ndata: first event\nid: 1\n\ndata:second event\nid\n\ndata:  third event\n";
    // The last block has no blank line after it, so it never dispatches.
    try expectEvents(stream, &.{ "first event", "second event" });
    // With the blank line it fires, keeping the second space.
    try expectEvents(stream ++ "\n", &.{ "first event", "second event", " third event" });
}

test "WHATWG SSE example 3: bare 'data' fields give empty and newline data" {
    try expectEvents("data\n\ndata\ndata\n\ndata:", &.{ "", "\n" });
}

test "WHATWG SSE example 4: the space after the colon is optional" {
    try expectEvents("data:test\n\ndata: test\n\n", &.{ "test", "test" });
}

test "WHATWG SSE §9.2.5 end-of-line = CRLF / LF / CR, and a leading BOM is ignored" {
    try expectEvents("data: a\r\n\r\ndata: b\r\rdata: c\n\n", &.{ "a", "b", "c" });
    try expectEvents("\xEF\xBB\xBFdata: bom\n\n", &.{"bom"});
}

test "WHATWG SSE: the event field names the event, default \"message\"" {
    const gpa = std.testing.allocator;
    var reader: std.Io.Reader = .fixed("event: content_block_delta\ndata: {}\n\ndata: x\n\n");
    var s: sse.Stream = .{};
    defer s.deinit(gpa);
    const first = (try s.next(gpa, &reader)).?;
    try std.testing.expectEqualStrings("content_block_delta", first.event);
    try std.testing.expectEqualStrings("{}", first.data);
    const second = (try s.next(gpa, &reader)).?;
    try std.testing.expectEqualStrings("message", second.event);
}

// ---------------------------------------------------------------------------
// PEM trust anchors (RFC 7468). ISRG Root X1, extracted from the macOS system
// bundle by matching the SHA-256 fingerprint crt.sh publishes for it
// (https://crt.sh/?id=9314791, fetched 2026-12-14):
//   SHA-256 96BCEC06264976F37460779ACF28C5A7CFE8A3C0AAE11A8FFCEE05C0BDDF08C6
//   Subject CN=ISRG Root X1, O=Internet Security Research Group, C=US
//   Not After Jun  4 11:04:38 2035 GMT (epoch 2064567878)
// ---------------------------------------------------------------------------

const isrg_root_x1_pem = @embedFile("testdata/isrg-root-x1.pem");
const isrg_sha256 = "96bcec06264976f37460779acf28c5a7cfe8a3c0aae11a8ffcee05c0bddf08c6";
const isrg_not_after: i64 = 2064567878;

test "PEM: ISRG Root X1 decodes to the DER whose SHA-256 crt.sh publishes" {
    const gpa = std.testing.allocator;
    var bundle = try ca.bundleFromPem(gpa, isrg_root_x1_pem, 1_765_000_000);
    defer bundle.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), bundle.map.count());

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bundle.bytes.items, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&digest});
    try std.testing.expectEqualStrings(isrg_sha256, &hex);

    const parsed = try std.crypto.Certificate.parse(.{ .buffer = bundle.bytes.items, .index = 0 });
    try std.testing.expectEqualStrings("ISRG Root X1", parsed.commonName());
    try std.testing.expectEqual(@as(u64, @intCast(isrg_not_after)), parsed.validity.not_after);
}

test "PEM: a certificate past its Not After is skipped, as the system-store loader does" {
    const gpa = std.testing.allocator;
    var at_end = try ca.bundleFromPem(gpa, isrg_root_x1_pem, isrg_not_after);
    defer at_end.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), at_end.map.count());
    var after = try ca.bundleFromPem(gpa, isrg_root_x1_pem, isrg_not_after + 1);
    defer after.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), after.map.count());
}

test "PEM: text around blocks is ignored; malformed blocks are errors" {
    const gpa = std.testing.allocator;
    var wrapped = try ca.bundleFromPem(gpa, "# ISRG Root X1\n" ++ isrg_root_x1_pem ++ "\ntrailing text\n", 1_765_000_000);
    defer wrapped.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), wrapped.map.count());

    try std.testing.expectError(error.NoCertificates, ca.bundleFromPem(gpa, "no certificates here", 0));
    const no_end = isrg_root_x1_pem[0 .. isrg_root_x1_pem.len - "-----END CERTIFICATE-----\n".len];
    try std.testing.expectError(error.MissingEndCertificateMarker, ca.bundleFromPem(gpa, no_end, 0));
    try std.testing.expectError(error.InvalidCharacter, ca.bundleFromPem(gpa, "-----BEGIN CERTIFICATE-----\nMII*\n-----END CERTIFICATE-----\n", 0));
}

/// An Io that forwards to a real one but refuses every filesystem open and
/// counts the attempts, to prove a code path never touches the filesystem.
const NoFilesystemIo = struct {
    var inner: std.Io = undefined;
    var attempts: usize = 0;
    var vtable: std.Io.VTable = undefined;

    fn wrap(real: std.Io) std.Io {
        inner = real;
        attempts = 0;
        vtable = real.vtable.*;
        vtable.dirOpenFile = dirOpenFile;
        vtable.dirOpenDir = dirOpenDir;
        vtable.dirStatFile = dirStatFile;
        vtable.dirAccess = dirAccess;
        return .{ .userdata = real.userdata, .vtable = &vtable };
    }
    fn dirOpenFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        attempts += 1;
        return error.AccessDenied;
    }
    fn dirOpenDir(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
        attempts += 1;
        return error.AccessDenied;
    }
    fn dirStatFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        attempts += 1;
        return error.AccessDenied;
    }
    fn dirAccess(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.AccessOptions) std.Io.Dir.AccessError!void {
        attempts += 1;
        return error.AccessDenied;
    }
};

test "setCaBundlePem: an HTTPS request never reads the filesystem trust store" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = NoFilesystemIo.wrap(threaded.io());

    var client = http_client.HttpClient.initWithIo(gpa, io);
    defer client.deinit();
    try client.setCaBundlePem(isrg_root_x1_pem);
    try std.testing.expectEqual(@as(u32, 1), client.client.ca_bundle.map.count());

    // Port 9 on loopback has no listener: the request fails at connect, after
    // the point where std.http.Client would load the system store.
    if (client.get("https://127.0.0.1:9/", &.{})) |resp| {
        var r = resp;
        r.deinit();
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), NoFilesystemIo.attempts);
    // The supplied anchors survive the request: nothing replaced them.
    try std.testing.expectEqual(@as(u32, 1), client.client.ca_bundle.map.count());
}

test "without setCaBundle the same request does read the filesystem (the probe sees it)" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = NoFilesystemIo.wrap(threaded.io());

    var client = http_client.HttpClient.initWithIo(gpa, io);
    defer client.deinit();
    if (client.get("https://127.0.0.1:9/", &.{})) |resp| {
        var r = resp;
        r.deinit();
    } else |_| {}
    try std.testing.expect(NoFilesystemIo.attempts > 0);
}

test "setCertValidationTime pins the validation clock and stops the trust-store scan" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = NoFilesystemIo.wrap(threaded.io());

    var client = http_client.HttpClient.initWithIo(gpa, io);
    defer client.deinit();
    // ISRG Root X1's Not Before (crt.sh), as a pinned validation time.
    const pinned: std.Io.Timestamp = .{ .nanoseconds = 1433415878 * std.time.ns_per_s };
    client.setCertValidationTime(pinned);
    try std.testing.expectEqual(pinned.nanoseconds, client.client.now.?.nanoseconds);
    try std.testing.expect(client.io().vtable == io.vtable);

    if (client.get("https://127.0.0.1:9/", &.{})) |resp| {
        var r = resp;
        r.deinit();
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), NoFilesystemIo.attempts);
    try std.testing.expectEqual(pinned.nanoseconds, client.client.now.?.nanoseconds);
}
