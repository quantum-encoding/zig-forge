//! `console`, by the Console standard. Lines go to the host; nothing of the page's is changed or
//! called while a value is written out, so a hostile object cannot act through it.

const std = @import("std");
const bind = @import("bind.zig");
const host = @import("host.zig");
const policy = @import("policy.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const max_depth = 3;
const max_items = 100;

const Printer = struct {
    w: *World,
    b: std.ArrayList(u8) = .empty,

    fn full(p: *const Printer) bool {
        return p.b.items.len >= policy.limits.console_bytes;
    }

    fn put(p: *Printer, s: []const u8) Error!void {
        const room = policy.limits.console_bytes -| p.b.items.len;
        if (s.len <= room) return p.b.appendSlice(p.w.a, s);
        // Not in the middle of a character.
        var n = room;
        while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
        try p.b.appendSlice(p.w.a, s[0..n]);
        if (room > 0) try p.b.appendNTimes(p.w.a, '.', room - n + 3);
    }

    fn str(p: *Printer, s: *js.string.String) Error!void {
        const t = try bind.text(p.w.rt, .{ .string = s });
        defer t.deinit();
        try p.put(t.s);
    }

    /// The value of a plain property, without running a getter or a proxy's trap.
    fn plain(o: *js.Object, rt: *Runtime, name: []const u8) Error!?Value {
        var x: ?*js.Object = o;
        const k = try bind.keyOf(rt, name);
        while (x) |y| : (x = y.proto) {
            if (y.data == .proxy or y.data == .host and y.data.host.tag.exotic != null) return null;
            const p = try y.getOwn(rt, k) orelse continue;
            return if (p.attr.accessor) null else p.value;
        }
        return null;
    }

    fn value(p: *Printer, v: Value, depth: usize) Error!void {
        const rt = p.w.rt;
        try rt.tick(8);
        if (p.full()) return;
        switch (v) {
            .string => |s| {
                if (depth == 0) return p.str(s);
                try p.put("\"");
                try p.str(s);
                try p.put("\"");
            },
            .symbol => |s| {
                try p.put("Symbol(");
                if (s.description) |d| try p.str(d);
                try p.put(")");
            },
            .bigint => {
                try p.str(try rt.toStr(v));
                try p.put("n");
            },
            .number => |x| if (x == 0 and std.math.signbit(x)) try p.put("-0") else try p.str(try rt.toStr(v)),
            .object => |o| try p.object(o, depth),
            else => try p.str(try rt.toStr(v)),
        }
    }

    fn object(p: *Printer, o: *js.Object, depth: usize) Error!void {
        const rt = p.w.rt;
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        if (o.data == .proxy) return p.put("Proxy {}");
        if (o.flags.callable) {
            try p.put("function ");
            if (try plain(o, rt, "name")) |n| if (n == .string) try p.str(n.string);
            return p.put("()");
        }
        if (try plain(o, rt, "message")) |msg| if (o.data == .err and msg == .string) {
            if (try plain(o, rt, "name")) |n| if (n == .string) try p.str(n.string);
            try p.put(": ");
            return p.str(msg.string);
        };
        if (o.data == .host) {
            // DOM objects by their interface.
            const tag = try plain(o.proto orelse return p.put("{}"), rt, "constructor") orelse return p.put("{}");
            if (tag == .object) if (try plain(tag.object, rt, "name")) |n| if (n == .string) return p.str(n.string);
            return p.put("{}");
        }
        const is_array = o.data == .array;
        if (depth >= max_depth) return p.put(if (is_array) "[…]" else "{…}");
        try p.put(if (is_array) "[" else "{");
        var keys = try o.ownKeys(rt);
        defer keys.deinit(rt.gpa);
        var n: usize = 0;
        for (keys.items) |k| {
            const d = try o.getOwn(rt, k) orelse continue;
            if (!d.attr.enumerable) continue;
            if (n > 0) try p.put(", ");
            if (n == max_items or p.full()) {
                try p.put("…");
                break;
            }
            n += 1;
            if (!is_array or k != .index) {
                try p.str(try rt.keyToString(k));
                try p.put(": ");
            }
            if (d.attr.accessor) try p.put("(...)") else try p.value(d.value, depth + 1);
        }
        try p.put(if (is_array) "]" else "}");
    }

    /// The Formatter of the standard: `%s`, `%d`, `%i`, `%f`, `%o`, `%O`; `%c` is dropped.
    fn all(p: *Printer, args: []const Value) Error!void {
        const rt = p.w.rt;
        var next: usize = 0;
        if (args.len > 1 and args[0] == .string) {
            const t = try bind.text(rt, args[0]);
            defer t.deinit();
            next = 1;
            var i: usize = 0;
            while (i < t.s.len) {
                const at = std.mem.indexOfScalarPos(u8, t.s, i, '%') orelse t.s.len;
                try p.put(t.s[i..at]);
                i = at;
                if (at + 1 >= t.s.len) {
                    try p.put(t.s[at..]);
                    break;
                }
                i = at + 2;
                const c = t.s[at + 1];
                if (c == '%') {
                    try p.put("%");
                } else if (std.mem.indexOfScalar(u8, "sdifoOc", c) == null or next >= args.len) {
                    try p.put(t.s[at..i]);
                } else {
                    const v = args[next];
                    next += 1;
                    switch (c) {
                        'c' => {},
                        'd', 'i', 'f' => if (v == .object or v == .symbol) try p.put("NaN") else {
                            const x = if (v == .bigint) std.math.nan(f64) else try rt.toNumber(v);
                            try p.value(.{ .number = if (c == 'f') x else @trunc(x) }, 0);
                        },
                        else => try p.value(v, 0),
                    }
                }
            }
        }
        for (args[next..], next..) |v, i| {
            if (i > 0) try p.put(" ");
            try p.value(v, 0);
        }
    }
};

/// `v` as the console shows it. Owned by the caller, from `w.a`.
pub fn show(w: *World, v: Value) Error![]u8 {
    var p: Printer = .{ .w = w };
    errdefer p.b.deinit(w.a);
    try p.value(v, 0);
    return p.b.toOwnedSlice(w.a);
}

pub fn line(w: *World, level: host.Level, text: []const u8, at: u32) Error!void {
    if (w.lines > policy.limits.console_lines) return;
    w.lines += 1;
    if (w.lines > policy.limits.console_lines) return w.host.post(w.host.ctx, .{ .log = .{ .level = .warn, .text = "Further console messages are not shown" } });
    try w.host.post(w.host.ctx, .{ .log = .{ .level = level, .text = text, .line = at } });
}

pub const Place = struct { name: []const u8 = "", line: u32 = 0, column: u32 = 0 };

/// The line of the script that is running; 0 for none.
fn lineOf(rt: *Runtime) u32 {
    return placeAt(bind.ofRuntime(rt), rt.position()).line;
}

/// Where an error was made.
pub fn placeOfError(w: *World, v: Value) Place {
    if (v != .object or v.object.data != .err) return .{};
    return placeAt(w, v.object.data.err);
}

/// Counted from the top of the file the script stands in.
fn placeAt(w: *World, at: anytype) Place {
    const s = at.source orelse return .{};
    const lc = js.lineColumn(s.view(w.rt) catch return .{}, at.pos);
    const line_ = std.math.lossyCast(u32, lc[0]);
    const column = std.math.lossyCast(u32, lc[1]);
    const x = w.scriptOf(s) orelse return .{ .line = line_, .column = column };
    return .{ .name = x.name, .line = line_ +| (x.line - 1), .column = column };
}

const Fn = enum { log, info, warn, @"error", debug, trace, dir, assert, count, countReset, time, timeLog, timeEnd, group, groupCollapsed, groupEnd, table };

fn call(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const what: Fn = @enumFromInt(c.native().magic);
    var p: Printer = .{ .w = w };
    defer p.b.deinit(w.a);
    try p.b.appendNTimes(w.a, ' ', 2 * w.indent);
    const level: host.Level = switch (what) {
        .info => .info,
        .warn, .countReset, .timeLog, .timeEnd => .log,
        .@"error", .assert => .@"error",
        .debug => .debug,
        else => .log,
    };
    var args = c.args;
    switch (what) {
        .log, .info, .warn, .@"error", .debug, .trace, .group, .groupCollapsed, .table => {},
        .dir => args = args[0..@min(args.len, 1)],
        .assert => {
            if (rt.toBoolean(c.arg(0))) return .undefined;
            args = args[@min(args.len, 1)..];
            try p.put(if (args.len > 0) "Assertion failed: " else "Assertion failed");
        },
        .groupEnd => {
            w.indent -|= 1;
            return .undefined;
        },
        .count, .countReset, .time, .timeLog, .timeEnd => {
            const t: bind.Text = if (c.arg(0) == .undefined) .{ .s = "default", .a = w.a } else try bind.text(rt, c.arg(0));
            defer t.deinit();
            const label = t.s[0..@min(t.s.len, 100)];
            const counts = what == .count or what == .countReset;
            const map = if (counts) &w.counts else &w.timers;
            const now = w.host.now(w.host.ctx);
            if (what == .count or what == .time or what == .countReset) {
                if (map.count() >= 1000 and !map.contains(label)) return .undefined;
                const e = try map.getOrPut(w.a, label);
                if (!e.found_existing) {
                    errdefer map.removeByPtr(e.key_ptr);
                    e.key_ptr.* = try w.a.dupe(u8, label);
                    e.value_ptr.* = if (counts) 0 else now;
                }
                if (what == .countReset) e.value_ptr.* = 0;
                if (what != .count) return .undefined;
                e.value_ptr.* += 1;
                try p.put(label);
                try p.put(": ");
                try p.value(.{ .number = e.value_ptr.* }, 0);
            } else {
                const start = map.get(label) orelse return .undefined;
                try p.put(label);
                try p.put(": ");
                try p.value(.{ .number = @round((now - start) * 1000) / 1000 }, 0);
                try p.put(" ms");
                if (what == .timeEnd) {
                    const e = map.fetchRemove(label).?;
                    w.a.free(e.key);
                }
            }
            args = &.{};
        },
    }
    try p.all(args);
    if (what == .group or what == .groupCollapsed) w.indent = @min(w.indent + 1, 20);
    try line(w, if (what == .warn) .warn else level, p.b.items, lineOf(rt));
    return .undefined;
}

pub fn deinit(w: *World) void {
    for ([_]*std.StringHashMapUnmanaged(f64){ &w.counts, &w.timers }) |m| {
        var it = m.keyIterator();
        while (it.next()) |k| w.a.free(k.*);
        m.deinit(w.a);
    }
}

pub fn install(w: *World) Error!void {
    const rt = w.rt;
    const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
    for (std.enums.values(Fn)) |f| try bind.putMethod(rt, o, .{ .name = @tagName(f), .f = call, .magic = @intFromEnum(f) });
    try o.put(rt, rt.sym(.toStringTag), try bind.name_(rt, "console"), .config);
    try rt.realm.global.put(rt, try bind.keyOf(rt, "console"), .{ .object = o }, .hidden);
}
