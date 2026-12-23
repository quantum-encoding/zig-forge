//! Helpers shared by the text utilities (cut, paste, tr, head, tail, split, ...).

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Open an operand for reading; "-" is standard input. A failure is reported.
pub fn open(name: []const u8) ?sys.fd_t {
    if (std.mem.eql(u8, name, "-")) return 0;
    return sys.open(name, .{}) catch |e| {
        core.fail(e, "{f}", .{core.qf(name)});
        return null;
    };
}

pub fn close(fd: sys.fd_t) void {
    if (fd != 0) sys.close(fd);
}

/// The operands, or standard input when there are none.
pub fn files(operands: []const []const u8) []const []const u8 {
    return if (operands.len > 0) operands else &.{"-"};
}

/// Read the next block. Output made so far is shown first, because the read may
/// wait. Says the input has ended when output can no longer be written.
pub fn read(fd: sys.fd_t, buf: []u8) sys.Error!usize {
    core.out.flush();
    if (core.out.failed()) return 0;
    return sys.read(fd, buf);
}

/// Finds each place where one of two bytes occurs, 64 bytes at a time.
pub const Marks = struct {
    s: []const u8,
    a: u8,
    b: u8,
    /// Start of the block after the one `bits` describes.
    at: usize = 0,
    bits: u64 = 0,

    const block = 64;

    pub fn init(s: []const u8, a: u8, b: u8) Marks {
        return .{ .s = s, .a = a, .b = b };
    }

    pub inline fn next(m: *Marks) ?usize {
        while (m.bits == 0) if (!m.load()) return null;
        const i = m.at - block + @ctz(m.bits);
        m.bits &= m.bits - 1;
        return i;
    }

    /// Continue the search at `i`, which is not before the last mark found.
    pub fn skipTo(m: *Marks, i: usize) void {
        if (i >= m.at) {
            m.at = i;
            m.bits = 0;
        } else m.bits &= @as(u64, std.math.maxInt(u64)) << @intCast(i - (m.at - block));
    }

    fn load(m: *Marks) bool {
        if (m.at >= m.s.len) return false;
        const V = @Vector(block, u8);
        const left = m.s.len - m.at;
        var v: V = undefined;
        if (left >= block) {
            v = m.s[m.at..][0..block].*;
        } else {
            var last: [block]u8 = @splat(0);
            @memcpy(last[0..left], m.s[m.at..]);
            v = last;
        }
        const hit_a: u64 = @bitCast(v == @as(V, @splat(m.a)));
        const hit_b: u64 = @bitCast(v == @as(V, @splat(m.b)));
        m.bits = hit_a | hit_b;
        if (left < block) m.bits &= (@as(u64, 1) << @intCast(left)) - 1;
        m.at += block;
        return true;
    }
};

test "marks are found in order, across blocks, at the end and after a skip" {
    var s: [200]u8 = @splat('x');
    const want = [_]usize{ 0, 5, 63, 64, 130, 199 };
    for (want, 0..) |i, k| s[i] = if (k % 2 == 0) ',' else 0;
    var m: Marks = .init(&s, ',', 0);
    for (want) |i| try std.testing.expectEqual(i, m.next().?);
    try std.testing.expectEqual(null, m.next());
    m = .init(&s, ',', 0);
    _ = m.next();
    m.skipTo(6);
    try std.testing.expectEqual(63, m.next().?);
    m.skipTo(131);
    try std.testing.expectEqual(199, m.next().?);
    m.skipTo(200);
    try std.testing.expectEqual(null, m.next());
    m = .init("", 1, 2);
    try std.testing.expectEqual(null, m.next());
}

pub const Number = union(enum) {
    value: u64,
    /// A number too large for 64 bits.
    huge,
    invalid,
};

/// A whole decimal number as strtoumax reads it: blanks and '+' may come first.
pub fn number(s: []const u8) Number {
    var t = std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c");
    if (t.len > 0 and t[0] == '+') t = t[1..];
    if (t.len == 0) return .invalid;
    var v: u64 = 0;
    var huge = false;
    for (t) |c| {
        if (!std.ascii.isDigit(c)) return .invalid;
        const wide = @as(u128, v) * 10 + (c - '0');
        huge = huge or wide > std.math.maxInt(u64);
        v = @truncate(wide);
    }
    return if (huge) .huge else .{ .value = v };
}

test "numbers" {
    try std.testing.expectEqual(Number{ .value = 18446744073709551615 }, number(" +18446744073709551615"));
    try std.testing.expectEqual(Number.huge, number("18446744073709551616"));
    try std.testing.expectEqual(Number.huge, number("99999999999999999999999999999999999999999999999"));
    for ([_][]const u8{ "", "-1", "+", "1x", "+-1", "1 " }) |s| try std.testing.expectEqual(Number.invalid, number(s));
}

/// Bytes of the character at the start of `s`, which is not empty. A byte that
/// starts no valid UTF-8 counts as a character of its own, and so does every byte
/// outside a UTF-8 locale.
pub inline fn charLen(s: []const u8) usize {
    if (s[0] < 0x80 or !core.utf8) return 1;
    return if (decode(s)) |c| c.len else 1;
}

pub const Char = struct { cp: u21, len: usize };

/// The valid UTF-8 character at the start of `s`.
pub fn decode(s: []const u8) ?Char {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    return .{ .cp = std.unicode.utf8Decode(s[0..n]) catch return null, .len = n };
}

/// Bytes of the blank at the start of `s`, or 0 if there is none.
pub inline fn blankLen(s: []const u8) usize {
    if (s[0] < 0x80) return @intFromBool(s[0] == ' ' or s[0] == '\t');
    if (!core.utf8) return 0;
    const c = decode(s) orelse return 0;
    return switch (c.cp) {
        0x1680, 0x2000...0x2006, 0x2008...0x200a, 0x205f, 0x3000 => c.len,
        else => 0,
    };
}

test "characters and blanks" {
    const was = core.utf8;
    defer core.utf8 = was;
    core.utf8 = true;
    try std.testing.expectEqual(2, charLen("\xc3\xa9x"));
    for ([_][]const u8{ "x", "\xc3", "\xc0\x80", "\xed\xa0\x80", "\xff" }) |s| try std.testing.expectEqual(1, charLen(s));
    try std.testing.expectEqual(3, blankLen("\u{3000}"));
    for ([_][]const u8{ "\n", "\u{a0}", "\u{2007}", "\xe3\x80" }) |s| try std.testing.expectEqual(0, blankLen(s));
    core.utf8 = false;
    try std.testing.expectEqual(1, charLen("\xc3\xa9"));
    try std.testing.expectEqual(0, blankLen("\u{3000}"));
}

/// A count for `head -n`, `tail -c` and the like: digits, then maybe b, K, kB, KiB,
/// M and so on. A count too large for 64 bits means the largest one. `what` names
/// the unit in the message that ends the program when `s` is no such number.
pub fn amount(s: []const u8, comptime what: []const u8) u64 {
    return amountOf(s) orelse core.die(1, "invalid number of " ++ what ++ ": {f}", .{core.q(s)});
}

fn amountOf(s: []const u8) ?u64 {
    var t = std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c");
    if (t.len > 1 and t[0] == '+' and std.ascii.isDigit(t[1])) t = t[1..];
    const suffix = std.mem.trimStart(u8, t, "0123456789");
    if (suffix.len > 0 and (suffix[0] == 'g' or suffix[0] == 't')) return null;
    return core.size.parse(t, &.{.{ "b", 512 }}) catch |e| switch (e) {
        error.Overflow => std.math.maxInt(u64),
        else => null,
    };
}

test "amounts" {
    const max = std.math.maxInt(u64);
    for ([_]struct { []const u8, ?u64 }{
        .{ "10", 10 },     .{ "010", 10 },     .{ " +7", 7 },    .{ "1b", 512 },                   .{ "K", 1024 }, .{ "2kB", 2000 },
        .{ "3KiB", 3072 }, .{ "1m", 1 << 20 }, .{ "1Q", max },   .{ "99999999999999999999", max }, .{ "", null },  .{ "x", null },
        .{ "-3", null },   .{ "1g", null },    .{ "1kb", null }, .{ "+", null },
    }) |c| try std.testing.expectEqual(c[1], amountOf(c[0]));
}

/// How often `c` occurs in `s`.
pub fn count(s: []const u8, c: u8) usize {
    const V = @Vector(64, u8);
    var n: usize = 0;
    var i: usize = 0;
    while (i + 64 <= s.len) {
        // Each lane counts up to 255 matches before the lanes are added up.
        var lanes: V = @splat(0);
        const stop = i + @as(usize, @min((s.len - i) / 64, 255)) * 64;
        while (i < stop) : (i += 64) {
            const v: V = s[i..][0..64].*;
            // Cannot wrap. A checked add of 64 lanes is miscompiled for arm64: Zig 0.16
            // and 0.17.0 report overflow where there is none.
            lanes +%= @intFromBool(v == @as(V, @splat(c)));
        }
        n += @reduce(.Add, @as(@Vector(64, u16), lanes));
    }
    for (s[i..]) |b| n += @intFromBool(b == c);
    return n;
}

/// The index just after the `n`th `c` in `s`, which has that many. `n` is not 0.
pub fn afterNth(s: []const u8, c: u8, n: usize) usize {
    var i: usize = 0;
    var left = n;
    // Whole pieces are only counted, which is much faster than finding each one.
    while (s.len - i > 4096 and left > 64) {
        const k = count(s[i..][0..4096], c);
        if (k >= left) break;
        left -= k;
        i += 4096;
    }
    while (left > 0) : (left -= 1) i = std.mem.indexOfScalarPos(u8, s, i, c).? + 1;
    return i;
}

test "counting and finding the nth" {
    var s: [40000]u8 = @splat('\n');
    try std.testing.expectEqual(40000, count(&s, '\n'));
    try std.testing.expectEqual(39990, afterNth(&s, '\n', 39990));
    for (&s, 0..) |*b, i| b.* = if (i % 7 == 6) '\n' else 'x';
    try std.testing.expectEqual(40000 / 7, count(&s, '\n'));
    try std.testing.expectEqual(5 * 700, afterNth(&s, '\n', 500));
    try std.testing.expectEqual(7, afterNth(&s, '\n', 1));
    try std.testing.expectEqual(0, count("", 'x'));
}

/// Report output that failed while there was still more to write, as head, tail and
/// split word it. A failure of the last small write is left to `core.finish`.
pub fn checkOut() void {
    const e = core.out.err orelse return;
    if (core.out.sent <= 4096) return;
    core.out.err = null;
    core.out.w.end = 0;
    core.dieErr(1, e, "error writing {f}", .{core.qa("standard output")});
}

/// Input kept back because it may turn out to be the end: a queue of blocks whose
/// memory is used again.
pub const Tail = struct {
    pub const Block = struct {
        next: ?*Block = null,
        n: usize = 0,
        /// Delimiters in this block.
        ends: u64 = 0,
        data: [65536 - 64]u8 = undefined,
    };

    first: ?*Block = null,
    last: ?*Block = null,
    spare: ?*Block = null,
    bytes: u64 = 0,
    ends: u64 = 0,

    /// Read once into the end of the queue; false when the input has ended.
    pub fn fill(t: *Tail, fd: sys.fd_t, delim: ?u8) sys.Error!bool {
        const b = if (t.last != null and t.last.?.n < t.last.?.data.len) t.last.? else blk: {
            const new = t.spare orelse core.arena.create(Block) catch core.oom();
            t.spare = if (t.spare != null) new.next else null;
            new.next = null;
            new.n = 0;
            new.ends = 0;
            if (t.last) |l| l.next = new else t.first = new;
            t.last = new;
            break :blk new;
        };
        const got = try read(fd, b.data[b.n..]);
        if (delim) |d| {
            const k = count(b.data[b.n..][0..got], d);
            b.ends += k;
            t.ends += k;
        }
        b.n += got;
        t.bytes += got;
        return got > 0;
    }

    /// Give back the first block.
    pub fn drop(t: *Tail) void {
        const b = t.first.?;
        t.first = b.next;
        if (t.first == null) t.last = null;
        t.bytes -= b.n;
        t.ends -= b.ends;
        b.next = t.spare;
        t.spare = b;
    }

    /// Whether the input ends in the middle of a line.
    pub fn unended(t: *const Tail, delim: u8) bool {
        const b = t.last orelse return false;
        // Only the newest block can be empty, and then its predecessor is full.
        if (b.n > 0) return b.data[b.n - 1] != delim;
        var p = t.first;
        while (p) |x| : (p = x.next) if (x.next == b) return x.data[x.n - 1] != delim;
        return false;
    }
};

/// A file without a name in $TMPDIR, or /tmp, open for reading and writing.
pub fn tempFile() sys.Error!sys.fd_t {
    const set = core.getenv("TMPDIR") orelse "";
    const dir = if (set.len > 0) set else "/tmp";
    while (true) {
        var r: [12]u8 = undefined;
        try sys.random(&r);
        const letters = "abcdefghijklmnopqrstuvwxyz012345";
        for (&r) |*c| c.* = letters[c.* % 32];
        const path = core.join(dir, &r);
        const fd = sys.open(path, .{ .mode = .rw, .create = true, .excl = true, .perm = 0o600 }) catch |e| {
            if (e == error.EEXIST) continue;
            return e;
        };
        errdefer sys.close(fd);
        try sys.unlinkAt(sys.cwd, path);
        return fd;
    }
}

test "a temporary file keeps what is written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    const fd = try tempFile();
    defer sys.close(fd);
    try sys.writeAll(fd, "abc");
    _ = try sys.seek(fd, 0, .set);
    var b: [9]u8 = undefined;
    try std.testing.expectEqualStrings("abc", b[0..try sys.readFull(fd, &b)]);
}

/// Terminal columns of characters.
pub const width = @import("width.zig");

test {
    _ = width;
}

/// Whether `s` is the start of a character that needs more bytes than there are.
pub fn unfinished(s: []const u8) bool {
    const need = std.unicode.utf8ByteSequenceLength(s[0]) catch return false;
    if (need <= s.len) return false;
    // Fill up with the lowest and highest continuation bytes; one of them is valid
    // if any continuation is.
    for ([_]u8{ 0x80, 0xbf }) |fill| {
        var b: [4]u8 = @splat(fill);
        @memcpy(b[0..s.len], s);
        if (std.unicode.utf8Decode(b[0..need])) |_| return true else |_| {}
    }
    return false;
}

test "unfinished characters" {
    for ([_][]const u8{ "\xc3", "\xe4\xb8", "\xe0", "\xed", "\xf0\x9f\x98", "\xf4\x8f", "\xf0" }) |s| try std.testing.expect(unfinished(s));
    for ([_][]const u8{ "a", "\xff", "\xc0", "\xe4b", "\xed\xa0", "\xe0\x80", "\xf4\x90", "\xc3\xa9" }) |s| try std.testing.expect(!unfinished(s));
}

/// Tab stops as `expand -t` and `unexpand -t` take them.
pub const Tabs = struct {
    stops: std.ArrayListUnmanaged(u64) = .empty,
    /// After the last stop: one at every multiple of this ("/N").
    multiple: u64 = 0,
    /// After the last stop: one every so many columns from it ("+N").
    step: u64 = 0,

    pub fn add(t: *Tabs, n: u64) void {
        t.stops.append(core.arena, n) catch core.oom();
    }

    /// Read a list of numbers. Problems are reported and end the program.
    pub fn parse(t: *Tabs, list: []const u8) void {
        var ok = true;
        var value: ?u64 = null;
        var kind: enum { plain, multiple, step } = .plain;
        var i: usize = 0;
        while (i <= list.len) : (i += 1) {
            const c = if (i < list.len) list[i] else ',';
            switch (c) {
                ',', ' ', '\t' => {
                    const v = value orelse continue;
                    value = null;
                    const slot = switch (kind) {
                        .plain => {
                            t.add(v);
                            continue;
                        },
                        .multiple => &t.multiple,
                        .step => &t.step,
                    };
                    if (slot.* != 0) core.die(1, "'{c}' specifier only allowed with the last value", .{@as(u8, if (kind == .multiple) '/' else '+')});
                    slot.* = v;
                },
                '/', '+' => {
                    if (value != null) {
                        core.warn("'{c}' specifier not at start of number: {f}", .{ c, core.q(list[i..]) });
                        ok = false;
                    }
                    kind = if (c == '/') .multiple else .step;
                },
                '0'...'9' => {
                    const from = i;
                    while (i + 1 < list.len and std.ascii.isDigit(list[i + 1])) i += 1;
                    const digits = list[from .. i + 1];
                    value = std.fmt.parseInt(u64, digits, 10) catch blk: {
                        core.warn("tab stop is too large {f}", .{core.q(digits)});
                        ok = false;
                        break :blk 0;
                    };
                },
                else => {
                    core.warn("tab size contains invalid character(s): {f}", .{core.q(list[i..])});
                    core.exit(1);
                },
            }
        }
        if (!ok) core.exit(1);
    }

    /// Check the stops once all are known.
    pub fn finish(t: *Tabs) void {
        var last: u64 = 0;
        for (t.stops.items) |s| {
            if (s == 0) core.die(1, "tab size cannot be 0", .{});
            if (s <= last) core.die(1, "tab sizes must be ascending", .{});
            last = s;
        }
        if (t.multiple != 0 and t.step != 0) core.die(1, "'/' specifier is mutually exclusive with '+'", .{});
        if (t.multiple != 0 or t.step != 0) {
            // With no stop before it, "+N" is the same as "/N".
            if (last == 0 and t.step != 0) {
                t.multiple = t.step;
                t.step = 0;
            }
        } else if (t.stops.items.len <= 1) {
            t.multiple = if (last == 0) 8 else last;
            t.stops.clearRetainingCapacity();
        }
    }

    /// The first stop past `column`, or null after the last one. `index` is where to
    /// start looking in the list and is moved along.
    pub fn next(t: *const Tabs, column: u64, index: *usize) ?u64 {
        while (index.* < t.stops.items.len) : (index.* += 1) {
            if (t.stops.items[index.*] > column) return t.stops.items[index.*];
        }
        if (t.multiple != 0) return column +| (t.multiple - column % t.multiple);
        if (t.step != 0) return column +| (t.step - (column - t.stops.items[t.stops.items.len - 1]) % t.step);
        return null;
    }
};

/// All operands as one stream of bytes. Files that cannot be opened or read are
/// reported and passed over.
pub const Joined = struct {
    names: []const []const u8,
    status: u8 = 0,
    fd: ?sys.fd_t = null,
    name: []const u8 = "",

    /// Read the next block; 0 at the end of the last file.
    pub fn read(j: *Joined, buf: []u8) usize {
        while (true) {
            const fd = j.fd orelse {
                if (j.names.len == 0) return 0;
                j.name = j.names[0];
                j.names = j.names[1..];
                j.fd = open(j.name);
                if (j.fd == null) j.status = 1;
                continue;
            };
            core.out.flush();
            if (core.out.failed()) return 0;
            const n = sys.read(fd, buf) catch |e| blk: {
                core.fail(e, "{f}", .{core.qf(j.name)});
                j.status = 1;
                break :blk 0;
            };
            if (n > 0) return n;
            close(fd);
            j.fd = null;
        }
    }
};

/// Extended precision numbers.
pub const float = @import("float.zig");

test {
    _ = float;
}

/// Positions from `lo` to `hi`, counted from 1.
pub const Range = struct { lo: u64, hi: u64 };
const end_of_line = std.math.maxInt(u64);

/// Read a list like "1,3-5,7-" of fields, or of bytes, as cut and numfmt take it.
/// The result is ascending and without overlap. A mistake ends the program.
pub fn parseRanges(l: []const u8, by_field: bool) []const Range {
    var r: std.ArrayListUnmanaged(Range) = .empty;
    var i: usize = 0;
    while (true) {
        // One range: up to two numbers around a dash.
        var n: [2]?u64 = .{ null, null };
        var dash = false;
        while (i < l.len and l[i] != ',' and l[i] != ' ' and l[i] != '\t') {
            const c = l[i];
            if (c == '-') {
                if (dash) core.usageErr(1, "{s}", .{if (by_field) "invalid field range" else "invalid byte or character range"});
                if (n[0] == 0) fromOne(by_field);
                dash = true;
                i += 1;
            } else if (std.ascii.isDigit(c)) {
                const from = i;
                while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
                const v = std.fmt.parseInt(u64, l[from..i], 10) catch end_of_line;
                if (v == end_of_line) core.usageErr(1, "{s} {f} is too large", .{
                    if (by_field) "field number" else "byte/character offset", core.q(l[from..i]),
                });
                n[@intFromBool(dash)] = v;
            } else core.usageErr(1, "{s} {f}", .{
                if (by_field) "invalid field value" else "invalid byte/character position", core.q(l[i..]),
            });
        }
        if (dash) {
            if (n[0] == null and n[1] == null) core.usageErr(1, "invalid range with no endpoint: -", .{});
            const lo = n[0] orelse 1;
            const hi = n[1] orelse end_of_line;
            if (hi < lo) core.usageErr(1, "invalid decreasing range", .{});
            r.append(core.arena, .{ .lo = lo, .hi = hi }) catch core.oom();
        } else {
            const v = n[0] orelse 0;
            if (v == 0) fromOne(by_field);
            r.append(core.arena, .{ .lo = v, .hi = v }) catch core.oom();
        }
        if (i == l.len) break;
        i += 1;
    }
    std.mem.sort(Range, r.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.lo < b.lo;
        }
    }.less);
    // Overlapping ranges are joined. Adjacent ones stay apart, because
    // --output-delimiter goes between them.
    var n: usize = 1;
    for (r.items[1..]) |x| {
        const last = &r.items[n - 1];
        if (x.lo <= last.hi) {
            last.hi = @max(last.hi, x.hi);
        } else {
            r.items[n] = x;
            n += 1;
        }
    }
    return r.items[0..n];
}

fn fromOne(by_field: bool) noreturn {
    core.usageErr(1, "{s} are numbered from 1", .{if (by_field) "fields" else "byte/character positions"});
}

/// Everything that `r` leaves out.
pub fn invertRanges(r: []const Range) []const Range {
    var o: std.ArrayListUnmanaged(Range) = .empty;
    var from: u64 = 1;
    for (r) |x| {
        if (x.lo > from) o.append(core.arena, .{ .lo = from, .hi = x.lo - 1 }) catch core.oom();
        if (x.hi == end_of_line) return o.items;
        from = x.hi + 1;
    }
    o.append(core.arena, .{ .lo = from, .hi = end_of_line }) catch core.oom();
    return o.items;
}

/// Take the places of standard descriptors that are closed. Otherwise the next file
/// opened would get one of them, and what is meant for standard output or for messages
/// would go into it. Using them still fails with EBADF, as it should.
pub fn guardStandard() void {
    for (0..3) |i| {
        const fd: sys.fd_t = @intCast(i);
        if (sys.isOpen(fd)) continue;
        // Open the wrong way round for what the descriptor is for.
        const got = sys.open("/dev/null", .{ .mode = if (fd == 0) .w else .r }) catch return;
        if (got != fd) sys.close(got);
    }
}
