//! zod - dump files in octal and other formats, as GNU od does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;
const float = text.float;

pub const std_options = core.std_options;

const help =
    \\Usage: zod [OPTION]... [FILE]...
    \\  or:  zod [-abcdfilosx]... [FILE] [[+]OFFSET[.][b]]
    \\  or:  zod --traditional [OPTION]... [FILE] [[+]OFFSET[.][b] [+][LABEL][.][b]]
    \\Write an unambiguous representation, octal bytes by default, of FILE to
    \\standard output. With more than one FILE argument, concatenate them in the
    \\listed order to form the input. With no FILE, or when FILE is -, read standard
    \\input.
    \\
    \\  -A, --address-radix=RADIX   output format for file offsets; RADIX is one of
    \\                                d, o, x, or n, for decimal, octal, hex or none
    \\      --endian={big|little}   swap input bytes according the specified order
    \\  -j, --skip-bytes=BYTES      skip BYTES input bytes first
    \\  -N, --read-bytes=BYTES      limit dump to BYTES input bytes
    \\  -S BYTES, --strings[=BYTES]  show only NUL terminated strings of at least
    \\                                BYTES (3) printable characters
    \\  -t, --format=TYPE           select output format or formats
    \\  -v, --output-duplicates     do not use * to mark line suppression
    \\  -w[BYTES], --width[=BYTES]  output BYTES bytes per output line; 32 is implied
    \\                                when BYTES is not specified
    \\      --traditional           accept arguments in third form above
    \\      --help                  display this help and exit
    \\      --version               output version information and exit
    \\
    \\Traditional format specifications may be intermixed; they accumulate:
    \\  -a   same as -t a,  select named characters, ignoring high-order bit
    \\  -b   same as -t o1, select octal bytes
    \\  -c   same as -t c,  select printable characters or backslash escapes
    \\  -d   same as -t u2, select unsigned decimal 2-byte units
    \\  -f   same as -t fF, select floats
    \\  -i   same as -t dI, select decimal ints
    \\  -l   same as -t dL, select decimal longs
    \\  -o   same as -t o2, select octal 2-byte units
    \\  -s   same as -t d2, select decimal 2-byte units
    \\  -x   same as -t x2, select hexadecimal 2-byte units
    \\
    \\TYPE is made up of one or more of these specifications:
    \\  a          named character, ignoring high-order bit
    \\  c          printable character or backslash escape
    \\  d[SIZE]    signed decimal, SIZE bytes per integer
    \\  f[SIZE]    floating point, SIZE bytes per float
    \\  o[SIZE]    octal, SIZE bytes per integer
    \\  u[SIZE]    unsigned decimal, SIZE bytes per integer
    \\  x[SIZE]    hexadecimal, SIZE bytes per integer
    \\
    \\SIZE is a number. For TYPE in [doux], SIZE may also be C for 1, S for 2, I for 4
    \\or L for 8. If TYPE is f, SIZE may also be B for Brain 16 bit, H for half
    \\precision, F for float, D for double or L for long double. Adding a z suffix to
    \\any type displays printable characters at the end of each output line.
    \\
    \\BYTES is hex with 0x or 0X prefix, octal with 0 prefix, and may have a multiplier
    \\suffix: b 512, KB 1000, K 1024, MB 1000*1000, M 1024*1024, and so on.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zod", help, run);
}

const O = enum { radix, skip, read, format, duplicates, traditional, strings, width, endian, a, b, c, D, d, e, F, f, H, h, I, i, L, l, O, o, B, s, X, x, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .radix, .s = 'A', .l = "address-radix", .arg = .required },
    .{ .id = .skip, .s = 'j', .l = "skip-bytes", .arg = .required },
    .{ .id = .read, .s = 'N', .l = "read-bytes", .arg = .required },
    .{ .id = .format, .s = 't', .l = "format", .arg = .required },
    .{ .id = .duplicates, .s = 'v', .l = "output-duplicates" },
    .{ .id = .traditional, .l = "traditional" },
    .{ .id = .strings, .s = 'S', .arg = .required },
    .{ .id = .strings, .l = "strings", .arg = .optional },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .optional },
    .{ .id = .endian, .l = "endian", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ letters: {
    const old = [_]O{ .a, .b, .c, .D, .d, .e, .F, .f, .H, .h, .I, .i, .L, .l, .O, .o, .B, .s, .X, .x };
    var r: [old.len]P.Opt = undefined;
    for (&r, old) |*o, id| o.* = .{ .id = id, .s = @tagName(id)[0] };
    break :letters r;
};

const Kind = enum { signed, unsigned, octal, hex, half, bfloat, single, double, extended, named, char };

const Spec = struct {
    kind: Kind,
    size: usize,
    /// Columns of one value, without the blanks before it.
    width: usize,
    /// Show the characters at the end of the line.
    tail: bool = false,
    /// Blanks shared out over a line so that all formats line up.
    pad: usize = 0,
};

var specs: std.ArrayListUnmanaged(Spec) = .empty;
var radix: enum { octal, decimal, hex, none } = .octal;
var swap = false;
var line: usize = 16;
/// What is added to an offset to give the number shown in parentheses.
var label: ?u64 = null;

fn run(args: []const []const u8) u8 {
    var modern = false;
    var traditional = false;
    var duplicates = false;
    var strings: ?usize = null;
    var width: ?u64 = null;
    var skip: u64 = 0;
    var most: ?u64 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .radix => {
            modern = true;
            const c = if (o.value.?.len > 0) o.value.?[0] else 0;
            radix = switch (c) {
                'd' => .decimal,
                'o' => .octal,
                'x' => .hex,
                'n' => .none,
                else => {
                    const s = core.dupe(&.{c});
                    core.die(1, "invalid output address radix '{s}'; it must be one character from [doxn]", .{s});
                },
            };
        },
        .skip => {
            modern = true;
            skip = size(o, "skip-bytes", "j");
        },
        .read => {
            modern = true;
            most = size(o, "read-bytes", "N");
        },
        .strings => {
            modern = true;
            strings = if (o.value == null) 3 else std.math.cast(usize, size(o, "strings", "S")) orelse std.math.maxInt(usize);
        },
        .format => {
            modern = true;
            parseFormat(o.value.?);
        },
        .duplicates => {
            modern = true;
            duplicates = true;
        },
        .width => {
            modern = true;
            width = if (o.value == null) 32 else size(o, "width", "w");
            if (width == 0) core.die(1, "invalid {s} argument {f}", .{ if (o.short) "-w" else "--width", core.q(o.value.?) });
        },
        .traditional => traditional = true,
        .endian => swap = core.opts.choice(std.builtin.Endian, "--endian", o.value.?, &.{ .{ "little", .little }, .{ "big", .big } }, 1) != @import("builtin").cpu.arch.endian(),
        .a => parseFormat("a"),
        .b => parseFormat("o1"),
        .c => parseFormat("c"),
        .D => parseFormat("u4"),
        .d => parseFormat("u2"),
        .e, .F => parseFormat("fD"),
        .f => parseFormat("fF"),
        .H, .X => parseFormat("x4"),
        .h, .x => parseFormat("x2"),
        .i => parseFormat("dI"),
        .I, .L, .l => parseFormat("dL"),
        .O => parseFormat("o4"),
        .o, .B => parseFormat("o2"),
        .s => parseFormat("d2"),
        .help => core.help(),
        .version => core.version(),
    };
    if (strings != null and specs.items.len > 0) core.die(1, "no type may be specified when dumping strings", .{});

    var names = p.operands.items;
    if (!modern or traditional) names = oldOffsets(names, traditional, &skip);

    var in: Input = .{ .names = text.files(names), .left = most orelse std.math.maxInt(u64) };
    if (!in.skip(skip)) core.die(1, "cannot skip past end of combined input", .{});
    if (in.fd == null and !in.open()) return in.status;
    if (strings) |n| {
        dumpStrings(&in, n, skip);
        return in.status;
    }
    if (specs.items.len == 0) parseFormat("oS");
    layOut(width);
    dump(&in, skip, duplicates);
    return in.status;
}

/// Take offsets written after the file names, as in "od file +100".
fn oldOffsets(names: [][]const u8, traditional: bool, skip: *u64) [][]const u8 {
    var left = names.len;
    switch (names.len) {
        1 => if (traditional or names[0].len > 0 and names[0][0] == '+') if (oldOffset(names[0])) |n| {
            skip.* = n;
            left = 0;
        },
        2 => {
            const s = names[1];
            if (traditional or (s.len > 0 and (s[0] == '+' or std.ascii.isDigit(s[0])))) if (oldOffset(s)) |n| {
                const first = if (traditional) oldOffset(names[0]) else null;
                if (first) |f| {
                    skip.* = f;
                    label = n -% f;
                    left = 0;
                } else {
                    skip.* = n;
                    left = 1;
                }
            };
        },
        3 => if (traditional) if (oldOffset(names[1])) |a| if (oldOffset(names[2])) |b| {
            skip.* = a;
            label = b -% a;
            left = 1;
        },
        else => {},
    }
    if (traditional and left > 1) {
        core.warn("extra operand {f}", .{core.q(names[1])});
        core.warn("compatibility mode supports at most one file", .{});
        core.usage(1);
    }
    return names[0..left];
}

/// [+]N[b], in octal, or in hexadecimal after 0x.
fn oldOffset(s0: []const u8) ?u64 {
    var s = if (s0.len > 0 and s0[0] == '+') s0[1..] else s0;
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
    var times: u64 = 1;
    var base: u8 = 8;
    if (s.len > 2 and s[0] == '0' and s[1] | 0x20 == 'x') {
        s = s[2..];
        base = 16;
    } else if (s[s.len - 1] | 0x20 == 'b') {
        s = s[0 .. s.len - 1];
        times = 512;
    }
    var n: u64 = 0;
    for (s) |c| n = std.math.add(u64, std.math.mul(u64, n, base) catch return null, std.fmt.charToDigit(c, base) catch return null) catch return null;
    return std.math.mul(u64, n, times) catch null;
}

/// Read a number of bytes, which may be octal or hexadecimal and have a multiplier.
fn size(o: P.Item, comptime long: []const u8, comptime short: []const u8) u64 {
    const v = o.value.?;
    const name: []const u8 = if (o.short) "-" ++ short else "--" ++ long;
    var t = std.mem.trimStart(u8, v, " \t\n\r\x0b\x0c");
    if (t.len > 0 and t[0] == '+') t = t[1..];
    var base: u8 = 10;
    if (t.len > 1 and t[0] == '0') {
        base = 8;
        if (t.len > 2 and t[1] | 0x20 == 'x' and std.ascii.isHex(t[2])) {
            base = 16;
            t = t[2..];
        }
    }
    var i: usize = 0;
    var n: u128 = 0;
    while (i < t.len) : (i += 1) {
        const d = std.fmt.charToDigit(t[i], base) catch break;
        n = @min(n * base + d, 1 << 100);
    }
    var times: u128 = 1;
    const suffix = t[i..];
    if (suffix.len > 0) {
        const m: ?u128 = if (o.id == .width) null else if (std.mem.eql(u8, suffix, "b")) 512 else if (suffix[0] == 'g' or suffix[0] == 't') null else core.size.multiplier(suffix);
        times = m orelse if (i == 0) core.die(1, "invalid {s} argument {f}", .{ name, core.q(v) }) else core.die(1, "invalid suffix in {s} argument {f}", .{ name, core.q(v) });
        if (i == 0) n = 1;
    } else if (i == 0) core.die(1, "invalid {s} argument {f}", .{ name, core.q(v) });
    const r = std.math.mul(u128, n, times) catch std.math.maxInt(u128);
    return std.math.cast(u64, r) orelse core.die(1, "{s} argument {f} too large", .{ name, core.q(v) });
}

// ── Formats ─────────────────────────────────────────────────────────────────

fn parseFormat(s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        var x: Spec = switch (c) {
            'a' => .{ .kind = .named, .size = 1, .width = 3 },
            'c' => .{ .kind = .char, .size = 1, .width = 3 },
            'd', 'u', 'o', 'x' => whole(c, s, &i),
            'f' => real(s, &i),
            else => core.die(1, "invalid character '{c}' in type string {f}", .{ c, core.q(s) }),
        };
        if (i < s.len and s[i] == 'z') {
            i += 1;
            x.tail = true;
        }
        specs.append(core.arena, x) catch core.oom();
    }
}

fn bytesIn(s: []const u8, i: *usize) ?usize {
    const from = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    if (i.* == from) return null;
    return std.fmt.parseInt(u32, s[from..i.*], 10) catch core.die(1, "invalid type string {f}", .{core.q(s)});
}

fn whole(c: u8, s: []const u8, i: *usize) Spec {
    const n: usize = if (i.* < s.len and std.mem.indexOfScalar(u8, "CSIL", s[i.*]) != null) blk: {
        i.* += 1;
        break :blk switch (s[i.* - 1]) {
            'C' => 1,
            'S' => 2,
            'I' => 4,
            else => 8,
        };
    } else bytesIn(s, i) orelse 4;
    if (n != 1 and n != 2 and n != 4 and n != 8)
        core.die(1, "invalid type string {f};\nthis system doesn't provide a {d}-byte integral type", .{ core.q(s), n });
    const k = std.math.log2_int(usize, n);
    return switch (c) {
        'd' => .{ .kind = .signed, .size = n, .width = ([_]usize{ 4, 6, 11, 20 })[k] },
        'u' => .{ .kind = .unsigned, .size = n, .width = ([_]usize{ 3, 5, 10, 20 })[k] },
        'o' => .{ .kind = .octal, .size = n, .width = ([_]usize{ 3, 6, 11, 22 })[k] },
        else => .{ .kind = .hex, .size = n, .width = 2 * n },
    };
}

/// C's long double, which is what 16 bytes hold: 128 bits on arm64 with Linux, else
/// the 80 bits of x86.
const quad = @import("builtin").cpu.arch == .aarch64 and sys.is_linux;

fn real(s: []const u8, i: *usize) Spec {
    const half: Spec = .{ .kind = .half, .size = 2, .width = 15 };
    const single: Spec = .{ .kind = .single, .size = 4, .width = 15 };
    const double: Spec = .{ .kind = .double, .size = 8, .width = 24 };
    const extended: Spec = .{ .kind = .extended, .size = 16, .width = if (quad) 44 else 29 };
    if (i.* < s.len) {
        i.* += 1;
        switch (s[i.* - 1]) {
            'B' => return .{ .kind = .bfloat, .size = 2, .width = 15 },
            'H' => return half,
            'F' => return single,
            'D' => return double,
            'L' => return extended,
            else => i.* -= 1,
        }
    }
    const n = bytesIn(s, i) orelse 8;
    return switch (n) {
        2 => half,
        4 => single,
        8 => double,
        16 => extended,
        else => core.die(1, "invalid type string {f};\nthis system doesn't provide a {d}-byte floating point type", .{ core.q(s), n }),
    };
}

/// Settle the bytes on a line and the blanks that make the formats line up.
fn layOut(width: ?u64) void {
    var unit: usize = 1;
    for (specs.items) |s| unit = @max(unit, s.size);
    if (width) |w| {
        if (w % unit == 0) {
            line = std.math.cast(usize, w) orelse core.oom();
        } else {
            core.warn("warning: invalid width {d}; using {d} instead", .{ w, unit });
            line = unit;
        }
    } else if (unit < 16) line = 16 / unit * unit;
    var widest: usize = 0;
    for (specs.items) |s| widest = @max(widest, (s.width + 1) * (line / s.size));
    for (specs.items) |*s| s.pad = widest - s.width * (line / s.size);
}

// ── Input ───────────────────────────────────────────────────────────────────

/// All files as one stream, up to a number of bytes.
const Input = struct {
    names: []const []const u8,
    left: u64,
    status: u8 = 0,
    fd: ?sys.fd_t = null,
    name: []const u8 = "",

    fn open(in: *Input) bool {
        while (in.names.len > 0) {
            in.name = in.names[0];
            in.names = in.names[1..];
            in.fd = text.open(in.name);
            if (in.fd != null) return true;
            in.status = 1;
        }
        return false;
    }

    fn close(in: *Input) void {
        text.close(in.fd.?);
        in.fd = null;
    }

    fn failed(in: *Input, e: sys.Error) void {
        core.fail(e, "{f}", .{core.qf(if (std.mem.eql(u8, in.name, "-")) "standard input" else in.name)});
        in.status = 1;
    }

    /// Pass over the first bytes. False when there are not that many.
    fn skip(in: *Input, n0: u64) bool {
        var n = n0;
        if (n == 0) return true;
        while (in.open()) {
            const fd = in.fd.?;
            const st = sys.fstat(fd) catch |e| {
                in.failed(e);
                in.close();
                continue;
            };
            // Small sizes may be those of files the kernel makes up while they are read.
            if (st.isReg() and st.size > 4096) {
                const at = sys.seek(fd, 0, .cur) catch 0;
                const have = @as(u64, @intCast(st.size)) -| at;
                if (n < have) {
                    _ = sys.seek(fd, @intCast(n), .cur) catch |e| in.failed(e);
                    return true;
                }
                n -= have;
            } else {
                var b: [4096]u8 = undefined;
                while (n > 0) {
                    const got = sys.read(fd, b[0..@min(n, b.len)]) catch |e| blk: {
                        in.failed(e);
                        break :blk 0;
                    };
                    if (got == 0) break;
                    n -= got;
                }
                if (n == 0) return true;
            }
            in.close();
        }
        return false;
    }

    /// Read into `b`, going on to the next file as needed, until there are `least`
    /// bytes. Less means the end.
    fn fill(in: *Input, b: []u8, least: usize) usize {
        const want = b[0..@intCast(@min(b.len, in.left))];
        var n: usize = 0;
        while (n < want.len and n < least) {
            if (in.fd == null and !in.open()) break;
            const got = sys.read(in.fd.?, want[n..]) catch |e| blk: {
                in.failed(e);
                break :blk 0;
            };
            if (got == 0) in.close();
            n += got;
        }
        in.left -= n;
        return n;
    }
};

// ── Output ──────────────────────────────────────────────────────────────────

fn address(at: u64, end: []const u8) void {
    const out = core.out;
    number(at);
    if (label) |l| {
        out.write(" (");
        number(at +% l);
        out.byte(')');
    }
    out.write(end);
}

fn number(at: u64) void {
    switch (radix) {
        .octal => put(at, 8, 7),
        .decimal => put(at, 10, 7),
        .hex => put(at, 16, 6),
        .none => {},
    }
}

inline fn put(v: u64, base: u8, least: usize) void {
    var b: [22]u8 = undefined;
    var i = b.len;
    var x = v;
    while (x > 0 or b.len - i < least) {
        i -= 1;
        b[i] = "0123456789abcdef"[@intCast(x % base)];
        x /= base;
    }
    core.out.write(b[i..]);
}

fn dump(in: *Input, start: u64, duplicates: bool) void {
    const out = core.out;
    // Whole lines are read many at a time.
    const lines = @max(1, 65536 / line);
    const buf = core.alloc(u8, (std.math.mul(usize, lines, line) catch core.oom()) + 16);
    const before = core.alloc(u8, line);
    var any = false;
    var same = false;
    var at = start;
    var have: usize = 0; // bytes of a line that is not complete yet
    while (true) {
        out.flush();
        if (out.failed()) return;
        const got = in.fill(buf[have .. lines * line], line - have);
        const ended = got < line - have;
        const n = have + got;
        var i: usize = 0;
        while (i + line <= n) : (i += line) {
            const b = buf[i..][0..line];
            if (!duplicates and any and std.mem.eql(u8, b, before)) {
                if (!same) out.write("*\n");
                same = true;
            } else {
                writeLine(at, b, line);
                same = false;
                @memcpy(before, b);
                any = true;
            }
            at += line;
        }
        have = n - i;
        if (ended and have > 0) {
            // Values cut off by the end are filled up with zeros.
            @memset(buf[n..@min(i + line + 16, buf.len)], 0);
            writeLine(at, buf[i .. i + line], have);
            at += have;
        }
        if (ended) break;
        std.mem.copyForwards(u8, buf[0..have], buf[i..n]);
    }
    if (radix != .none or label != null) address(at, "\n");
}

fn writeLine(at: u64, b: []const u8, have: usize) void {
    const out = core.out;
    for (specs.items, 0..) |s, k| {
        if (k == 0) address(at, "") else {
            out.splat(' ', switch (radix) {
                .none => 0,
                .hex => 6,
                else => 7,
            });
            if (label != null) out.splat(' ', if (radix == .hex) 9 else 10);
        }
        const fields = line / s.size;
        const blank = (line - have) / s.size;
        // The padding is handed out evenly, rounding down what is left.
        var left = s.pad;
        var i = fields;
        var from: usize = 0;
        while (i > blank) : (i -= 1) {
            const next = s.pad * (i - 1) / fields;
            value(s, b[from..][0..s.size], left - next + s.width);
            left = next;
            from += s.size;
        }
        if (s.tail) {
            out.splat(' ', blank * s.width + s.pad * blank / fields);
            out.write("  >");
            for (b[0..have]) |c| out.byte(if (c >= ' ' and c < 0x7f) c else '.');
            out.byte('<');
        }
        out.byte('\n');
    }
}

const control_names = [_][]const u8{
    "nul", "soh", "stx", "etx", "eot", "enq", "ack", "bel", "bs",  "ht",  "nl",
    "vt",  "ff",  "cr",  "so",  "si",  "dle", "dc1", "dc2", "dc3", "dc4", "nak",
    "syn", "etb", "can", "em",  "sub", "esc", "fs",  "gs",  "rs",  "us",  "sp",
};

fn value(s: Spec, bytes: []const u8, width: usize) void {
    const out = core.out;
    switch (s.kind) {
        .named => {
            const c = bytes[0] & 0x7f;
            const one = [1]u8{c};
            out.right(if (c <= ' ') control_names[c] else if (c == 0x7f) "del" else &one, width);
        },
        .char => {
            const c = bytes[0];
            const t: []const u8 = switch (c) {
                0 => "\\0",
                7 => "\\a",
                8 => "\\b",
                12 => "\\f",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                11 => "\\v",
                ' '...'~' => &.{c},
                else => &.{ '0' + (c >> 6), '0' + (c >> 3 & 7), '0' + (c & 7) },
            };
            out.right(t, width);
        },
        .signed, .unsigned, .octal, .hex => {
            const v: u64 = switch (s.size) {
                1 => bytes[0],
                2 => load(u16, bytes),
                4 => load(u32, bytes),
                else => load(u64, bytes),
            };
            if (s.kind == .hex or s.kind == .octal) {
                out.splat(' ', width - s.width);
                return if (s.kind == .hex) put(v, 16, s.width) else put(v, 8, s.width);
            }
            const shift: u6 = @intCast(64 - 8 * s.size);
            const i: i64 = @as(i64, @bitCast(v << shift)) >> shift;
            var b: [21]u8 = undefined;
            out.right(b[0..if (s.kind == .signed) std.fmt.printInt(&b, i, 10, .lower, .{}) else std.fmt.printInt(&b, v, 10, .lower, .{})], width);
        },
        .half => shortest(f32, @as(f16, @bitCast(load(u16, bytes))), width),
        .bfloat => shortest(f32, @bitCast(@as(u32, load(u16, bytes)) << 16), width),
        .single => shortest(f32, @bitCast(load(u32, bytes)), width),
        .double => shortest(f64, @bitCast(load(u64, bytes)), width),
        .extended => if (quad) showQuad(@bitCast(load(u128, bytes)), width) else {
            const b: u80 = @truncate(load(u128, bytes));
            const v: f80 = @bitCast(b);
            // An exponent without the leading bit of the mantissa is no number.
            const broken = b >> 64 & 0x7fff != 0 and b >> 63 & 1 == 0;
            shortest(f80, if (!broken) v else if (b >> 79 == 1) -std.math.nan(f80) else std.math.nan(f80), width);
        },
    }
}

inline fn load(comptime T: type, b: []const u8) T {
    const v: T = @bitCast(b[0..@sizeOf(T)].*);
    return if (swap) @byteSwap(v) else v;
}

var shown: float.Text = .{};

/// Print with as few digits as identify the number among those of its type, but no
/// fewer than any decimal number of the type keeps.
fn shortest(comptime T: type, v: T, width: usize) void {
    const least: usize = switch (T) {
        f32 => if (@abs(v) < std.math.floatMin(f32)) 1 else 6,
        f64 => if (@abs(v) < std.math.floatMin(f64)) 1 else 15,
        else => if (@abs(v) < std.math.floatMin(f80)) 1 else 18,
    };
    const most: usize = switch (T) {
        f32 => 9,
        f64 => 17,
        else => 21,
    };
    // No text with fewer digits than the shortest possible one can be right.
    var n = @max(least, if (std.math.isFinite(v)) fewestDigits(T, v) else 0);
    while (true) : (n += 1) {
        shown.list.clearRetainingCapacity();
        float.print(&shown, .{ .letter = 'g', .precision = n }, v);
        if (n == most or !std.math.isFinite(v)) break;
        const again = std.fmt.parseFloat(T, shown.list.items) catch break;
        if (again == v) break;
    }
    core.out.right(shown.list.items, width);
}

/// The same for 128 bits, whose shortest text is at once the right one: it has either
/// less than 34 digits, and more would only be zeros, or as many as it takes.
fn showQuad(v: f128, width: usize) void {
    if (!std.math.isFinite(v)) return shortest(f64, @floatCast(v), width);
    var b: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{e}", .{@abs(v)}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, s, 'e').?;
    const exponent = std.fmt.parseInt(i32, s[e + 1 ..], 10) catch unreachable;
    var digits: [40]u8 = undefined;
    var n: usize = 0;
    for (s[0..e]) |c| if (c != '.') {
        digits[n] = c;
        n += 1;
    };
    const least: usize = if (@abs(v) < std.math.floatMin(f128)) 1 else 33;
    var t: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&t);
    if (std.math.signbit(v)) w.writeByte('-') catch unreachable;
    if (v == 0) {
        w.writeByte('0') catch unreachable;
    } else if (exponent < -4 or exponent >= @max(least, n)) {
        w.writeByte(digits[0]) catch unreachable;
        if (n > 1) w.print(".{s}", .{digits[1..n]}) catch unreachable;
        w.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) }) catch unreachable;
    } else if (exponent < 0) {
        w.writeAll("0.") catch unreachable;
        w.splatByteAll('0', @intCast(-exponent - 1)) catch unreachable;
        w.writeAll(digits[0..n]) catch unreachable;
    } else {
        const point: usize = @intCast(exponent + 1);
        for (0..@max(point, n)) |i| {
            if (i == point) w.writeByte('.') catch unreachable;
            w.writeByte(if (i < n) digits[i] else '0') catch unreachable;
        }
    }
    core.out.right(w.buffered(), width);
}

fn fewestDigits(comptime T: type, v: T) usize {
    var b: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{e}", .{@abs(v)}) catch return 0;
    const e = std.mem.indexOfScalar(u8, s, 'e') orelse s.len;
    return if (std.mem.indexOfScalar(u8, s[0..e], '.') == null) e else e - 1;
}

/// Print runs of at least `least` printable characters that end with a NUL.
fn dumpStrings(in: *Input, least: usize, start: u64) void {
    const out = core.out;
    var run_: std.ArrayListUnmanaged(u8) = .empty;
    const buf = core.alloc(u8, 65536);
    var at = start;
    while (!out.failed()) {
        out.flush();
        const n = in.fill(buf, 1);
        if (n == 0) {
            // A string cut off by -N counts, one cut off by the end does not.
            if (in.left == 0 and run_.items.len >= least) showString(at, run_.items);
            return;
        }
        for (buf[0..n]) |c| {
            at += 1;
            if (c >= ' ' and c < 0x7f) {
                run_.append(core.arena, c) catch core.oom();
                continue;
            }
            if (c == 0 and run_.items.len >= least) showString(at - 1, run_.items);
            run_.clearRetainingCapacity();
        }
    }
}

/// Print a string that ends just before offset `end`.
fn showString(end: u64, s: []const u8) void {
    if (radix != .none or label != null) address(end - s.len, " ");
    core.out.write(s);
    core.out.byte('\n');
}
