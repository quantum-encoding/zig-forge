//! Selectors as scripts use them: `querySelector`, `matches` and `closest`.

const std = @import("std");
const dom = @import("../html/dom.zig");
const Flat = @import("../html/flat.zig").Flat;
const selector = @import("../css/selector.zig");
const css_tokenizer = @import("../css/tokenizer.zig");
const bind = @import("bind.zig");
const exception = @import("exception.zig");
const collection = @import("collection.zig");
const node = @import("node.zig");
const World = @import("world.zig").World;
const js = bind.js;
const NodeId = dom.NodeId;
const Error = bind.Error;

/// Selectors read before, since pages ask the same few again and again.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(?[]const selector.Complex) = .empty,

    const most = 512;

    pub fn init(a: std.mem.Allocator) Cache {
        return .{ .arena = .init(a) };
    }

    pub fn deinit(c: *Cache) void {
        c.arena.deinit();
    }

    fn get(c: *Cache, text: []const u8) error{OutOfMemory}!?[]const selector.Complex {
        if (c.map.get(text)) |l| return l;
        if (c.map.count() >= most) {
            _ = c.arena.reset(.free_all);
            c.map = .empty;
        }
        const a = c.arena.allocator();
        const own = try a.dupe(u8, text);
        const toks = try css_tokenizer.tokenize(a, own);
        const l = if (toks.len == 0) null else try (selector.Parser{ .arena = a }).list(toks, false, 0);
        try c.map.put(a, own, l);
        return l;
    }
};

const Search = struct {
    w: *World,
    list: []const selector.Complex,
    m: selector.Matcher,
    flat: Flat,

    /// `from` is in the tree the selectors are for.
    fn init(s: *Search, w: *World, text: []const u8, scope: NodeId, from: NodeId) Error!void {
        s.flat = .{ .doc = w.doc };
        try w.rt.tick(1 + text.len);
        const l = try w.selectors.get(text) orelse
            return exception.throw(w, .SyntaxError, "'{s}' is not a valid selector", .{text[0..@min(text.len, 200)]});
        var m = selector.Matcher.direct(w.doc);
        m.scope = scope;
        if (w.doc.shadows.count() > 0) {
            m.host = w.doc.hostOf(w.doc.topOf(from));
            if (std.ascii.findIgnoreCase(text, "has-slotted") != null) {
                try w.rt.tick(w.doc.nodes.items.len);
                s.flat = try .build(w.a, w.doc);
                errdefer s.flat.deinit(w.a);
                try w.worked();
                m.flat = &s.flat;
            }
            try w.worked();
        }
        s.w = w;
        s.list = l;
        s.m = m;
    }

    fn deinit(s: *Search) void {
        s.flat.deinit(s.w.a);
    }

    fn matches(s: *Search, id: NodeId) Error!bool {
        const before = s.m.steps;
        const hit = for (s.list) |*c| {
            if (c.pseudo == .none and s.m.matches(c, id)) break true;
        } else false;
        try s.w.rt.tick(1 + s.m.steps - before);
        try s.w.worked();
        return hit;
    }
};

pub const Method = enum { querySelector, querySelectorAll, matches, webkitMatchesSelector, closest };

pub fn call(rt: *js.Runtime, c: *const js.Call) Error!js.Value {
    const w = bind.ofRuntime(rt);
    const id = try node.this(rt, c);
    try bind.need(rt, c, 1);
    const what: Method = @enumFromInt(c.native().magic);
    const kind = w.doc.get(id).kind;
    if (kind != .element and (what != .querySelector and what != .querySelectorAll or kind != .document and kind != .fragment))
        return rt.throwType("Illegal invocation", .{});
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    // For a document `:scope` is its root element, and for a fragment nothing.
    var s: Search = undefined;
    try s.init(w, t.s, if (kind == .document) dom.none else id, id);
    defer s.deinit();
    switch (what) {
        .matches, .webkitMatchesSelector => return bind.boolean(try s.matches(id)),
        .closest => {
            var x = id;
            while (x != dom.none and w.doc.get(x).kind == .element) : (x = w.doc.get(x).parent) if (try s.matches(x)) return w.value(x);
            return .null;
        },
        .querySelector => {
            var x = w.doc.nextInTree(id, id);
            while (x != dom.none) : (x = w.doc.nextInTree(x, id)) if (w.doc.get(x).kind == .element and try s.matches(x)) return w.value(x);
            return .null;
        },
        .querySelectorAll => {
            var found: std.ArrayList(NodeId) = .empty;
            defer found.deinit(w.a);
            var x = w.doc.nextInTree(id, id);
            while (x != dom.none) : (x = w.doc.nextInTree(x, id)) {
                if (w.doc.get(x).kind == .element and try s.matches(x)) try found.append(w.a, x) else try rt.tick(1);
            }
            return collection.fixed(w, found.items);
        },
    }
}

pub const parent_methods = [_]bind.Method{
    .{ .name = "querySelector", .f = call, .len = 1, .magic = @intFromEnum(Method.querySelector) },
    .{ .name = "querySelectorAll", .f = call, .len = 1, .magic = @intFromEnum(Method.querySelectorAll) },
};
pub const element_methods = [_]bind.Method{
    .{ .name = "matches", .f = call, .len = 1, .magic = @intFromEnum(Method.matches) },
    .{ .name = "webkitMatchesSelector", .f = call, .len = 1, .magic = @intFromEnum(Method.webkitMatchesSelector) },
    .{ .name = "closest", .f = call, .len = 1, .magic = @intFromEnum(Method.closest) },
};
