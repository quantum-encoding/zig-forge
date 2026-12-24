// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! multipart/form-data request bodies (RFC 7578), write side only.
//!
//! Every body gets a fresh random boundary, and the builder refuses to emit
//! one whose delimiter occurs inside any part (RFC 2046 §5.1.1, restated by
//! RFC 7578 §4.1). Field names and filenames are escaped exactly as the
//! WHATWG HTML "multipart/form-data encoding algorithm" prescribes, so a
//! caller-supplied filename cannot close the quoted parameter, start a new
//! header line, or open a new part.

const std = @import("std");
const http_client = @import("http_client.zig");

pub const Part = struct {
    /// Field name; emitted as the `name` parameter (escaped).
    name: []const u8,
    /// Set for file parts; emitted as the `filename` parameter (escaped).
    filename: ?[]const u8 = null,
    /// The part's `Content-Type` header. Omitted when null: WHATWG forbids
    /// one on non-file fields, and RFC 7578 §4.4 makes it optional.
    content_type: ?[]const u8 = null,
    data: []const u8,
};

pub const Body = struct {
    /// The encoded multipart body.
    bytes: []u8,
    /// The request's `Content-Type` value: `multipart/form-data; boundary=…`.
    content_type: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Body) void {
        self.allocator.free(self.bytes);
        self.allocator.free(self.content_type);
    }
};

pub const Error = error{
    /// The boundary is not 1–70 RFC 2046 `bchars` ending in a non-space.
    InvalidBoundary,
    /// `"--" ++ boundary` occurs inside a part; RFC 2046 §5.1.1 forbids it.
    BoundaryInContent,
    /// A part's content type is not a valid header field value.
    InvalidContentType,
} || std.mem.Allocator.Error || std.Io.RandomSecureError;

/// Length of the random suffix appended to `boundary_prefix`.
const random_len = 32;
const boundary_prefix = "http-sentinel-";
const boundary_alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
/// Fresh boundaries drawn before giving up on a body whose content keeps
/// colliding. With 32 random alphanumerics a single collision is already
/// vanishingly unlikely; repeated ones mean the input was built to collide.
const max_boundary_attempts = 8;

/// Encode `parts` with a freshly generated random boundary. Fails when the
/// system gives no random bytes: `Io.random` would go on, and leave the Io
/// that TLS keys come from with a seed that can be guessed.
pub fn build(allocator: std.mem.Allocator, io: std.Io, parts: []const Part) Error!Body {
    var attempt: usize = 0;
    while (attempt < max_boundary_attempts) : (attempt += 1) {
        var boundary: [boundary_prefix.len + random_len]u8 = undefined;
        try randomBoundary(io, &boundary);
        return buildWithBoundary(allocator, &boundary, parts) catch |err| switch (err) {
            error.BoundaryInContent => continue,
            else => |e| return e,
        };
    }
    return error.BoundaryInContent;
}

fn randomBoundary(io: std.Io, out: *[boundary_prefix.len + random_len]u8) std.Io.RandomSecureError!void {
    @memcpy(out[0..boundary_prefix.len], boundary_prefix);
    var noise: [random_len]u8 = undefined;
    try io.randomSecure(&noise);
    for (out[boundary_prefix.len..], noise) |*dst, byte| {
        // 256 is not a multiple of 62, so this is very slightly biased; the
        // boundary only has to be unpredictable enough not to collide.
        dst.* = boundary_alphabet[byte % boundary_alphabet.len];
    }
}

/// Encode `parts` with a caller-chosen boundary. Used by `build` and by
/// tests that compare against another implementation's output.
pub fn buildWithBoundary(allocator: std.mem.Allocator, boundary: []const u8, parts: []const Part) Error!Body {
    if (!isValidBoundary(boundary)) return error.InvalidBoundary;

    for (parts) |part| {
        if (part.content_type) |ct| {
            if (ct.len == 0 or !http_client.isValidHeaderValue(ct)) return error.InvalidContentType;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (parts) |part| {
        try out.appendSlice(allocator, "--");
        try out.appendSlice(allocator, boundary);
        try out.appendSlice(allocator, "\r\nContent-Disposition: form-data; name=\"");
        try appendEscaped(allocator, &out, part.name);
        try out.append(allocator, '"');
        if (part.filename) |filename| {
            try out.appendSlice(allocator, "; filename=\"");
            try appendEscaped(allocator, &out, filename);
            try out.append(allocator, '"');
        }
        try out.appendSlice(allocator, "\r\n");
        if (part.content_type) |ct| {
            try out.appendSlice(allocator, "Content-Type: ");
            try out.appendSlice(allocator, ct);
            try out.appendSlice(allocator, "\r\n");
        }
        try out.appendSlice(allocator, "\r\n");
        try out.appendSlice(allocator, part.data);
        try out.appendSlice(allocator, "\r\n");
    }
    try out.appendSlice(allocator, "--");
    try out.appendSlice(allocator, boundary);
    try out.appendSlice(allocator, "--\r\n");

    // Checked on the encoded body, so a delimiter assembled from a part's
    // headers (escaped name, filename, content type) is caught as well as
    // one inside its data. The only legitimate occurrences are the
    // delimiter lines written above: one per part plus the close.
    if (countDelimiters(out.items, boundary) != parts.len + 1) return error.BoundaryInContent;

    const content_type = try std.mem.concat(allocator, u8, &.{ "multipart/form-data; boundary=", boundary });
    return .{
        .bytes = try out.toOwnedSlice(allocator),
        .content_type = content_type,
        .allocator = allocator,
    };
}

fn countDelimiters(body: []const u8, boundary: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, body, i, "--")) |at| {
        if (std.mem.startsWith(u8, body[at + 2 ..], boundary)) count += 1;
        i = at + 1;
    }
    return count;
}

/// WHATWG HTML, multipart/form-data encoding algorithm: in field names and
/// filenames replace LF with `%0A`, CR with `%0D` and `"` with `%22`, and
/// perform no other escapes.
fn appendEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    for (value) |c| switch (c) {
        '\n' => try out.appendSlice(allocator, "%0A"),
        '\r' => try out.appendSlice(allocator, "%0D"),
        '"' => try out.appendSlice(allocator, "%22"),
        else => try out.append(allocator, c),
    };
}

/// RFC 2046 §5.1.1: `boundary := 0*69<bchars> bcharsnospace`.
pub fn isValidBoundary(boundary: []const u8) bool {
    if (boundary.len == 0 or boundary.len > 70) return false;
    for (boundary) |c| if (!isBchar(c)) return false;
    return boundary[boundary.len - 1] != ' ';
}

fn isBchar(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z' => true,
        '\'', '(', ')', '+', '_', ',', '-', '.', '/', ':', '=', '?', ' ' => true,
        else => false,
    };
}

/// Test support for callers that build bodies with this module: splits a
/// `Body` back into its parts on the boundary named in its content type.
/// Not a general multipart reader; it trusts the body's own framing.
pub const testing = struct {
    pub const SplitPart = struct {
        /// Header block of the part, without the blank line.
        headers: []const u8,
        data: []const u8,
    };

    pub fn split(allocator: std.mem.Allocator, body: Body) ![]SplitPart {
        const prefix = "multipart/form-data; boundary=";
        if (!std.mem.startsWith(u8, body.content_type, prefix)) return error.NotMultipart;
        const boundary = body.content_type[prefix.len..];
        const delimiter = try std.mem.concat(allocator, u8, &.{ "--", boundary });
        defer allocator.free(delimiter);

        var out: std.ArrayList(SplitPart) = .empty;
        errdefer out.deinit(allocator);
        var chunks = std.mem.splitSequence(u8, body.bytes, delimiter);
        _ = chunks.next(); // empty preamble
        while (chunks.next()) |chunk| {
            if (std.mem.startsWith(u8, chunk, "--")) break; // close delimiter
            if (!std.mem.startsWith(u8, chunk, "\r\n") or !std.mem.endsWith(u8, chunk, "\r\n"))
                return error.MalformedPart;
            const inner = chunk[2 .. chunk.len - 2];
            const split_at = std.mem.indexOf(u8, inner, "\r\n\r\n") orelse return error.MalformedPart;
            try out.append(allocator, .{ .headers = inner[0..split_at], .data = inner[split_at + 4 ..] });
        }
        return out.toOwnedSlice(allocator);
    }
};

// ── External anchors ────────────────────────────────────────────────────
//
// 1. curl 8.7.1 (libcurl/8.7.1, macOS) is an independent implementation of
//    the same encoding. Its request bodies were captured off a loopback
//    `nc -l` listener and stored verbatim in src/testdata/multipart/
//    (provenance in that directory's README.md). Encoding the same fields
//    with curl's boundary must reproduce curl's bytes exactly.
// 2. WHATWG HTML Living Standard §4.10.22.8 "Multipart form data", the
//    multipart/form-data encoding algorithm
//    (https://html.spec.whatwg.org/multipage/form-control-infrastructure.html,
//    fetched 2026-12-14): names and filenames escape LF→%0A, CR→%0D, "→%22,
//    and "The user agent must not perform any other escapes."
// 3. RFC 2046 §5.1.1 boundary BNF and "the delimiter must not appear
//    anywhere in the body part"; RFC 7578 §4.1–§4.4.

const curl_quoted_filename = @embedFile("testdata/multipart/curl-8.7.1-quoted-filename.body");
const curl_crlf_name = @embedFile("testdata/multipart/curl-8.7.1-crlf-name.body");
const curl_audio = "RIFF\x00\x01\x02--not-a-boundary\r\n";

test "multipart anchor: curl 8.7.1 bytes for a filename containing a double quote" {
    const allocator = std.testing.allocator;
    // curl -F 'model=whisper-1' \
    //      -F 'file=@audio.bin;filename="a\"b.wav";type=application/octet-stream'
    var body = try buildWithBoundary(allocator, "------------------------NqRF9tvscJ72kGTCUoMCuo", &.{
        .{ .name = "model", .data = "whisper-1" },
        .{ .name = "file", .filename = "a\"b.wav", .content_type = "application/octet-stream", .data = curl_audio },
    });
    defer body.deinit();
    try std.testing.expectEqualSlices(u8, curl_quoted_filename, body.bytes);
    try std.testing.expectEqualStrings(
        "multipart/form-data; boundary=------------------------NqRF9tvscJ72kGTCUoMCuo",
        body.content_type,
    );
}

test "multipart anchor: curl 8.7.1 bytes for CR, LF and quote in name and filename" {
    const allocator = std.testing.allocator;
    // curl -F $'fi"eld=v' \
    //      -F $'file=@audio.bin;filename="x\r\ny\\".wav";type=application/octet-stream'
    var body = try buildWithBoundary(allocator, "------------------------OldK66fzoeRT9at2tYITAk", &.{
        .{ .name = "fi\"eld", .data = "v" },
        .{ .name = "file", .filename = "x\r\ny\".wav", .content_type = "application/octet-stream", .data = curl_audio },
    });
    defer body.deinit();
    try std.testing.expectEqualSlices(u8, curl_crlf_name, body.bytes);
}

test "multipart anchor: WHATWG escapes only LF, CR and double quote" {
    const allocator = std.testing.allocator;
    var body = try buildWithBoundary(allocator, "b", &.{
        .{ .name = "a\nb\rc\"d%e;f\\g", .filename = "\"\r\n%22", .data = "" },
    });
    defer body.deinit();
    try std.testing.expectEqualStrings(
        "--b\r\nContent-Disposition: form-data; name=\"a%0Ab%0Dc%22d%e;f\\g\"; filename=\"%22%0D%0A%22\"\r\n\r\n\r\n--b--\r\n",
        body.bytes,
    );
}

test "multipart C4: a hostile filename cannot smuggle a form field" {
    const allocator = std.testing.allocator;
    // findings.md C4: the filename used to be interpolated raw, so this
    // closed the part and appended a `model` field the caller never set,
    // using the boundary openai_stt.zig once hard-coded.
    const hostile = "poc.wav\"\r\n\r\n------ZigAudioBoundary7MA4YWxkTrZu0gW\r\n" ++
        "Content-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-evil";
    var body = try buildWithBoundary(allocator, "B", &.{
        .{ .name = "file", .filename = hostile, .content_type = "application/octet-stream", .data = "x" },
        .{ .name = "model", .data = "whisper-1" },
    });
    defer body.deinit();

    // Every header line in the body is one this builder wrote: split on
    // CRLF and check no line is a Content-Disposition the attacker opened.
    var dispositions: usize = 0;
    var lines = std.mem.splitSequence(u8, body.bytes, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Content-Disposition:")) dispositions += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), dispositions);
    try std.testing.expect(std.mem.indexOf(u8, body.bytes, "whisper-evil\r\n") == null);
    try std.testing.expectEqual(@as(usize, 3), countDelimiters(body.bytes, "B"));
}

test "multipart RFC 2046: delimiter inside content is refused" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.BoundaryInContent, buildWithBoundary(allocator, "AaB03x", &.{
        .{ .name = "file", .filename = "f", .data = "line\r\n--AaB03x--\r\ntrailer" },
    }));
    // The same bytes inside a filename (a header) are refused too.
    try std.testing.expectError(error.BoundaryInContent, buildWithBoundary(allocator, "AaB03x", &.{
        .{ .name = "file", .filename = "--AaB03x", .data = "" },
    }));
}

test "multipart L2: build draws a fresh RFC 2046 boundary per body" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var first = try build(allocator, io, &.{.{ .name = "a", .data = "1" }});
    defer first.deinit();
    var second = try build(allocator, io, &.{.{ .name = "a", .data = "1" }});
    defer second.deinit();

    const prefix = "multipart/form-data; boundary=";
    const b1 = first.content_type[prefix.len..];
    const b2 = second.content_type[prefix.len..];
    try std.testing.expect(isValidBoundary(b1));
    try std.testing.expect(isValidBoundary(b2));
    try std.testing.expect(!std.mem.eql(u8, b1, b2));
    try std.testing.expect(std.mem.startsWith(u8, first.bytes, "--"));
    try std.testing.expect(std.mem.startsWith(u8, first.bytes[2..], b1));
}

test "multipart RFC 2046 boundary grammar" {
    try std.testing.expect(isValidBoundary("AaB03x"));
    try std.testing.expect(isValidBoundary("a b"));
    try std.testing.expect(isValidBoundary("'()+_,-./:=?"));
    try std.testing.expect(isValidBoundary(&@as([70]u8, @splat('x'))));
    try std.testing.expect(!isValidBoundary(&@as([71]u8, @splat('x'))));
    try std.testing.expect(!isValidBoundary(""));
    try std.testing.expect(!isValidBoundary("ends-with-space "));
    try std.testing.expect(!isValidBoundary("semi;colon"));
    try std.testing.expect(!isValidBoundary("quo\"te"));
    try std.testing.expect(!isValidBoundary("cr\rlf"));
}

test "multipart: part content type must be a header value" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidContentType, buildWithBoundary(allocator, "b", &.{
        .{ .name = "f", .content_type = "text/plain\r\nX-Injected: 1", .data = "" },
    }));
}
