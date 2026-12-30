//! `Uint8Array` to and from base64 and hex (ECMA-262, "Uint8Array Objects").
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const lexer = @import("../lexer.zig");
const typed = @import("typed_array.zig");
const binary = @import("binary.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = @import("function.zig").Def;

const standard = std.base64.standard_alphabet_chars;
const for_urls = std.base64.url_safe_alphabet_chars;

fn thisArray(rt: *Runtime, c: *const Call) Error!*obj.Typed {
    if (c.this == .object and c.this.object.data == .typed_array and c.this.object.data.typed_array.kind == .u8) return c.this.object.data.typed_array;
    return rt.throwType("this is not a Uint8Array", .{});
}

fn bytesOf(rt: *Runtime, t: *const obj.Typed) Error![]u8 {
    const n = typed.length(t) orelse return rt.throwType("Cannot perform operation on a detached ArrayBuffer", .{});
    return t.buffer.data.array_buffer.slice()[t.offset..][0..n];
}

fn text(rt: *Runtime, x: Value) Error!*string.String {
    return if (x == .string) x.string else rt.throwType("The argument is not a string", .{});
}

const Options = struct {
    urls: bool = false,
    last: enum { loose, strict, @"stop-before-partial" } = .loose,
    omit: bool = false,

    fn of(rt: *Runtime, x: Value, writes: bool) Error!Options {
        var o: Options = .{};
        if (x == .undefined) return o;
        if (x != .object) return rt.throwType("The options are not an object", .{});
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        const alphabet = try get(rt, x, "alphabet");
        if (alphabet != .undefined) {
            o.urls = try is(rt, alphabet, "base64url");
            if (!o.urls and !try is(rt, alphabet, "base64")) return rt.throwType("alphabet is neither \"base64\" nor \"base64url\"", .{});
        }
        if (writes) {
            o.omit = rt.toBoolean(try get(rt, x, "omitPadding"));
            return o;
        }
        const how = try get(rt, x, "lastChunkHandling");
        if (how == .undefined) return o;
        inline for (comptime std.enums.values(@TypeOf(o.last))) |k| if (try is(rt, how, @tagName(k))) {
            o.last = k;
            return o;
        };
        return rt.throwType("lastChunkHandling is none of \"loose\", \"strict\" and \"stop-before-partial\"", .{});
    }

    fn get(rt: *Runtime, x: Value, name: []const u8) Error!Value {
        const y = try x.object.get(rt, .{ .string = try rt.intern(.{ .latin1 = name }) });
        try rt.rootValue(y);
        return y;
    }

    fn is(rt: *Runtime, x: Value, want: []const u8) Error!bool {
        return x == .string and (try x.string.view(rt)).eqlAscii(want);
    }
};

const Read = struct { read: usize = 0, bad: bool = false };

fn skipSpace(s: string.View, at: usize) usize {
    var i = at;
    while (i < s.len()) : (i += 1) switch (s.at(i)) {
        '\t', '\n', 12, '\r', ' ' => {},
        else => break,
    };
    return i;
}

/// FromBase64. Adds at most `most` bytes to `out`.
fn decode(rt: *Runtime, s: string.View, o: Options, most: usize, out: *std.ArrayList(u8)) Error!Read {
    var r: Read = .{};
    if (most == 0) return r;
    try rt.tick(s.len() / 8);
    var chunk: u32 = 0;
    var n: u8 = 0;
    var i: usize = 0;
    while (true) {
        i = skipSpace(s, i);
        if (i == s.len()) {
            if (n > 0) {
                if (o.last == .@"stop-before-partial") return r;
                if (o.last == .strict or n == 1) return .{ .read = r.read, .bad = true };
                try last(rt, chunk, n, out);
            }
            return .{ .read = s.len() };
        }
        const c = s.at(i);
        i += 1;
        if (c == '=') {
            const bad: Read = .{ .read = r.read, .bad = true };
            if (n < 2) return bad;
            i = skipSpace(s, i);
            if (n == 2) {
                if (i == s.len()) return if (o.last == .@"stop-before-partial") r else bad;
                if (s.at(i) == '=') i = skipSpace(s, i + 1);
            }
            if (i < s.len()) return bad;
            const unused: u32 = if (n == 2) 0xf else 0x3;
            if (o.last == .strict and chunk & unused != 0) return bad;
            try last(rt, chunk, n, out);
            return .{ .read = s.len() };
        }
        const six: u32 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            else => if (c == @as(u16, if (o.urls) '-' else '+')) 62 else if (c == @as(u16, if (o.urls) '_' else '/')) 63 else return .{ .read = r.read, .bad = true },
        };
        const left = most - out.items.len;
        if (left == 1 and n == 2 or left == 2 and n == 3) return r;
        chunk = chunk << 6 | six;
        n += 1;
        if (n < 4) continue;
        try out.appendSlice(rt.gpa, &.{ @truncate(chunk >> 16), @truncate(chunk >> 8), @truncate(chunk) });
        chunk = 0;
        n = 0;
        r.read = i;
        if (out.items.len == most) return r;
    }
}

/// The one or two bytes of a chunk of two or three characters.
fn last(rt: *Runtime, chunk: u32, n: u8, out: *std.ArrayList(u8)) Error!void {
    if (n == 2) return out.append(rt.gpa, @truncate(chunk >> 4));
    try out.appendSlice(rt.gpa, &.{ @truncate(chunk >> 10), @truncate(chunk >> 2) });
}

/// FromHex.
fn unhex(rt: *Runtime, s: string.View, most: usize, out: *std.ArrayList(u8)) Error!Read {
    if (s.len() % 2 != 0) return .{ .bad = true };
    try rt.tick(s.len() / 8);
    var i: usize = 0;
    while (i < s.len() and out.items.len < most) : (i += 2) {
        const a: u32 = lexer.hexDigit(s.at(i)) orelse return .{ .read = i, .bad = true };
        const b: u32 = lexer.hexDigit(s.at(i + 1)) orelse return .{ .read = i, .bad = true };
        try out.append(rt.gpa, @intCast(a * 16 + b));
    }
    return .{ .read = i };
}

fn broken(rt: *Runtime, hex: bool) Error {
    return rt.throwSyntaxMsg("The string is not {s}", .{if (hex) "hexadecimal" else "base64"});
}

/// Magic 1: hex.
fn from(rt: *Runtime, c: *const Call) Error!Value {
    const hex = c.native().magic == 1;
    const s = try text(rt, c.arg(0));
    const o: Options = if (hex) .{} else try .of(rt, c.arg(1), false);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.gpa);
    const w = try s.view(rt);
    const r = if (hex) try unhex(rt, w, std.math.maxInt(usize), &out) else try decode(rt, w, o, std.math.maxInt(usize), &out);
    if (r.bad) return broken(rt, hex);
    const made = try binary.allocView(rt, rt.realm.typed[@intFromEnum(typed.Kind.u8)][1].?, out.items.len, .u8);
    @memcpy(try bytesOf(rt, made.data.typed_array), out.items);
    return .{ .object = made };
}

fn setFrom(rt: *Runtime, c: *const Call) Error!Value {
    const hex = c.native().magic == 1;
    const t = try thisArray(rt, c);
    const s = try text(rt, c.arg(0));
    const o: Options = if (hex) .{} else try .of(rt, c.arg(1), false);
    const to = try bytesOf(rt, t);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.gpa);
    const w = try s.view(rt);
    const r = if (hex) try unhex(rt, w, to.len, &out) else try decode(rt, w, o, to.len, &out);
    // What came before the fault is written all the same.
    @memcpy(to[0..out.items.len], out.items);
    if (r.bad) return broken(rt, hex);
    const made = try rt.newObject();
    try rt.heap.root(&made.cell);
    try made.put(rt, .{ .string = try rt.intern(.{ .latin1 = "read" }) }, .num(r.read), .all);
    try made.put(rt, .{ .string = try rt.intern(.{ .latin1 = "written" }) }, .num(out.items.len), .all);
    return .{ .object = made };
}

fn to_(rt: *Runtime, c: *const Call) Error!Value {
    const hex = c.native().magic == 1;
    const t = try thisArray(rt, c);
    const o: Options = if (hex) .{} else try .of(rt, c.arg(0), true);
    const b = try bytesOf(rt, t);
    try rt.tick(b.len / 8);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.gpa);
    if (hex) {
        try out.ensureTotalCapacityPrecise(rt.gpa, b.len * 2);
        for (b) |x| for ([_]u8{ x >> 4, x & 15 }) |d| try out.append(rt.gpa, "0123456789abcdef"[d]);
        return .{ .string = try string.fromLatin1(rt, out.items) };
    }
    const chars = if (o.urls) for_urls else standard;
    try out.ensureTotalCapacityPrecise(rt.gpa, (b.len + 2) / 3 * 4);
    var i: usize = 0;
    while (i < b.len) : (i += 3) {
        const n = @min(b.len - i, 3);
        var x: u32 = 0;
        for (0..3) |k| x = x << 8 | (if (k < n) b[i + k] else 0);
        for (0..4) |k| {
            if (k <= n) try out.append(rt.gpa, chars[x >> @intCast(18 - 6 * k) & 63]) else if (!o.omit) try out.append(rt.gpa, '=');
        }
    }
    return .{ .string = try string.fromLatin1(rt, out.items) };
}

pub const statics = [_]Def{
    .{ .name = "fromBase64", .f = from, .len = 1 },
    .{ .name = "fromHex", .f = from, .len = 1, .magic = 1 },
};

pub const methods = [_]Def{
    .{ .name = "setFromBase64", .f = setFrom, .len = 1 },
    .{ .name = "setFromHex", .f = setFrom, .len = 1, .magic = 1 },
    .{ .name = "toBase64", .f = to_ },
    .{ .name = "toHex", .f = to_, .magic = 1 },
};
