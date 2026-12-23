//! Text encodings of binary data: everything base64, base32 and basenc do.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const out = core.out;

pub const Code = enum {
    base64,
    base64url,
    base32,
    base32hex,
    base16,
    base2msbf,
    base2lsbf,
    z85,

    fn info(c: Code) Info {
        return switch (c) {
            .base64 => .bits(6, 3, 4, std.ascii.uppercase ++ std.ascii.lowercase ++ "0123456789+/"),
            .base64url => .bits(6, 3, 4, std.ascii.uppercase ++ std.ascii.lowercase ++ "0123456789-_"),
            .base32 => .bits(5, 5, 8, std.ascii.uppercase ++ "234567"),
            .base32hex => .bits(5, 5, 8, "0123456789" ++ std.ascii.uppercase[0..22]),
            .base16 => .bits(4, 1, 2, "0123456789ABCDEF"),
            .base2msbf, .base2lsbf => .bits(1, 1, 8, "01"),
            .z85 => .bits(0, 4, 5, "0123456789" ++ std.ascii.lowercase ++ std.ascii.uppercase ++ ".-:+=^!/*?&<>()[]{}@%$#"),
        };
    }
};

const Info = struct {
    /// Bits per symbol; 0 for Z85, whose symbols are base-85 digits.
    bit: u4,
    /// Bytes and symbols in a group.
    in: usize,
    out: usize,
    alphabet: []const u8,

    fn bits(bit: u4, in: usize, o: usize, alphabet: []const u8) Info {
        return .{ .bit = bit, .in = in, .out = o, .alphabet = alphabet };
    }
};

const none = 0xff;

/// The value of each symbol, `none` for the other bytes.
fn values(comptime c: Code) [256]u8 {
    @setEvalBranchQuota(4000);
    var t: [256]u8 = @splat(none);
    for (c.info().alphabet, 0..) |s, i| {
        t[s] = i;
        if (c == .base16) t[std.ascii.toLower(s)] = i;
    }
    return t;
}

/// Input is taken in pieces of this size: a whole number of groups of every code.
const piece = 30 * 1024;

var in_buf: [piece]u8 = undefined;
var enc_buf: [piece * 8]u8 = undefined;

// ── Encoding ────────────────────────────────────────────────────────────────

/// Encode one piece. Only the last piece may end with an incomplete group.
fn encode(comptime c: Code, dst: []u8, src: []const u8) []const u8 {
    const g = comptime c.info();
    var o: usize = 0;
    var i: usize = 0;
    while (i + g.in <= src.len) : (i += g.in) {
        const s = src[i..][0..g.in];
        const d = dst[o..][0..g.out];
        o += g.out;
        if (c == .z85) {
            var v = std.mem.readInt(u32, s, .big);
            var k: usize = 5;
            while (k > 0) : (v /= 85) {
                k -= 1;
                d[k] = g.alphabet[v % 85];
            }
        } else if (c == .base2lsbf) {
            for (d, 0..) |*x, k| x.* = '0' + (s[0] >> @intCast(k) & 1);
        } else {
            var v: u64 = 0;
            for (s) |x| v = v << 8 | x;
            inline for (0..g.out) |k| {
                d[k] = g.alphabet[v >> ((g.out - 1 - k) * g.bit) & ((1 << g.bit) - 1)];
            }
        }
    }
    const rest = src[i..];
    if (rest.len > 0) {
        var s: [8]u8 = @splat(0);
        @memcpy(s[0..rest.len], rest);
        const full = encode(c, dst[o..], s[0..g.in]).len;
        const used = (rest.len * 8 + g.bit - 1) / @max(g.bit, 1);
        @memset(dst[o + used .. o + full], '=');
        o += full;
    }
    return dst[0..o];
}

/// Encode everything from `fd`, starting a new line after `wrap` symbols unless 0.
fn encodeAll(comptime c: Code, fd: sys.fd_t, wrap: u64) u8 {
    var column: u64 = 0;
    while (true) {
        const n = sys.readFull(fd, &in_buf) catch |e| core.dieErr(1, e, "read error", .{});
        if (c == .z85 and n % 4 != 0)
            core.die(1, "invalid input (length must be multiple of 4 characters)", .{});
        var text = encode(c, &enc_buf, in_buf[0..n]);
        if (wrap == 0) {
            out.write(text);
        } else while (text.len > 0) {
            if (column == wrap) {
                out.byte('\n');
                column = 0;
            }
            const k: usize = @intCast(@min(wrap - column, text.len));
            out.write(text[0..k]);
            column += k;
            text = text[k..];
        }
        if (n < in_buf.len or out.failed()) break;
    }
    if (column > 0) out.byte('\n');
    return 0;
}

// ── Decoding ────────────────────────────────────────────────────────────────

/// Decode one complete group. Bytes that were certain before the group turned out
/// to be wrong are still put in `dst`, as GNU does; `len` counts them.
fn decodeGroup(comptime c: Code, dst: []u8, s: []const u8, len: *usize) bool {
    const g = comptime c.info();
    const table = comptime values(c);
    len.* = 0;
    if (c == .z85) {
        var v: u64 = 0;
        for (s) |x| {
            if (table[x] == none) return false;
            v = v * 85 + table[x];
        }
        std.mem.writeInt(u32, dst[0..4], std.math.cast(u32, v) orelse return false, .big);
        len.* = 4;
        return true;
    }
    if (c == .base2lsbf) {
        var v: u8 = 0;
        for (s, 0..) |x, k| {
            if (table[x] == none) return false;
            v |= table[x] << @intCast(k);
        }
        dst[0] = v;
        len.* = 1;
        return true;
    }
    var acc: u16 = 0;
    var have: u5 = 0;
    for (s, 0..) |x, k| {
        const v = table[x];
        if (v == none) {
            // Only padding may follow, it must not come too early or leave an
            // impossible number of symbols, and the unused bits must be zero.
            if (x != '=' or len.* == 0 or have >= g.bit or acc & ((@as(u16, 1) << @intCast(have)) - 1) != 0) return false;
            for (s[k..]) |y| if (y != '=') return false;
            return true;
        }
        acc = acc << g.bit | v;
        have += g.bit;
        if (have >= 8) {
            have -= 8;
            dst[len.*] = @truncate(acc >> @intCast(have));
            len.* += 1;
        }
    }
    return true;
}

fn invalid() noreturn {
    core.die(1, "invalid input", .{});
}

/// Decode everything from `fd`. Newlines are always skipped, and with `lenient`
/// so is every other byte that is no symbol.
fn decodeAll(comptime c: Code, fd: sys.fd_t, lenient: bool) u8 {
    const g = comptime c.info();
    const table = comptime values(c);
    const padded = g.bit == 5 or g.bit == 6;
    // Symbols waiting to be decoded, starting with an unfinished group.
    const syms = &enc_buf;
    var held: usize = 0;
    while (true) {
        const n = sys.read(fd, &in_buf) catch |e| core.dieErr(1, e, "read error", .{});
        if (n == 0) break;
        if (lenient) {
            for (in_buf[0..n]) |x| if (table[x] != none or (padded and x == '=')) {
                syms[held] = x;
                held += 1;
            };
        } else {
            var rest: []const u8 = in_buf[0..n];
            while (rest.len > 0) {
                const k = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                @memcpy(syms[held..][0..k], rest[0..k]);
                held += k;
                rest = rest[@min(k + 1, rest.len)..];
            }
        }
        const used = held - held % g.out;
        decodeGroups(c, syms[0..used]);
        std.mem.copyForwards(u8, syms[0 .. held - used], syms[used..held]);
        held -= used;
        if (out.failed()) return 0;
    }
    if (held == 0) return 0;
    if (!padded) invalid();
    // Missing padding is supplied, but not completed.
    const cut = std.mem.indexOfScalar(u8, syms[0..held], '=') != null;
    if (cut and g.bit == 5) invalid();
    var last: [8]u8 = @splat('=');
    @memcpy(last[0..held], syms[0..held]);
    var b: [8]u8 = undefined;
    var len: usize = 0;
    const good = decodeGroup(c, &b, last[0..g.out], &len);
    out.write(b[0..len]);
    if (!good or cut) invalid();
    return 0;
}

fn decodeGroups(comptime c: Code, s: []const u8) void {
    const g = comptime c.info();
    const table = comptime values(c);
    var b: [6 * 1024]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += g.out) {
        if (b.len - n < 8) {
            out.write(b[0..n]);
            n = 0;
        }
        const x = s[i..][0..g.out];
        if (g.bit == 6) {
            const v = [4]u8{ table[x[0]], table[x[1]], table[x[2]], table[x[3]] };
            if ((v[0] | v[1] | v[2] | v[3]) & 0xc0 == 0) {
                const w = @as(u32, v[0]) << 18 | @as(u32, v[1]) << 12 | @as(u32, v[2]) << 6 | v[3];
                std.mem.writeInt(u24, b[n..][0..3], @intCast(w), .big);
                n += 3;
                continue;
            }
        }
        var len: usize = 0;
        const good = decodeGroup(c, b[n..], x, &len);
        n += len;
        if (!good) {
            out.write(b[0..n]);
            invalid();
        }
    }
    out.write(b[0..n]);
}

// ── Command line ────────────────────────────────────────────────────────────

const O = enum { decode, ignore, wrap, base64, base64url, base32, base32hex, base16, base2msbf, base2lsbf, z85, help, version };
const P = core.opts.Parser(O);
const common = [_]P.Opt{
    .{ .id = .decode, .s = 'd', .l = "decode" },
    .{ .id = .ignore, .s = 'i', .l = "ignore-garbage" },
    .{ .id = .wrap, .s = 'w', .l = "wrap", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};
const codes = [_]P.Opt{
    .{ .id = .base64, .l = "base64" },
    .{ .id = .base64url, .l = "base64url" },
    .{ .id = .base32, .l = "base32" },
    .{ .id = .base32hex, .l = "base32hex" },
    .{ .id = .base16, .l = "base16" },
    .{ .id = .base2msbf, .l = "base2msbf" },
    .{ .id = .base2lsbf, .l = "base2lsbf" },
    .{ .id = .z85, .l = "z85" },
};
const with_codes = common ++ codes;

/// The whole utility. With `fixed` null the options choose the code.
pub fn main(comptime fixed: ?Code, args: []const []const u8) u8 {
    var code: ?Code = fixed;
    var decoding = false;
    var lenient = false;
    var wrap: u64 = 76;
    var p: P = .init(args, if (fixed == null) &with_codes else &common);
    while (p.next()) |o| switch (o.id) {
        .decode => decoding = true,
        .ignore => lenient = true,
        .wrap => wrap = parseWrap(o.value.?),
        .help => core.help(),
        .version => core.version(),
        inline else => |t| code = @field(Code, @tagName(t)),
    };
    const chosen = code orelse core.usageErr(1, "missing encoding type", .{});
    const files = p.operands.items;
    if (files.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(files[1])});

    var fd: sys.fd_t = 0;
    if (files.len == 1 and !std.mem.eql(u8, files[0], "-")) {
        fd = sys.open(files[0], .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(files[0])});
        sys.adviseSequential(fd);
    }
    switch (chosen) {
        inline else => |t| {
            if (fixed != null and t != fixed.?) unreachable;
            return if (decoding) decodeAll(t, fd, lenient) else encodeAll(t, fd, wrap);
        },
    }
}

/// Columns per line; 0, or a number too big to count, for no limit.
fn parseWrap(s: []const u8) u64 {
    var v: []const u8 = std.mem.trimStart(u8, s, " \t\n\x0b\x0c\r");
    if (v.len > 0 and v[0] == '+') v = v[1..];
    var n: u64 = 0;
    for (v) |ch| {
        if (!std.ascii.isDigit(ch)) break;
        n = n *| 10 +| (ch - '0');
    } else if (v.len > 0) return if (n > std.math.maxInt(i64)) 0 else n;
    core.die(1, "invalid wrap size: {f}", .{core.q(s)});
}

// ── Tests against published vectors ─────────────────────────────────────────

test "RFC 4648 section 10 and ZeroMQ RFC 32" {
    const f = [_][]const u8{ "", "f", "fo", "foo", "foob", "fooba", "foobar" };
    const want = .{
        .{ .base64, [_][]const u8{ "", "Zg==", "Zm8=", "Zm9v", "Zm9vYg==", "Zm9vYmE=", "Zm9vYmFy" } },
        .{ .base32, [_][]const u8{ "", "MY======", "MZXQ====", "MZXW6===", "MZXW6YQ=", "MZXW6YTB", "MZXW6YTBOI======" } },
        .{ .base32hex, [_][]const u8{ "", "CO======", "CPNG====", "CPNMU===", "CPNMUOG=", "CPNMUOJ1", "CPNMUOJ1E8======" } },
        .{ .base16, [_][]const u8{ "", "66", "666F", "666F6F", "666F6F62", "666F6F6261", "666F6F626172" } },
    };
    var b: [64]u8 = undefined;
    inline for (want) |w| for (f, w[1]) |plain, text| {
        try std.testing.expectEqualStrings(text, encode(w[0], &b, plain));
    };
    try std.testing.expectEqualStrings("HelloWorld", encode(.z85, &b, "\x86\x4F\xD2\x6F\xB5\x59\xF7\x5B"));
}

test "groups that are not what an encoder writes are refused" {
    var b: [8]u8 = undefined;
    var n: usize = 0;
    try std.testing.expect(decodeGroup(.base64, &b, "Zg==", &n));
    try std.testing.expectEqualStrings("f", b[0..n]);
    for ([_][]const u8{ "Zh==", "Zm9=", "Z===", "====", "Zg=v", "=g==", "Z\x00==" }) |s|
        try std.testing.expect(!decodeGroup(.base64, &b, s, &n));
    for ([_][]const u8{ "M=======", "MZX=====", "MZXW6Y==", "MZXW6YT=", "MZ======" }) |s|
        try std.testing.expect(!decodeGroup(.base32, &b, s, &n));
    // Above 0xffffffff
    try std.testing.expect(!decodeGroup(.z85, &b, "#####", &n));
}
