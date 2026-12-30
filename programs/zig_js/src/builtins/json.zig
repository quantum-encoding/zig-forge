//! JSON.parse and JSON.stringify.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const number = @import("../number.zig");
const convert = @import("../convert.zig");
const function = @import("function.zig");
const array = @import("array.zig");
const Runtime = @import("../runtime.zig").Runtime;
const hexDigit = @import("../lexer.zig").hexDigit;
const Builder = string.Builder;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

const Parser = struct {
    rt: *Runtime,
    w: string.View,
    i: usize = 0,

    fn bad(p: *Parser) Error {
        if (p.i >= p.w.len()) return p.rt.throwSyntaxMsg("Unexpected end of JSON input", .{});
        return p.rt.throwSyntaxMsg("Unexpected token '{f}' in JSON at position {d}", .{ p.rt.fmtView(p.w.slice(p.i, p.i + p.w.codePoint(p.i).len)), p.i });
    }

    fn space(p: *Parser) void {
        while (p.i < p.w.len()) : (p.i += 1) switch (p.w.at(p.i)) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    fn at(p: *const Parser) u16 {
        return if (p.i < p.w.len()) p.w.at(p.i) else 0xffff;
    }

    fn word(p: *Parser, comptime s: []const u8, x: Value) Error!Value {
        for (s) |c| {
            if (p.at() != c) return p.bad();
            p.i += 1;
        }
        return x;
    }

    fn value(p: *Parser) Error!Value {
        try p.rt.checkStack();
        try p.rt.tick(1);
        p.space();
        switch (p.at()) {
            '{' => {
                p.i += 1;
                const o = try p.rt.newObject();
                const m = p.rt.heap.mark();
                p.space();
                if (p.at() == '}') {
                    p.i += 1;
                    return .{ .object = o };
                }
                while (true) {
                    p.space();
                    if (p.at() != '"') return p.bad();
                    const k = try p.rt.toKeyString(try p.text());
                    p.space();
                    if (p.at() != ':') return p.bad();
                    p.i += 1;
                    try o.put(p.rt, k, try p.value(), .all);
                    p.rt.heap.release(m);
                    p.space();
                    const c = p.at();
                    if (c != ',' and c != '}') return p.bad();
                    p.i += 1;
                    if (c == '}') return .{ .object = o };
                }
            },
            '[' => {
                p.i += 1;
                const a = try p.rt.newArray(&.{});
                const m = p.rt.heap.mark();
                p.space();
                if (p.at() == ']') {
                    p.i += 1;
                    return .{ .object = a };
                }
                while (true) {
                    try array.append(p.rt, a, try p.value());
                    p.rt.heap.release(m);
                    p.space();
                    const c = p.at();
                    if (c != ',' and c != ']') return p.bad();
                    p.i += 1;
                    if (c == ']') return .{ .object = a };
                }
            },
            '"' => return .{ .string = try p.text() },
            't' => return p.word("true", .{ .bool = true }),
            'f' => return p.word("false", .{ .bool = false }),
            'n' => return p.word("null", .null),
            '-', '0'...'9' => {
                const start = p.i;
                if (p.at() == '-') p.i += 1;
                if (p.at() == '0') p.i += 1 else try p.digits();
                if (p.at() == '.') {
                    p.i += 1;
                    try p.digits();
                }
                if (p.at() | 0x20 == 'e') {
                    p.i += 1;
                    if (p.at() == '+' or p.at() == '-') p.i += 1;
                    try p.digits();
                }
                return .{ .number = try number.fromString(p.rt.gpa, p.w.slice(start, p.i)) };
            },
            else => return p.bad(),
        }
    }

    fn digits(p: *Parser) Error!void {
        if (!(p.at() >= '0' and p.at() <= '9')) return p.bad();
        while (p.at() >= '0' and p.at() <= '9') p.i += 1;
    }

    fn text(p: *Parser) Error!*string.String {
        p.i += 1;
        var b: Builder = .init(p.rt);
        defer b.deinit();
        while (true) {
            const run = p.i;
            while (p.i < p.w.len()) : (p.i += 1) {
                const c = p.w.at(p.i);
                if (c == '"' or c == '\\' or c < 0x20) break;
            }
            try b.view(p.w.slice(run, p.i));
            const c = p.at();
            if (p.i >= p.w.len() or c < 0x20) return p.bad();
            p.i += 1;
            if (c == '"') return b.finish();
            const e = p.at();
            if (p.i >= p.w.len()) return p.bad();
            switch (e) {
                '"', '\\', '/' => try b.unit(e),
                'b' => try b.unit(8),
                'f' => try b.unit(12),
                'n' => try b.unit('\n'),
                'r' => try b.unit('\r'),
                't' => try b.unit('\t'),
                'u' => {
                    var x: u16 = 0;
                    for (0..4) |_| {
                        p.i += 1;
                        x = x *% 16 +% (if (p.i < p.w.len()) hexDigit(p.at()) orelse return p.bad() else return p.bad());
                    }
                    try b.unit(x);
                },
                else => return p.bad(),
            }
            p.i += 1;
        }
    }
};

/// The value `s` stands for. The caller keeps `s`.
pub fn parseText(rt: *Runtime, s: *string.String) Error!Value {
    try rt.tick(s.len / 2);
    var p: Parser = .{ .rt = rt, .w = try s.view(rt) };
    const x = try p.value();
    p.space();
    return if (p.i < p.w.len()) p.bad() else x;
}

fn parse(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const x = try parseText(rt, s);
    if (!c.arg(1).isCallable()) return x;
    const root = try rt.newObject();
    try root.createData(rt, rt.emptyKey(), x);
    return revive(rt, root, rt.emptyKey(), c.arg(1));
}

fn revive(rt: *Runtime, holder: *Object, k: Key, f: Value) Error!Value {
    try rt.checkStack();
    const x = try holder.get(rt, k);
    if (x == .object) {
        const o = x.object;
        const m = rt.heap.mark();
        if (try convert.isArray(rt, x)) {
            const n = try array.lengthOf(rt, o);
            var i: u64 = 0;
            while (i < n) : (i += 1) {
                try reviveOne(rt, o, try convert.indexKey(rt, i), f);
                rt.heap.release(m);
            }
        } else {
            var keys = try o.ownKeys(rt);
            defer keys.deinit(rt.gpa);
            // The key list is fixed before the reviver can change the object.
            var w: usize = 0;
            for (keys.items) |key| {
                if (key == .symbol) continue;
                const p = (try o.getOwn(rt, key)) orelse continue;
                if (!p.attr.enumerable) continue;
                keys.items[w] = key;
                w += 1;
            }
            const inner = rt.heap.mark();
            for (keys.items[0..w]) |key| {
                try reviveOne(rt, o, key, f);
                rt.heap.release(inner);
            }
        }
    }
    return rt.call(f, .{ .object = holder }, &.{ try rt.keyToValue(k), x });
}

fn reviveOne(rt: *Runtime, o: *Object, k: Key, f: Value) Error!void {
    try rt.tick(1);
    const y = try revive(rt, o, k, f);
    if (y == .undefined) _ = try o.delete(rt, k) else _ = try o.defineOwn(rt, k, v.Desc.data(y, .all));
}

const Writer = struct {
    rt: *Runtime,
    b: Builder,
    replacer: Value = .undefined,
    allow: ?[]const Key = null,
    gap: string.View = .{ .latin1 = "" },
    stack: std.ArrayList(*Object) = .empty,

    fn newline(w: *Writer) Error!void {
        try w.rt.tick(w.stack.items.len);
        try w.b.unit('\n');
        for (w.stack.items) |_| try w.b.view(w.gap);
    }

    /// False when the value is not representable (undefined, functions, symbols).
    fn property(w: *Writer, holder: ?*Object, k: Key, given: Value) Error!bool {
        const rt = w.rt;
        try rt.checkStack();
        try rt.tick(1);
        var x = given;
        if (x == .object or x == .bigint) {
            const f = try rt.getV(x, rt.key(.toJSON));
            if (f.isCallable()) x = try rt.call(f, x, &.{try rt.keyToValue(k)});
        }
        if (w.replacer != .undefined) {
            const h = holder orelse blk: {
                const o = try rt.newObject();
                try o.createData(rt, k, given);
                break :blk o;
            };
            x = try rt.call(w.replacer, .{ .object = h }, &.{ try rt.keyToValue(k), x });
        }
        if (x == .object) switch (x.object.data) {
            .number => x = .double(try rt.toNumber(x)),
            .string => x = .str(try rt.toStr(x)),
            .boolean => |t| x = if (t) .{ .bool = true } else .{ .bool = false },
            .bigint => |t| x = .{ .bigint = t },
            else => {},
        };
        switch (x) {
            .null => try w.b.latin1("null"),
            .bool => |t| try w.b.latin1(if (t) "true" else "false"),
            .string => |s| try quote(&w.b, try s.view(rt)),
            .number => |n| {
                var buf: [number.max_string]u8 = undefined;
                try w.b.latin1(if (std.math.isFinite(n)) number.toString(&buf, n) else "null");
            },
            .bigint => return rt.throwType("Do not know how to serialize a BigInt", .{}),
            .object => |o| {
                if (o.flags.callable) return false;
                try w.object(o);
            },
            else => return false,
        }
        return true;
    }

    fn object(w: *Writer, o: *Object) Error!void {
        const rt = w.rt;
        for (w.stack.items) |x| if (x == o) return rt.throwType("Converting circular structure to JSON", .{});
        try rt.tick(w.stack.items.len / 8);
        try w.stack.append(rt.gpa, o);
        const is_array = try convert.isArray(rt, .{ .object = o });
        try w.b.unit(if (is_array) '[' else '{');
        var any = false;
        const m = rt.heap.mark();
        if (is_array) {
            const n = try array.lengthOf(rt, o);
            var i: u64 = 0;
            while (i < n) : (i += 1) {
                if (any) try w.b.unit(',');
                any = true;
                if (w.gap.len() > 0) try w.newline();
                const k = try convert.indexKey(rt, i);
                if (!try w.property(o, k, try o.get(rt, k))) try w.b.latin1("null");
                rt.heap.release(m);
            }
        } else {
            var own: std.ArrayList(Key) = .empty;
            defer own.deinit(rt.gpa);
            if (w.allow == null) {
                var keys = try o.ownKeys(rt);
                defer keys.deinit(rt.gpa);
                for (keys.items) |k| {
                    if (k == .symbol) continue;
                    const p = (try o.getOwn(rt, k)) orelse continue;
                    if (p.attr.enumerable) try own.append(rt.gpa, k);
                }
            }
            const inner = rt.heap.mark();
            for (w.allow orelse own.items) |k| {
                const x = try o.get(rt, k);
                // The key goes out first and is taken back if the value has no JSON form.
                const before = w.b.save();
                if (any) try w.b.unit(',');
                if (w.gap.len() > 0) try w.newline();
                try quote(&w.b, try (try rt.keyToString(k)).view(rt));
                try w.b.latin1(if (w.gap.len() > 0) ": " else ":");
                if (try w.property(o, k, x)) any = true else w.b.restore(before);
                rt.heap.release(inner);
            }
        }
        _ = w.stack.pop();
        if (any and w.gap.len() > 0) try w.newline();
        try w.b.unit(if (is_array) ']' else '}');
    }
};

fn quote(b: *Builder, w: string.View) Error!void {
    try b.rt.tick(w.len() / 2);
    try b.unit('"');
    var i: usize = 0;
    while (i < w.len()) {
        const p = w.codePoint(i);
        i += p.len;
        switch (p.cp) {
            '"' => try b.latin1("\\\""),
            '\\' => try b.latin1("\\\\"),
            8 => try b.latin1("\\b"),
            12 => try b.latin1("\\f"),
            '\n' => try b.latin1("\\n"),
            '\r' => try b.latin1("\\r"),
            '\t' => try b.latin1("\\t"),
            else => if (p.cp < 0x20 or (p.cp >= 0xd800 and p.cp < 0xe000))
                try b.print("\\u{x:0>4}", .{p.cp})
            else
                try b.codePoint(p.cp),
        }
    }
    try b.unit('"');
}

fn stringify(rt: *Runtime, c: *const Call) Error!Value {
    var w: Writer = .{ .rt = rt, .b = .init(rt) };
    defer w.b.deinit();
    defer w.stack.deinit(rt.gpa);
    var allow: std.ArrayList(Key) = .empty;
    defer allow.deinit(rt.gpa);
    const r = c.arg(1);
    if (r.isCallable()) {
        w.replacer = r;
    } else if (try convert.isArray(rt, r)) {
        const n = try array.lengthOf(rt, r.object);
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            try rt.tick(1 + allow.items.len / 16);
            const x = try r.object.get(rt, try convert.indexKey(rt, i));
            const named = x == .string or x == .number or (x == .object and (x.object.data == .string or x.object.data == .number));
            if (!named) continue;
            const k = try rt.toKeyString(try rt.toStr(x));
            for (allow.items) |y| {
                if (y.eql(k)) break;
            } else try allow.append(rt.gpa, k);
        }
        w.allow = allow.items;
    }
    var s = c.arg(2);
    if (s == .object) switch (s.object.data) {
        .number => s = .double(try rt.toNumber(s)),
        .string => s = .str(try rt.toStr(s)),
        else => {},
    };
    try rt.rootValue(s);
    if (s == .number) {
        const n = std.math.clamp(try rt.toInteger(s), 0, 10);
        w.gap = .{ .latin1 = "          "[0..@intFromFloat(n)] };
    } else if (s == .string) {
        const g = try s.string.view(rt);
        w.gap = g.slice(0, @min(10, g.len()));
    }
    if (!try w.property(null, rt.emptyKey(), c.arg(0))) return .undefined;
    return .{ .string = try w.b.finish() };
}

pub const methods = [_]function.Def{
    .{ .name = "parse", .f = parse, .len = 2 },
    .{ .name = "stringify", .f = stringify, .len = 3 },
};
