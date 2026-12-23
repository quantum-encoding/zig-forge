const std = @import("std");
const zig_inflate = @import("zig_inflate");
const lexer = @import("lexer.zig");
const objects = @import("objects.zig");

/// Decode a stream's data according to the `/Filter` entry of its dictionary.
///
/// `/Filter` is either one name or an array of names applied in order; both
/// spellings are common (`/Filter/FlateDecode`, `/Filter[/FlateDecode]`). A
/// filter this engine cannot apply is an error, never the undecoded bytes:
/// compressed data handed on as if it were decoded gets lexed as PDF syntax by
/// the caller. Caller owns the result.
pub fn decodeStream(allocator: std.mem.Allocator, dict_bytes: []const u8, data: []const u8) ![]u8 {
    var parser = objects.DictParser.init(dict_bytes);
    const filter_obj = parser.get("Filter") orelse return allocator.dupe(u8, data);

    switch (filter_obj) {
        .name => |name| return applyFilter(allocator, name, data),
        .array => |names| {
            var current = try allocator.dupe(u8, data);
            errdefer allocator.free(current);

            var lex = lexer.Lexer.init(names);
            while (lex.next()) |token| {
                if (token.tag != .name) return error.UnsupportedFilter;
                const decoded = try applyFilter(allocator, token.nameValue(), current);
                allocator.free(current);
                current = decoded;
            }
            return current;
        },
        .null_obj => return allocator.dupe(u8, data),
        else => return error.UnsupportedFilter,
    }
}

fn applyFilter(allocator: std.mem.Allocator, name: []const u8, data: []const u8) ![]u8 {
    if (std.mem.eql(u8, name, "FlateDecode") or std.mem.eql(u8, name, "Fl")) {
        return FlateDecode.decode(allocator, data);
    } else if (std.mem.eql(u8, name, "ASCII85Decode") or std.mem.eql(u8, name, "A85")) {
        return Ascii85Decode.decode(allocator, data);
    } else if (std.mem.eql(u8, name, "ASCIIHexDecode") or std.mem.eql(u8, name, "AHx")) {
        return AsciiHexDecode.decode(allocator, data);
    }
    return error.UnsupportedFilter;
}

/// FlateDecode: a zlib stream, or raw deflate from writers that leave the
/// zlib header out.
///
/// The Adler-32 is not compared, on purpose: files with a wrong one are
/// common and every PDF viewer opens them. A stream that is malformed or cut
/// short is an error.
pub const FlateDecode = struct {
    /// Most bytes one stream may inflate to: a few KB can claim gigabytes.
    pub const max_output: usize = 256 * 1024 * 1024;

    pub const Error = error{ OutOfMemory, StreamTooLarge, ZlibDecompressFailed };

    /// Caller owns the result.
    pub fn decode(allocator: std.mem.Allocator, compressed: []const u8) Error![]u8 {
        return decodeLimited(allocator, compressed, max_output);
    }

    fn decodeLimited(allocator: std.mem.Allocator, compressed: []const u8, max: usize) Error![]u8 {
        if (compressed.len == 0) return allocator.alloc(u8, 0);
        return inflate(allocator, compressed, .zlib, max) catch |err| switch (err) {
            error.ZlibDecompressFailed => inflate(allocator, compressed, .raw, max),
            else => |e| e,
        };
    }

    fn inflate(allocator: std.mem.Allocator, compressed: []const u8, container: std.compress.flate.Container, max: usize) Error![]u8 {
        const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(window);
        var in: std.Io.Reader = .fixed(compressed);
        var decompress: zig_inflate.Decoder = .init(&in, container, window);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        decompress.reader.appendRemaining(allocator, &out, .limited(max + 1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.StreamTooLarge,
            error.ReadFailed => error.ZlibDecompressFailed,
        };
        if (out.items.len == 0) return error.ZlibDecompressFailed;
        return out.toOwnedSlice(allocator);
    }
};

/// ASCII85 decoder (base-85 encoding)
pub const Ascii85Decode = struct {
    pub fn decode(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);

        var i: usize = 0;
        while (i < encoded.len) {
            // Skip whitespace
            while (i < encoded.len and isWhitespace(encoded[i])) : (i += 1) {}
            if (i >= encoded.len) break;

            // Check for end marker ~>
            if (encoded[i] == '~') break;

            // Special case: 'z' = 4 zero bytes
            if (encoded[i] == 'z') {
                try result.appendNTimes(allocator, 4, 0);
                i += 1;
                continue;
            }

            // Read up to 5 characters
            var group: [5]u8 = .{ 'u', 'u', 'u', 'u', 'u' }; // 'u' = 117, padding
            var count: usize = 0;

            while (count < 5 and i < encoded.len) {
                const c = encoded[i];
                if (c == '~') break;
                if (!isWhitespace(c)) {
                    // Valid ASCII85 data characters are '!'(33)..'u'(117).
                    // ('z' shorthand is only valid at group start, handled above.)
                    if (c < '!' or c > 'u') return error.InvalidAscii85Char;
                    group[count] = c;
                    count += 1;
                }
                i += 1;
            }

            if (count < 2) break;

            // Decode group. Accumulate in u64 so a group of high characters
            // (e.g. "uuuuu") cannot overflow before we range-check it — a full
            // 5-character group must encode a value that fits in u32.
            var value: u64 = 0;
            for (group) |ch| {
                value = value * 85 + (ch - 33);
            }
            if (value > 0xFFFFFFFF) return error.InvalidAscii85Group;

            // Output bytes (count-1 bytes for count input chars)
            const output_count = count - 1;
            var bytes: [4]u8 = undefined;
            bytes[0] = @intCast((value >> 24) & 0xFF);
            bytes[1] = @intCast((value >> 16) & 0xFF);
            bytes[2] = @intCast((value >> 8) & 0xFF);
            bytes[3] = @intCast(value & 0xFF);

            try result.appendSlice(allocator, bytes[0..output_count]);
        }

        return result.toOwnedSlice(allocator);
    }

    fn isWhitespace(ch: u8) bool {
        return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
    }
};

/// ASCIIHex decoder
pub const AsciiHexDecode = struct {
    pub fn decode(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);

        var i: usize = 0;
        while (i < encoded.len) {
            // Skip whitespace
            while (i < encoded.len and isWhitespace(encoded[i])) : (i += 1) {}
            if (i >= encoded.len) break;

            // Check for end marker >
            if (encoded[i] == '>') break;

            // Read two hex digits
            const high = hexValue(encoded[i]) orelse break;
            i += 1;

            // Skip whitespace
            while (i < encoded.len and isWhitespace(encoded[i])) : (i += 1) {}

            var low: u8 = 0;
            if (i < encoded.len and encoded[i] != '>') {
                low = hexValue(encoded[i]) orelse 0;
                i += 1;
            }

            try result.append(allocator, (high << 4) | low);
        }

        return result.toOwnedSlice(allocator);
    }

    fn hexValue(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }

    fn isWhitespace(ch: u8) bool {
        return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
    }
};

/// Apply predictor (PNG/TIFF style) to decoded data
pub const Predictor = struct {
    /// PNG predictor types
    pub const PngFilter = enum(u8) {
        none = 0,
        sub = 1,
        up = 2,
        average = 3,
        paeth = 4,
    };

    /// Apply PNG predictor to data
    pub fn decodePng(
        allocator: std.mem.Allocator,
        data: []const u8,
        columns: usize,
        colors: usize,
        bits_per_component: usize,
    ) ![]u8 {
        const bytes_per_pixel = (colors * bits_per_component + 7) / 8;
        const row_bytes = (columns * colors * bits_per_component + 7) / 8;
        const row_with_filter = row_bytes + 1; // +1 for filter byte

        if (data.len % row_with_filter != 0) {
            return error.InvalidPredictorData;
        }

        const num_rows = data.len / row_with_filter;
        var output = try allocator.alloc(u8, num_rows * row_bytes);
        errdefer allocator.free(output);

        var prev_row: ?[]const u8 = null;

        for (0..num_rows) |row| {
            const src_start = row * row_with_filter;
            // Reject invalid predictor bytes (>4) from attacker-controlled data
            // rather than @enumFromInt, which is illegal-behavior / UB on a bad tag.
            // (std.enums.fromInt returns null for a value with no matching tag;
            // std.meta.intToEnum was removed in Zig 0.16.)
            const filter_type: PngFilter = std.enums.fromInt(PngFilter, data[src_start]) orelse return error.InvalidPredictorData;
            const src_row = data[src_start + 1 .. src_start + row_with_filter];
            const dst_row = output[row * row_bytes .. (row + 1) * row_bytes];

            switch (filter_type) {
                .none => @memcpy(dst_row, src_row),
                .sub => {
                    for (0..row_bytes) |i| {
                        const left: u8 = if (i >= bytes_per_pixel) dst_row[i - bytes_per_pixel] else 0;
                        dst_row[i] = src_row[i] +% left;
                    }
                },
                .up => {
                    for (0..row_bytes) |i| {
                        const up: u8 = if (prev_row) |p| p[i] else 0;
                        dst_row[i] = src_row[i] +% up;
                    }
                },
                .average => {
                    for (0..row_bytes) |i| {
                        const left: u16 = if (i >= bytes_per_pixel) dst_row[i - bytes_per_pixel] else 0;
                        const up: u16 = if (prev_row) |p| p[i] else 0;
                        dst_row[i] = src_row[i] +% @as(u8, @intCast((left + up) / 2));
                    }
                },
                .paeth => {
                    for (0..row_bytes) |i| {
                        const a: i16 = if (i >= bytes_per_pixel) dst_row[i - bytes_per_pixel] else 0;
                        const b: i16 = if (prev_row) |p| p[i] else 0;
                        const cc: i16 = if (i >= bytes_per_pixel and prev_row != null) prev_row.?[i - bytes_per_pixel] else 0;
                        dst_row[i] = src_row[i] +% @as(u8, @intCast(paethPredictor(a, b, cc)));
                    }
                },
            }

            prev_row = dst_row;
        }

        return output;
    }

    fn paethPredictor(a: i16, b: i16, cc: i16) i16 {
        const p = a + b - cc;
        const pa = @abs(p - a);
        const pb = @abs(p - b);
        const pc = @abs(p - cc);

        if (pa <= pb and pa <= pc) return a;
        if (pb <= pc) return b;
        return cc;
    }
};

// === Tests ===

test "ascii hex decode" {
    const encoded = "48454C4C4F>";
    const decoded = try AsciiHexDecode.decode(std.testing.allocator, encoded);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("HELLO", decoded);
}

test "ascii hex decode with whitespace" {
    const encoded = "48 45 4C 4C 4F>";
    const decoded = try AsciiHexDecode.decode(std.testing.allocator, encoded);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("HELLO", decoded);
}

test "ascii85 decode" {
    // Known value: decode produces "test" (lowercase) from "FCfN8"
    const encoded = "FCfN8~>";
    const decoded = try Ascii85Decode.decode(std.testing.allocator, encoded);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("test", decoded);
}

test "ascii85 rejects out-of-range characters" {
    // A byte below '!' (33) would underflow the (ch - 33) subtraction; a byte
    // above 'u' (117) would overflow the group value. Both must be rejected
    // rather than panicking / producing garbage on hostile PDF input.
    // '\x01' (1) is below '!' (33)
    try std.testing.expectError(error.InvalidAscii85Char, Ascii85Decode.decode(std.testing.allocator, "FCf\x01N~>"));
    // '{' (123) is above 'u' (117)
    try std.testing.expectError(error.InvalidAscii85Char, Ascii85Decode.decode(std.testing.allocator, "FC{fN~>"));
}

test "ascii85 rejects overflowing group" {
    // "s8W-\"" and similar are valid; a full group of the maximum digit 'u'
    // encodes 85^5 - 1 which exceeds 0xFFFFFFFF and must be rejected.
    try std.testing.expectError(error.InvalidAscii85Group, Ascii85Decode.decode(std.testing.allocator, "uuuuu~>"));
}

test "png predictor rejects invalid filter byte" {
    // Filter byte 5 is not a valid PNG predictor (0..4). Must error, not panic
    // or hit UB, when it comes from attacker-controlled decompressed data.
    const bad = [_]u8{ 5, 0x00 }; // 1 filter byte + 1 data byte, columns=1
    try std.testing.expectError(error.InvalidPredictorData, Predictor.decodePng(std.testing.allocator, &bad, 1, 1, 8));
}

test "flatedecode basic" {
    // zlib compressed "Hello World"
    const compressed = [_]u8{
        0x78, 0x9c, 0xf3, 0x48, 0xcd, 0xc9, 0xc9, 0x57,
        0x08, 0xcf, 0x2f, 0xca, 0x49, 0x01, 0x00, 0x18,
        0x0b, 0x04, 0x1d,
    };

    const decompressed = try FlateDecode.decode(std.testing.allocator, &compressed);
    defer std.testing.allocator.free(decompressed);
    try std.testing.expectEqualStrings("Hello World", decompressed);
}

test "flatedecode: a wrong checksum is tolerated, a cut stream and a bomb are not" {
    const a = std.testing.allocator;
    var bytes = zlib_ends_cr;
    bytes[bytes.len - 1] ^= 0x01;
    const got = try FlateDecode.decode(a, &bytes);
    defer a.free(got);
    try std.testing.expectEqualStrings(text_ends_cr, got);
    try std.testing.expectError(error.ZlibDecompressFailed, FlateDecode.decode(a, zlib_ends_cr[0 .. zlib_ends_cr.len / 2]));
    const exact = try FlateDecode.decodeLimited(a, &zlib_ends_cr, text_ends_cr.len);
    a.free(exact);
    try std.testing.expectError(error.StreamTooLarge, FlateDecode.decodeLimited(a, &zlib_ends_cr, text_ends_cr.len - 1));
}

// Stream fixtures. The compressed bytes are CPython `zlib.compress` output (an
// implementation independent of this engine), chosen so that the final checksum
// byte is an end-of-line character: `zlib_ends_cr` ends in 0x0D and
// `zlib_ends_lf` in 0x0A. A stream reader that trims EOLs off the data cuts the
// checksum and the stream fails to decode.
const zlib_ends_cr = [_]u8{ 0x78, 0x9c, 0x73, 0x0a, 0x51, 0xd0, 0x77, 0x33, 0x54, 0x30, 0x34, 0x52, 0x08, 0x49, 0x53, 0xd0, 0x48, 0xcc, 0x4b, 0xce, 0xc8, 0x2f, 0x52, 0x30, 0xaa, 0xd3, 0x54, 0x08, 0xc9, 0x52, 0x70, 0x0d, 0x01, 0x00, 0x75, 0xbe, 0x08, 0x0d };
const text_ends_cr = "BT /F1 12 Tf (anchor 2~) Tj ET";
const zlib_ends_lf = [_]u8{ 0x78, 0x9c, 0x73, 0x0a, 0x51, 0xd0, 0x77, 0x33, 0x54, 0x30, 0x34, 0x52, 0x08, 0x49, 0x53, 0xd0, 0x48, 0xcc, 0x4b, 0xce, 0xc8, 0x2f, 0x52, 0xd0, 0xaf, 0xd3, 0x54, 0x08, 0xc9, 0x52, 0x70, 0x0d, 0x01, 0x00, 0x75, 0xa3, 0x08, 0x0a };
const text_ends_lf = "BT /F1 12 Tf (anchor /~) Tj ET";

fn expectStreamDecodes(comptime object: []const u8, expected: []const u8) !void {
    var lex = lexer.Lexer.init(object);
    const obj = try objects.Object.parse(&lex);
    try std.testing.expect(obj == .stream);
    const decoded = try decodeStream(std.testing.allocator, obj.stream.dict, obj.stream.data);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings(expected, decoded);
}

test "/Filter given as an array is applied" {
    // The spelling iText, ReportLab and Oracle's PDF driver write.
    try expectStreamDecodes("<</Filter[/FlateDecode]/Length 38>>stream\n" ++ zlib_ends_cr ++ "\nendstream", text_ends_cr);
    try expectStreamDecodes("<</Length 38/Filter/FlateDecode>>stream\r\n" ++ zlib_ends_lf ++ "\r\nendstream", text_ends_lf);
}

test "filter chain is applied in order" {
    const hex = comptime blk: {
        var out: [zlib_ends_cr.len * 2 + 1]u8 = undefined;
        const digits = "0123456789abcdef";
        for (zlib_ends_cr, 0..) |b, i| {
            out[i * 2] = digits[b >> 4];
            out[i * 2 + 1] = digits[b & 0xF];
        }
        out[out.len - 1] = '>';
        break :blk out;
    };
    try expectStreamDecodes("<</Filter [ /ASCIIHexDecode /FlateDecode ] /Length 77>>stream\n" ++ hex ++ "\nendstream", text_ends_cr);
}

test "stream data whose last byte is an EOL character survives" {
    // Direct /Length: the extent is exact whatever the bytes are.
    try expectStreamDecodes("<</Length 38/Filter/FlateDecode>>stream\n" ++ zlib_ends_cr ++ "\nendstream", text_ends_cr);
    try expectStreamDecodes("<</Length 38/Filter/FlateDecode>>stream\n" ++ zlib_ends_lf ++ "\nendstream", text_ends_lf);
    // Cases only /Length gets right: no EOL before `endstream` after data that
    // ends in one, and unfiltered data that contains the word itself.
    try expectStreamDecodes("<</Length 38/Filter/FlateDecode>>stream\n" ++ zlib_ends_lf ++ "endstream", text_ends_lf);
    try expectStreamDecodes("<</Length 24>>stream\n(endstream) Tj (more) Tj\nendstream", "(endstream) Tj (more) Tj");
    // Indirect /Length, which the object parser cannot resolve: the data runs
    // to `endstream` less one EOL byte, so a data byte is never trimmed.
    try expectStreamDecodes("<</Length 9 0 R/Filter/FlateDecode>>stream\n" ++ zlib_ends_cr ++ "\nendstream", text_ends_cr);
    try expectStreamDecodes("<</Length 9 0 R/Filter/FlateDecode>>stream\r\n" ++ zlib_ends_lf ++ "\r\nendstream", text_ends_lf);
    // A /Length that lies falls back the same way.
    try expectStreamDecodes("<</Length 5/Filter/FlateDecode>>stream\n" ++ zlib_ends_cr ++ "\nendstream", text_ends_cr);
}

test "a filter that cannot be applied is an error, never the raw bytes" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedFilter, decodeStream(a, "/Filter/LZWDecode", &zlib_ends_cr));
    try std.testing.expectError(error.UnsupportedFilter, decodeStream(a, "/Filter[/FlateDecode/DCTDecode]", &zlib_ends_cr));
    try std.testing.expectError(error.UnsupportedFilter, decodeStream(a, "/Filter 12 0 R", &zlib_ends_cr));
}

test "a FlateDecode stream that lacks its last bytes is an error" {
    const a = std.testing.allocator;
    for (0..zig_inflate.testing.samples) |n| {
        const whole = try zig_inflate.testing.sample(a, .zlib, n);
        defer a.free(whole);
        a.free(try FlateDecode.decode(a, whole));
        // The last four bytes are the checksum, and without them it is cut short too.
        for (1..41) |cut| try std.testing.expectError(error.ZlibDecompressFailed, FlateDecode.decode(a, whole[0 .. whole.len - cut]));
    }
}
