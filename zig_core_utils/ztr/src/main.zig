//! ztr - translate, squeeze or delete bytes, as GNU tr does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztr [OPTION]... STRING1 [STRING2]
    \\Translate, squeeze or delete bytes from standard input, writing to standard
    \\output. STRING1 and STRING2 name the arrays of bytes that control this.
    \\
    \\  -c, -C, --complement     use the complement of STRING1
    \\  -d, --delete             delete bytes in STRING1, do not translate
    \\  -s, --squeeze-repeats    replace each run of a byte listed in the last
    \\                             STRING with one occurrence of it
    \\  -t, --truncate-set1      first cut STRING1 to the length of STRING2
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\Strings are taken byte by byte, except for:
    \\
    \\  \NNN             byte with octal value NNN (1 to 3 digits)
    \\  \\ \a \b \f \n \r \t \v    as in C
    \\  A-B              all bytes from A to B
    \\  [C*]             in STRING2, copies of C up to the length of STRING1
    \\  [C*N]            N copies of C, N octal if it starts with 0
    \\  [:CLASS:]        alnum alpha blank cntrl digit graph lower print punct
    \\                     space upper xdigit
    \\  [=C=]            all characters equivalent to C
    \\
    \\STRING2 is extended to the length of STRING1 by repeating its last byte.
    \\[:lower:] and [:upper:] may be paired when translating, to change case.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztr", help, run);
}

const O = enum { c_locale, complement, delete, squeeze, truncate, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .complement, .s = 'c', .l = "complement" },
    .{ .id = .complement, .s = 'C' },
    .{ .id = .c_locale, .s = 'A' },
    .{ .id = .delete, .s = 'd', .l = "delete" },
    .{ .id = .squeeze, .s = 's', .l = "squeeze-repeats" },
    .{ .id = .truncate, .s = 't', .l = "truncate-set1" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Class = enum { alnum, alpha, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit };

fn inClass(k: Class, c: u8) bool {
    return switch (k) {
        .alnum => std.ascii.isAlphanumeric(c),
        .alpha => std.ascii.isAlphabetic(c),
        .blank => c == ' ' or c == '\t',
        .cntrl => std.ascii.isControl(c),
        .digit => std.ascii.isDigit(c),
        .graph => c > ' ' and c < 0x7f,
        .lower => std.ascii.isLower(c),
        .print => c >= ' ' and c < 0x7f,
        .punct => c > ' ' and c < 0x7f and !std.ascii.isAlphanumeric(c),
        .space => c == ' ' or (c >= '\t' and c <= '\r'),
        .upper => std.ascii.isUpper(c),
        .xdigit => std.ascii.isHex(c),
    };
}

/// Longest array accepted, as in GNU.
const max_len: u64 = std.math.maxInt(u64) - 1;

const Item = union(enum) {
    range: [2]u8,
    class: Class,
    /// The byte of a [=C=] expression, which stands only for itself.
    equiv: u8,
    /// `n` copies; `fill` marks a count to be settled from the other array.
    repeat: struct { c: u8, n: u64, fill: bool },

    fn len(it: Item) u64 {
        return switch (it) {
            .range => |r| @as(u64, r[1]) - r[0] + 1,
            .class => |k| blk: {
                var n: u64 = 0;
                for (0..256) |c| n += @intFromBool(inClass(k, @intCast(c)));
                break :blk n;
            },
            .equiv => 1,
            .repeat => |r| r.n,
        };
    }

    fn at(it: Item, i: u64) u8 {
        return switch (it) {
            .range => |r| r[0] + @as(u8, @intCast(i)),
            .class => |k| blk: {
                var n = i;
                for (0..256) |c| {
                    if (!inClass(k, @intCast(c))) continue;
                    if (n == 0) break :blk @intCast(c);
                    n -= 1;
                }
                unreachable;
            },
            .equiv => |c| c,
            .repeat => |r| r.c,
        };
    }

    /// .lower or .upper when the item is one of those classes.
    fn case(it: Item) ?Class {
        return switch (it) {
            .class => |k| if (k == .lower or k == .upper) k else null,
            else => null,
        };
    }
};

const Set = [256]bool;

const Spec = struct {
    items: std.ArrayListUnmanaged(Item) = .empty,
    len: u64 = 0,
    // Position of `next`.
    item: usize = 0,
    off: u64 = 0,

    fn add(s: *Spec, it: Item) void {
        s.items.append(core.arena, it) catch core.oom();
    }

    fn measure(s: *Spec) void {
        s.len = 0;
        for (s.items.items) |it| {
            s.len = std.math.add(u64, s.len, it.len()) catch max_len + 1;
            if (s.len > max_len) core.die(1, "too many characters in set", .{});
        }
    }

    fn fills(s: *const Spec) usize {
        var n: usize = 0;
        for (s.items.items) |it| switch (it) {
            .repeat => |r| n += @intFromBool(r.fill),
            else => {},
        };
        return n;
    }

    fn rewind(s: *Spec) void {
        s.item = 0;
        s.off = 0;
    }

    /// The item the next byte comes from, or null at the end.
    fn current(s: *Spec) ?Item {
        while (s.item < s.items.items.len) : (s.item += 1) {
            const it = s.items.items[s.item];
            if (s.off < it.len()) return it;
            s.off = 0;
        }
        return null;
    }

    fn next(s: *Spec) ?u8 {
        const it = s.current() orelse return null;
        s.off += 1;
        return it.at(s.off - 1);
    }

    fn skipItem(s: *Spec) void {
        s.item += 1;
        s.off = 0;
    }

    fn set(s: *const Spec, complement: bool) Set {
        var r: Set = @splat(false);
        for (s.items.items) |it| {
            for (0..@min(it.len(), 256)) |i| r[it.at(i)] = true;
        }
        if (complement) for (&r) |*b| {
            b.* = !b.*;
        };
        return r;
    }
};

/// A string after escapes, remembering which bytes were escaped.
const Unquoted = struct {
    s: []u8,
    esc: []bool,

    fn is(u: Unquoted, i: usize, c: u8) bool {
        return u.s[i] == c and !u.esc[i];
    }
};

fn unquote(a: []const u8) Unquoted {
    const s = core.alloc(u8, a.len);
    const esc = core.alloc(bool, a.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < a.len) : (n += 1) {
        s[n] = a[i];
        esc[n] = false;
        i += 1;
        if (s[n] != '\\') continue;
        if (i == a.len) {
            core.warn("warning: an unescaped backslash at end of string is not portable", .{});
            continue;
        }
        esc[n] = true;
        const c = a[i];
        i += 1;
        s[n] = switch (c) {
            'a' => 7,
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            '0'...'7' => octal: {
                var v: u32 = c - '0';
                for (0..2) |_| {
                    if (i == a.len or a[i] < '0' or a[i] > '7') break;
                    const w = v * 8 + (a[i] - '0');
                    if (w > 255) {
                        core.warn("warning: the ambiguous octal escape \\{c}{c}{c} is being\n\tinterpreted as the 2-byte sequence \\0{c}{c}, {c}", .{ c, a[i - 1], a[i], c, a[i - 1], a[i] });
                        break;
                    }
                    v = w;
                    i += 1;
                }
                break :octal @intCast(v);
            },
            else => c,
        };
    }
    return .{ .s = s[0..n], .esc = esc[0..n] };
}

/// Text with unprintable bytes shown as octal escapes.
fn printable(s: []const u8) []const u8 {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        if (c >= ' ' and c < 0x7f) {
            if (c == '\\' and s.len > 1) o.append(core.arena, '\\') catch core.oom();
            o.append(core.arena, c) catch core.oom();
        } else {
            const d = [_]u8{ '\\', '0' + (c >> 6), '0' + (c >> 3 & 7), '0' + (c & 7) };
            o.appendSlice(core.arena, &d) catch core.oom();
        }
    }
    return o.items;
}

/// `*`, digits and `]` starting at `i`: the operand of a repeat whose byte is ':' or '='.
fn isRepeatTail(u: Unquoted, i: usize) bool {
    if (i >= u.s.len or !u.is(i, '*')) return false;
    var k = i + 1;
    while (k < u.s.len) : (k += 1) if (!std.ascii.isDigit(u.s[k])) return u.is(k, ']');
    return false;
}

fn parse(arg: []const u8) Spec {
    const u = unquote(arg);
    const s = u.s;
    var r: Spec = .{};
    var i: usize = 0;
    while (i + 2 < s.len) {
        if (u.is(i, '[')) {
            if (named(u, i, &r) orelse repeat(u, i, &r)) |end| {
                i = end;
                continue;
            }
        }
        if (u.is(i + 1, '-')) {
            if (s[i] > s[i + 2]) core.die(1, "range-endpoints of '{s}-{s}' are in reverse collating sequence order", .{ printable(s[i..][0..1]), printable(s[i + 2 ..][0..1]) });
            r.add(.{ .range = .{ s[i], s[i + 2] } });
            i += 3;
        } else {
            r.add(.{ .range = .{ s[i], s[i] } });
            i += 1;
        }
    }
    for (s[i..]) |c| r.add(.{ .range = .{ c, c } });
    return r;
}

/// Parse [:class:] or [=c=] at `i` and return the index after it.
fn named(u: Unquoted, i: usize, r: *Spec) ?usize {
    const d = u.s[i + 1];
    if (u.esc[i + 1] or (d != ':' and d != '=')) return null;
    const from = i + 2;
    var end = from;
    while (true) : (end += 1) {
        if (end + 1 >= u.s.len) return null;
        if (u.is(end, d) and u.is(end + 1, ']')) break;
    }
    const word = u.s[from..end];
    if (word.len == 0) {
        if (d == ':') core.die(1, "missing character class name '[::]'", .{});
        core.die(1, "missing equivalence class character '[==]'", .{});
    }
    if (d == ':') {
        if (std.meta.stringToEnum(Class, word)) |k| {
            r.add(.{ .class = k });
            return end + 2;
        }
    } else if (word.len == 1) {
        r.add(.{ .equiv = word[0] });
        return end + 2;
    }
    if (isRepeatTail(u, from)) return null;
    if (d == ':') core.die(1, "invalid character class {f}", .{core.q(printable(word))});
    core.die(1, "{s}: equivalence class operand must be a single character", .{printable(word)});
}

/// Parse [c*n] at `i` and return the index after it.
fn repeat(u: Unquoted, i: usize, r: *Spec) ?usize {
    if (!u.is(i + 2, '*')) return null;
    var end = i + 3;
    while (end < u.s.len and !u.esc[end]) : (end += 1) {
        if (u.s[end] != ']') continue;
        const digits = u.s[i + 3 .. end];
        var n: u64 = 0;
        if (digits.len > 0) {
            const base: u8 = if (digits[0] == '0') 8 else 10;
            n = count(digits, base) orelse
                core.die(1, "invalid repeat count {f} in [c*n] construct", .{core.q(printable(digits))});
        }
        r.add(.{ .repeat = .{ .c = u.s[i + 1], .n = n, .fill = n == 0 } });
        return end + 1;
    }
    return null;
}

fn count(digits: []const u8, base: u8) ?u64 {
    var n: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c >= '0' + base) return null;
        n = std.math.mul(u64, n, base) catch return null;
        n = std.math.add(u64, n, c - '0') catch return null;
    }
    return if (n > max_len) null else n;
}

/// Check a translation and bring both arrays to matching lengths.
fn matchLengths(s1: *Spec, s2: *Spec, complement: bool, truncate: bool) void {
    var has_class1 = false;
    for (s1.items.items) |it| has_class1 = has_class1 or it == .class;
    var case2 = false;
    var other2 = false;
    for (s2.items.items) |it| switch (it) {
        .equiv => core.die(1, "[=c=] expressions may not appear in string2 when translating", .{}),
        .class => if (it.case() != null) {
            case2 = true;
        } else {
            other2 = true;
        },
        else => {},
    };
    if (other2) core.die(1, "when translating, the only character classes that may appear in\nstring2 are 'upper' and 'lower'", .{});
    // A case class in STRING2 must start where one starts in STRING1. The pair
    // then counts as one element in both lengths.
    if (case2 and !complement) {
        while (true) {
            const it2 = s2.current() orelse break;
            const pair1 = if (s1.current()) |it1| it1.case() != null and s1.off == 0 else false;
            if (it2.case() != null) {
                if (!pair1) core.die(1, "misaligned [:upper:] and/or [:lower:] construct", .{});
                s1.len -= 25;
                s2.len -= 25;
                s1.skipItem();
                s2.skipItem();
            } else {
                // Bytes that differ from item to item only matter where a class starts.
                const it1 = s1.current() orelse break;
                const step = @min(it1.len() - s1.off, it2.len() - s2.off);
                s1.off += step;
                s2.off += step;
            }
        }
        s1.rewind();
        s2.rewind();
    }
    if (s1.len > s2.len and !truncate) {
        if (s2.len == 0) core.die(1, "when not truncating set1, string2 must be non-empty", .{});
        const last: u8 = switch (s2.items.items[s2.items.items.len - 1]) {
            .range => |r| r[1],
            .repeat => |r| r.c,
            else => core.die(1, "when translating with string1 longer than string2,\nthe latter string must not end with a character class", .{}),
        };
        s2.add(.{ .repeat = .{ .c = last, .n = s1.len - s2.len, .fill = false } });
        s2.len = s1.len;
    }
    if (complement and has_class1) {
        const same = s2.set(false);
        const distinct = std.mem.count(bool, &same, &.{true});
        if (s2.len != s1.len or distinct != 1)
            core.die(1, "when translating with complemented character classes,\nstring2 must map all characters in the domain to one", .{});
    }
}

/// The byte each byte becomes.
fn table(s1: *Spec, s2: *Spec, complement: bool) [256]u8 {
    var t: [256]u8 = undefined;
    for (&t, 0..) |*b, i| b.* = @intCast(i);
    if (complement) {
        const in = s1.set(false);
        for (&t, in) |*b, listed| {
            if (!listed) b.* = s2.next() orelse break;
        }
        return t;
    }
    while (true) {
        const it1 = s1.current() orelse break;
        const it2 = s2.current() orelse break;
        if (it2.case()) |to| {
            const from = it1.case() orelse break;
            if (from != to) for (0..26) |k| {
                const c: u8 = @intCast(k);
                if (from == .lower) t['a' + c] = 'A' + c else t['A' + c] = 'a' + c;
            };
            s1.skipItem();
            s2.skipItem();
        } else t[s1.next().?] = s2.next().?;
    }
    return t;
}

var buf: [131072]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var complement = false;
    var delete = false;
    var squeeze = false;
    var truncate = false;
    var p: P = .init(args, &options);
    p.posix = true;
    while (p.next()) |o| switch (o.id) {
        // Work byte by byte, which is the only way this program works.
        .c_locale => {},
        .complement => complement = true,
        .delete => delete = true,
        .squeeze => squeeze = true,
        .truncate => truncate = true,
        .help => core.help(),
        .version => core.version(),
    };
    const names = p.operands.items;
    const least: usize = if (delete == squeeze) 2 else 1;
    const most: usize = if (delete and !squeeze) 1 else 2;
    if (names.len < least) {
        if (names.len == 0) core.usageErr(1, "missing operand", .{});
        core.warn("missing operand after {f}", .{core.q(names[names.len - 1])});
        core.errOut().print("Two strings must be given when {s}.\n", .{if (squeeze) "both deleting and squeezing repeats" else "translating"});
        core.usage(1);
    }
    if (names.len > most) {
        core.warn("extra operand {f}", .{core.q(names[most])});
        if (names.len == 2) core.errOut().write("Only one string may be given when deleting without squeezing repeats.\n");
        core.usage(1);
    }

    const translate = names.len == 2 and !delete;
    var s1 = parse(names[0]);
    var s2: Spec = if (names.len == 2) parse(names[1]) else .{};
    s1.measure();
    if (complement) s1.len = std.mem.count(bool, &s1.set(true), &.{true});
    if (s1.fills() > 0) core.die(1, "the [c*] repeat construct may not appear in string1", .{});
    s2.measure();
    if (s2.fills() == 1 and s1.len >= s2.len) {
        for (s2.items.items) |*it| switch (it.*) {
            .repeat => |*r| if (r.fill) {
                r.n = s1.len - s2.len;
            },
            else => {},
        };
        s2.len = s1.len;
    }
    if (names.len == 2) {
        if (s2.fills() > 1) core.die(1, "only one [c*] repeat construct may appear in string2", .{});
        if (translate) {
            matchLengths(&s1, &s2, complement, truncate);
        } else if (s2.fills() > 0) core.die(1, "the [c*] construct may appear in string2 only when translating", .{});
    }

    const map: ?[256]u8 = if (translate) table(&s1, &s2, complement) else null;
    const drop: ?Set = if (delete) s1.set(complement) else null;
    const once: ?Set = if (!squeeze) null else if (names.len == 2) s2.set(false) else s1.set(complement);
    var last: u16 = 256;
    while (!core.out.failed()) {
        const n = sys.read(0, &buf) catch |e| {
            core.fail(e, "read error", .{});
            return 1;
        };
        if (n == 0) break;
        var data: []u8 = buf[0..n];
        if (map) |*m| for (data) |*c| {
            c.* = m[c.*];
        };
        if (drop) |*d| data = data[0..without(data, d)];
        if (once) |*o| data = data[0..squeezed(data, o, &last)];
        core.out.write(data);
        core.out.flush();
    }
    return 0;
}

/// Move the bytes not in `drop` to the front and return how many there are.
fn without(data: []u8, drop: *const Set) usize {
    var n: usize = 0;
    for (data) |c| {
        data[n] = c;
        n += @intFromBool(!drop[c]);
    }
    return n;
}

/// Keep one byte of each run of a byte in `set`. `last` is the byte written before.
fn squeezed(data: []u8, set: *const Set, last: *u16) usize {
    var n: usize = 0;
    var prev = last.*;
    for (data) |c| {
        data[n] = c;
        n += @intFromBool(!(c == prev and set[c]));
        prev = c;
    }
    last.* = prev;
    return n;
}
