//! Printing and checking of checksums: everything md5sum, sha*sum, b2sum, sum,
//! cksum and hashsum have in common.
//!
//! A check succeeds only if at least one listed file was read to its end and
//! matched, and none failed. Every other outcome gives a non-zero status.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const hash = @import("hash.zig");
const Alg = hash.Alg;
const out = core.out;

pub const Kind = enum {
    /// One algorithm, "HASH  FILE" lines: md5sum and the like.
    single,
    /// b2sum: as `single`, with a digest length.
    sized,
    /// cksum: any algorithm, BSD-style lines unless told otherwise.
    any,
};

pub const Config = struct {
    kind: Kind,
    alg: Alg,
    /// Digest length in bytes; 0 for the algorithm's own.
    size: usize = 0,

    base64: bool = false,
    raw: bool = false,
    tag: bool = false,
    binary: bool = false,
    delim: u8 = '\n',
    /// False if cksum has to take the algorithm from each line it checks.
    alg_given: bool = true,

    ignore_missing: bool = false,
    quiet: bool = false,
    status: bool = false,
    strict: bool = false,
    warn: bool = false,

    fn digestBytes(c: *const Config) usize {
        return if (c.size == 0) c.alg.bytes() else c.size;
    }
};

var io_buf: [128 * 1024]u8 = undefined;

const Digest = struct { bytes: [hash.max_bytes]u8 = undefined, len: u64 = 0 };

fn hashFd(alg: Alg, size: usize, fd: sys.fd_t) sys.Error!Digest {
    var h: hash.Hasher = .init(alg, size);
    while (true) {
        const n = try sys.read(fd, &io_buf);
        if (n == 0) break;
        h.update(io_buf[0..n]);
    }
    var d: Digest = .{ .len = h.len };
    h.final(&d.bytes);
    return d;
}

/// Hash a named file, or standard input for "-".
fn hashFile(alg: Alg, size: usize, path: []const u8) sys.Error!Digest {
    if (std.mem.eql(u8, path, "-")) return hashFd(alg, size, 0);
    const fd = try sys.open(path, .{});
    defer sys.close(fd);
    sys.adviseSequential(fd);
    return hashFd(alg, size, fd);
}

// ── Printing ────────────────────────────────────────────────────────────────

/// Print the checksum of every file, or of standard input. Returns the status.
pub fn print(c: *const Config, files: []const []const u8) u8 {
    var status: u8 = 0;
    const list: []const []const u8 = if (files.len == 0) &.{"-"} else files;
    for (list) |f| {
        const d = hashFile(c.alg, c.digestBytes(), f) catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            status = 1;
            continue;
        };
        if (c.raw) {
            out.write(d.bytes[0..c.digestBytes()]);
            continue;
        }
        if (c.alg.isLegacy()) {
            sumLine(c, &d, if (files.len == 0) null else f);
        } else {
            digestLine(c, &d, f);
        }
        if (out.failed()) break;
    }
    return if (closeInput(list)) status else 1;
}

/// Close standard input if it was one of the files, which shows an error that
/// reading it did not.
fn closeInput(files: []const []const u8) bool {
    for (files) |f| if (std.mem.eql(u8, f, "-")) {
        sys.closeChecked(0) catch |e| {
            core.fail(e, "standard input", .{});
            return false;
        };
        break;
    };
    return true;
}

/// "SUM SIZE [FILE]", with the size in bytes or in blocks.
fn sumLine(c: *const Config, d: *const Digest, file: ?[]const u8) void {
    const wide = std.mem.readInt(u32, d.bytes[0..4], .big);
    switch (c.alg) {
        .bsd => out.print("{d:0>5} {d:>5}", .{ wide >> 16, blocks(d.len, 1024) }),
        .sysv => out.print("{d} {d}", .{ wide >> 16, blocks(d.len, 512) }),
        else => out.print("{d} {d}", .{ wide, d.len }),
    }
    if (file) |f| {
        out.byte(' ');
        out.write(f);
    }
    out.byte(c.delim);
}

fn blocks(n: u64, size: u64) u64 {
    return n / size + @intFromBool(n % size != 0);
}

fn digestLine(c: *const Config, d: *const Digest, file: []const u8) void {
    const escape = c.delim == '\n' and needsEscape(file);
    const bytes = d.bytes[0..c.digestBytes()];
    if (escape) out.byte('\\');
    if (c.tag) {
        out.write(c.alg.tag());
        if (c.alg == .blake2b and bytes.len < hash.max_bytes) out.print("-{d}", .{bytes.len * 8});
        out.write(" (");
        putName(file, escape);
        out.write(") = ");
    }
    if (c.base64) {
        var b: [base64_max]u8 = undefined;
        out.write(base64.encode(&b, bytes));
    } else {
        for (bytes) |x| out.write(&std.fmt.bytesToHex([1]u8{x}, .lower));
    }
    if (!c.tag) {
        out.write(if (c.binary) " *" else "  ");
        putName(file, escape);
    }
    out.byte(c.delim);
}

const base64 = std.base64.standard.Encoder;
const base64_max = base64.calcSize(hash.max_bytes);

/// True for a name that would break up or forge lines if printed as it is.
fn needsEscape(name: []const u8) bool {
    return std.mem.indexOfAny(u8, name, "\\\n\r") != null;
}

fn putName(name: []const u8, escape: bool) void {
    if (!escape) return out.write(name);
    for (name) |ch| switch (ch) {
        '\\' => out.write("\\\\"),
        '\n' => out.write("\\n"),
        '\r' => out.write("\\r"),
        else => out.byte(ch),
    };
}

// ── Reading a checksum line ─────────────────────────────────────────────────

const Entry = struct {
    alg: Alg,
    /// Digest length in bytes.
    size: usize,
    /// As written: hexadecimal, or base64 where that is allowed.
    digest: []const u8,
    name: []const u8,
};

/// Takes checksum lines apart. A line is accepted only if all of it fits.
const LineParser = struct {
    c: *const Config,
    /// The algorithm of the latest line, for messages.
    alg: Alg,
    /// Whether "HASH FILE" lines have one space, as the BSD programs' reversed
    /// format does, or two characters. Settled by the first such line, so that a
    /// name's leading space cannot be taken for the format or the other way round.
    one_space: ?bool = null,

    fn parse(p: *LineParser, line: []u8) ?Entry {
        var s = line;
        while (s.len > 0 and isBlank(s[0])) s = s[1..];
        const escaped = s.len > 0 and s[0] == '\\';
        if (escaped) s = s[1..];

        if (!p.c.alg_given) {
            const alg = tagOf(s) orelse return null;
            if (alg.isLegacy()) return null;
            p.alg = alg;
        }
        if (std.mem.startsWith(u8, s, p.alg.tag())) {
            if (p.tagged(s[p.alg.tag().len..], escaped)) |r| return r.entry;
        }
        if (!p.c.alg_given) return null;
        return p.reversed(s, escaped);
    }

    /// The algorithm named at the start of a line, up to " ", "(" or "-".
    fn tagOf(s: []const u8) ?Alg {
        const n = std.mem.indexOfAny(u8, s, " (-") orelse s.len;
        for (std.enums.values(Alg)) |a| switch (a) {
            .blake2s, .blake3 => {},
            else => if (std.mem.eql(u8, a.tag(), s[0..n])) return a,
        };
        return null;
    }

    const Tagged = struct { entry: ?Entry };

    /// What follows the algorithm in "SHA256 (FILE) = DIGEST". Null if the line has
    /// another form; an entry of null if it has this form but is wrong.
    fn tagged(p: *LineParser, rest: []u8, escaped: bool) ?Tagged {
        const bad: Tagged = .{ .entry = null };
        var s = rest;
        var size = p.alg.bytes();
        if (p.alg == .blake2b) {
            if (s.len > 0 and s[0] == '-') {
                var i: usize = if (s.len > 1 and s[1] == '+') 2 else 1;
                var bits: usize = 0;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                    bits = bits * 10 + (s[i] - '0');
                    if (bits > size * 8) return bad;
                }
                if (bits == 0 or bits % 8 != 0) return bad;
                size = bits / 8;
                s = s[i..];
            }
        } else if (p.c.size != 0) size = p.c.size;
        // OpenSSL writes no space before the parenthesis.
        if (s.len > 0 and s[0] == ' ') s = s[1..];
        if (s.len == 0 or s[0] != '(') return bad;
        s = s[1..];
        const close = std.mem.lastIndexOfScalar(u8, s, ')') orelse return bad;
        const name = if (escaped) unescape(s[0..close]) orelse return bad else s[0..close];
        s = s[close + 1 ..];
        while (s.len > 0 and isBlank(s[0])) s = s[1..];
        if (s.len == 0 or s[0] != '=') return bad;
        s = s[1..];
        while (s.len > 0 and isBlank(s[0])) s = s[1..];
        if (!p.validDigest(s, size)) return bad;
        return .{ .entry = .{ .alg = p.alg, .size = size, .digest = s, .name = name } };
    }

    /// "DIGEST  FILE" or "DIGEST *FILE".
    fn reversed(p: *LineParser, s: []u8, escaped: bool) ?Entry {
        var n: usize = 0;
        while (n < s.len and !isBlank(s[n])) n += 1;
        if (n == s.len) return null;
        const digest = s[0..n];
        var size = if (p.c.size != 0) p.c.size else p.alg.bytes();
        var name = s[n + 1 ..];
        if (p.alg == .blake2b and p.c.kind != .single) {
            // The number of digits tells the length.
            var hex: usize = 0;
            while (hex < n and std.ascii.isHex(digest[hex])) hex += 1;
            size = if (hex == n) n / 2 else n / 4 * 3 -| std.mem.count(u8, digest, "=");
            if (size == 0 or size > hash.max_bytes) return null;
        } else if (name.len == 0) return null;
        if (!p.validDigest(digest, size)) return null;
        if (name.len < 2 or (name[0] != ' ' and name[0] != '*')) {
            if (p.one_space == false) return null;
            p.one_space = true;
        } else if (p.one_space != true) {
            p.one_space = false;
            name = name[1..];
        }
        return .{
            .alg = p.alg,
            .size = size,
            .digest = digest,
            .name = if (escaped) unescape(name) orelse return null else name,
        };
    }

    fn validDigest(p: *const LineParser, s: []const u8, size: usize) bool {
        if (s.len == size * 2) {
            for (s) |ch| if (!std.ascii.isHex(ch)) return false;
            return true;
        }
        if (p.c.kind != .any or s.len != base64.calcSize(size)) return false;
        const pad = (3 - size % 3) % 3;
        for (s[0 .. s.len - pad]) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '/') return false;
        }
        for (s[s.len - pad ..]) |ch| if (ch != '=') return false;
        return true;
    }
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Undo `putName` in place. Null for an escape it never writes.
fn unescape(s: []u8) ?[]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var c = s[i];
        if (c == '\\') {
            i += 1;
            if (i == s.len) return null;
            c = switch (s[i]) {
                'n' => '\n',
                'r' => '\r',
                '\\' => '\\',
                else => return null,
            };
        }
        s[n] = c;
        n += 1;
    }
    return s[0..n];
}

fn matches(e: *const Entry, d: *const Digest) bool {
    const want = d.bytes[0..e.size];
    if (e.digest.len == e.size * 2) {
        for (want, 0..) |x, i| {
            const got = std.fmt.parseInt(u8, e.digest[i * 2 ..][0..2], 16) catch return false;
            if (got != x) return false;
        }
        return true;
    }
    var b: [base64_max]u8 = undefined;
    return std.mem.eql(u8, base64.encode(&b, want), e.digest);
}

// ── Checking ────────────────────────────────────────────────────────────────

/// Check the files listed in each checksum file, or in standard input.
pub fn check(c: *const Config, files: []const []const u8) u8 {
    var ok = true;
    const list: []const []const u8 = if (files.len == 0) &.{"-"} else files;
    for (list) |f| if (!checkList(c, f)) {
        ok = false;
    };
    if (!closeInput(list)) ok = false;
    return if (ok) 0 else 1;
}

fn checkList(c: *const Config, path: []const u8) bool {
    const stdin = std.mem.eql(u8, path, "-");
    const shown: []const u8 = if (stdin) "standard input" else path;
    const fd = if (stdin) 0 else sys.open(path, .{}) catch |e| {
        core.fail(e, "{f}", .{core.qf(path)});
        return false;
    };
    defer if (!stdin) sys.close(fd);

    var malformed: u64 = 0;
    var formatted: u64 = 0;
    var unread: u64 = 0;
    var mismatched: u64 = 0;
    var matched = false;

    var p: LineParser = .{ .c = c, .alg = c.alg };
    var lines: core.input.Lines = .init(fd, '\n');
    // `Lines` reuses its buffer; names are unescaped in a copy that is reused too.
    var copy: []u8 = &.{};
    var number: u64 = 0;
    while (lines.next() catch {
        core.warn("{f}: read error", .{core.qf(shown)});
        return false;
    }) |l| {
        number += 1;
        var text = l.text;
        if (text.len > 0 and text[0] == '#') continue;
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        if (text.len == 0) continue;
        // A NUL cannot be part of a name, so it ends the line.
        if (std.mem.indexOfScalar(u8, text, 0)) |n| text = text[0..n];
        if (copy.len < text.len) copy = core.alloc(u8, lines.buf.len);
        @memcpy(copy[0..text.len], text);

        const e = p.parse(copy[0..text.len]) orelse bad: {
            break :bad null;
        };
        // The list cannot come from the input that it describes.
        if (e == null or (stdin and std.mem.eql(u8, e.?.name, "-"))) {
            malformed += 1;
            if (c.warn) core.warn("{f}: {d}: improperly formatted {s} checksum line", .{ core.qf(shown), number, p.alg.tag() });
            continue;
        }
        formatted += 1;
        const escape = !c.status and needsEscape(e.?.name);
        const d = hashFile(e.?.alg, e.?.size, e.?.name) catch |err| {
            if (c.ignore_missing and err == error.ENOENT) continue;
            core.fail(err, "{f}", .{core.qf(e.?.name)});
            unread += 1;
            if (!c.status) result(e.?.name, escape, "FAILED open or read");
            continue;
        };
        const good = matches(&e.?, &d);
        if (good) matched = true else mismatched += 1;
        if (!c.status and !(good and c.quiet)) result(e.?.name, escape, if (good) "OK" else "FAILED");
    }

    if (formatted == 0) {
        core.warn("{f}: no properly formatted checksum lines found", .{core.qf(shown)});
        return false;
    }
    if (!c.status) {
        if (malformed != 0) core.warn("WARNING: {d} line{s} improperly formatted", .{ malformed, if (malformed == 1) " is" else "s are" });
        if (unread != 0) core.warn("WARNING: {d} listed file{s} could not be read", .{ unread, plural(unread) });
        if (mismatched != 0) core.warn("WARNING: {d} computed checksum{s} did NOT match", .{ mismatched, plural(mismatched) });
        if (c.ignore_missing and !matched) core.warn("{f}: no file was verified", .{core.qf(shown)});
    }
    return matched and mismatched == 0 and unread == 0 and !(c.strict and malformed != 0);
}

fn plural(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}

fn result(name: []const u8, escape: bool, what: []const u8) void {
    if (escape) out.byte('\\');
    putName(name, escape);
    out.print(": {s}\n", .{what});
}

// ── Command line ────────────────────────────────────────────────────────────

const O = enum { algorithm, base64, binary, check, debug, ignore_missing, length, quiet, raw, status, strict, tag, text, untagged, warn, zero, help, version };
const P = core.opts.Parser(O);

fn options(comptime kind: Kind) []const P.Opt {
    const common = [_]P.Opt{
        .{ .id = .binary, .s = 'b', .l = "binary" },
        .{ .id = .check, .s = 'c', .l = "check" },
        .{ .id = .ignore_missing, .l = "ignore-missing" },
        .{ .id = .quiet, .l = "quiet" },
        .{ .id = .status, .l = "status" },
        .{ .id = .strict, .l = "strict" },
        .{ .id = .tag, .l = "tag" },
        .{ .id = .text, .s = 't', .l = "text" },
        .{ .id = .warn, .s = 'w', .l = "warn" },
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    };
    const length = [_]P.Opt{.{ .id = .length, .s = 'l', .l = "length", .arg = .required }};
    const extra = [_]P.Opt{
        .{ .id = .algorithm, .s = 'a', .l = "algorithm", .arg = .required },
        .{ .id = .base64, .l = "base64" },
        .{ .id = .debug, .l = "debug" },
        .{ .id = .raw, .l = "raw" },
        .{ .id = .untagged, .l = "untagged" },
    };
    const all = switch (kind) {
        .single => common,
        .sized => common ++ length,
        .any => common ++ length ++ extra,
    };
    const S = struct {
        const o = all;
    };
    return &S.o;
}

/// The algorithm of that exact name; unlike other choices it cannot be shortened.
fn algorithm(v: []const u8) Alg {
    const list = [_]Alg{ .bsd, .sysv, .crc, .crc32b, .md5, .sha1, .sha224, .sha256, .sha384, .sha512, .blake2b, .sm3 };
    for (list) |a| if (std.mem.eql(u8, @tagName(a), v)) return a;
    core.warn("invalid argument {f} for {f}", .{ core.q(v), core.q("--algorithm") });
    core.errOut().write("Valid arguments are:\n");
    for (list) |a| core.errOut().print("  - {f}\n", .{core.q(@tagName(a))});
    core.usage(1);
}

/// The whole of a checksum utility: parse the options, then print or check.
pub fn main(comptime kind: Kind, comptime alg: Alg, args: []const []const u8) u8 {
    var c: Config = .{ .kind = kind, .alg = alg, .alg_given = kind != .any };
    var checking = false;
    var tag: ?bool = null;
    var binary: ?bool = null;
    var length: ?u64 = null;
    var p: P = .init(args, options(kind));
    while (p.next()) |o| switch (o.id) {
        .algorithm => {
            c.alg = algorithm(o.value.?);
            c.alg_given = true;
        },
        .base64 => c.base64 = true,
        .binary => binary = true,
        .check => checking = true,
        .debug => {},
        .ignore_missing => c.ignore_missing = true,
        .length => length = parseLength(o.value.?),
        .quiet => {
            c.quiet = true;
            c.status = false;
            c.warn = false;
        },
        .raw => c.raw = true,
        .status => {
            c.status = true;
            c.quiet = false;
            c.warn = false;
        },
        .strict => c.strict = true,
        .tag => {
            tag = true;
            binary = true;
        },
        .text => binary = false,
        .untagged => {
            if (tag == true) binary = null;
            tag = false;
        },
        .warn => {
            c.warn = true;
            c.quiet = false;
            c.status = false;
        },
        .zero => c.delim = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;

    if (length) |n| if (n != 0) {
        const max = hash.max_bytes * 8;
        if (c.alg != .blake2b) core.die(1, "--length is only supported with --algorithm=blake2b", .{});
        if (n > max or n % 8 != 0) {
            core.warn("invalid length: {f}", .{core.q(length_text)});
            if (n > max) core.die(1, "maximum digest length for {f} is {d} bits", .{ core.q("BLAKE2b"), max });
            core.die(1, "length is not a multiple of 8", .{});
        }
        c.size = @intCast(n / 8);
    };
    if (kind == .any) {
        if (checking and c.alg_given and c.alg.isLegacy())
            core.die(1, "--check is not supported with --algorithm={{bsd,sysv,crc,crc32b}}", .{});
        if (c.base64 and c.raw) core.usageErr(1, "--base64 and --raw are mutually exclusive", .{});
    }
    c.tag = tag orelse (kind == .any);
    if (c.tag and binary == false) {
        // cksum's default is a tagged line, so there the advice is the other way round.
        if (kind == .any) core.usageErr(1, "--text mode is only supported with --untagged", .{});
        core.usageErr(1, "--tag does not support --text mode", .{});
    }
    c.binary = binary orelse false;
    return finish(&c, files, checking, tag == true, binary != null);
}

/// Refuse combinations that mean nothing, then do the work.
pub fn finish(c: *Config, files: []const []const u8, checking: bool, tag_given: bool, mode_given: bool) u8 {
    if (checking) {
        if (c.delim == 0) core.usageErr(1, "the --zero option is not supported when verifying checksums", .{});
        if (tag_given) core.usageErr(1, "the --tag option is meaningless when verifying checksums", .{});
        if (mode_given) core.usageErr(1, "the --binary and --text options are meaningless when verifying checksums", .{});
        return check(c, files);
    }
    const only = .{ .{ c.ignore_missing, "ignore-missing" }, .{ c.status, "status" }, .{ c.warn, "warn" }, .{ c.quiet, "quiet" }, .{ c.strict, "strict" } };
    inline for (only) |x| if (x[0])
        core.usageErr(1, "the --{s} option is meaningful only when verifying checksums", .{x[1]});
    if (c.raw and files.len > 1) core.die(1, "the --raw option is not supported with multiple files", .{});
    return print(c, files);
}

var length_text: []const u8 = "";

fn parseLength(s: []const u8) u64 {
    length_text = s;
    var v: []const u8 = std.mem.trimStart(u8, s, " \t\n\x0b\x0c\r");
    if (v.len > 0 and v[0] == '+') v = v[1..];
    if (v.len == 0) core.die(1, "invalid length: {f}", .{core.q(s)});
    var n: u64 = 0;
    for (v) |ch| {
        if (!std.ascii.isDigit(ch)) core.die(1, "invalid length: {f}", .{core.q(s)});
        // Saturated values are far beyond the longest digest and refused as such.
        n = n *| 10 +| (ch - '0');
    }
    return n;
}

test "names survive escaping" {
    var b = "a\\\\b\\nc\\r".*;
    try std.testing.expectEqualStrings("a\\b\nc\r", unescape(&b).?);
    var bad = "a\\x".*;
    try std.testing.expectEqual(null, unescape(&bad));
    var cut = "a\\".*;
    try std.testing.expectEqual(null, unescape(&cut));
}
