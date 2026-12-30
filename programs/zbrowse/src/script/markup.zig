//! Between trees and HTML text: `innerHTML` and its relatives, by HTML §13.3 and §13.4.

const std = @import("std");
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const bind = @import("bind.zig");
const node = @import("node.zig");
const World = @import("world.zig").World;
const NodeId = dom.NodeId;
const Error = bind.Error;
const js = bind.js;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const exception = @import("exception.zig");

fn isVoid(n: *const dom.Node) bool {
    if (n.ns != .html) return false;
    return switch (n.tag) {
        .area, .base, .br, .col, .embed, .hr, .img, .input, .link, .meta, .source, .track, .wbr, .basefont, .bgsound, .frame, .keygen, .param => true,
        else => false,
    };
}

/// Text in these is written as it is.
fn isRaw(n: *const dom.Node) bool {
    if (n.kind != .element or n.ns != .html) return false;
    return switch (n.tag) {
        .style, .script, .xmp, .iframe, .noembed, .noframes, .plaintext, .noscript => true,
        else => false,
    };
}

const Out = struct {
    w: *World,
    b: std.ArrayList(u8) = .empty,

    fn put(o: *Out, s: []const u8) Error!void {
        try o.w.rt.tick(s.len / 8);
        try o.b.appendSlice(o.w.a, s);
    }

    fn escaped(o: *Out, s: []const u8, in_attr: bool) Error!void {
        try o.w.rt.tick(s.len / 4);
        var from: usize = 0;
        for (s, 0..) |c, i| {
            const with: []const u8 = switch (c) {
                '&' => "&amp;",
                // <, > are escaped in attributes too since 2025.
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => if (in_attr) "&quot;" else continue,
                0xc2 => if (i + 1 < s.len and s[i + 1] == 0xa0) "&nbsp;" else continue,
                else => continue,
            };
            try o.b.appendSlice(o.w.a, s[from..i]);
            try o.b.appendSlice(o.w.a, with);
            from = i + @as(usize, if (c == 0xc2) 2 else 1);
        }
        try o.b.appendSlice(o.w.a, s[from..]);
    }

    fn open(o: *Out, id: NodeId) Error!void {
        const d = o.w.doc;
        const n = d.get(id);
        try o.w.rt.tick(1);
        switch (n.kind) {
            .element => {
                try o.put("<");
                try o.put(n.data);
                for (n.attrs) |a| {
                    try o.put(" ");
                    const p = d.attrPrefix(a.ns, a.name);
                    if (p.len > 0) for ([_][]const u8{ p, ":" }) |s| try o.put(s);
                    try o.put(a.name);
                    try o.put("=\"");
                    try o.escaped(a.value, true);
                    try o.put("\"");
                }
                try o.put(">");
            },
            .text => if (n.parent != dom.none and isRaw(d.get(n.parent))) try o.put(n.data) else try o.escaped(n.data, false),
            .comment => for ([_][]const u8{ "<!--", n.data, "-->" }) |s| try o.put(s),
            .pi => for ([_][]const u8{ "<?", n.data, " ", n.extra, ">" }) |s| try o.put(s),
            .doctype => for ([_][]const u8{ "<!DOCTYPE ", n.data, ">" }) |s| try o.put(s),
            .document, .fragment => {},
            .free => unreachable,
        }
    }

    fn close(o: *Out, id: NodeId) Error!void {
        const n = o.w.doc.get(id);
        if (n.kind != .element or isVoid(n)) return;
        for ([_][]const u8{ "</", n.data, ">" }) |s| try o.put(s);
    }

    fn inner(o: *Out, id: NodeId) NodeId {
        const n = o.w.doc.get(id);
        if (isVoid(n)) return dom.none;
        return if (n.kind == .element and n.content != dom.none) o.w.doc.get(n.content).first else n.first;
    }

    /// Up from a child, through the contents of templates too.
    fn up(o: *Out, id: NodeId) NodeId {
        const p = o.w.doc.get(id).parent;
        const h = o.w.doc.get(p).host;
        return if (h != dom.none) h else p;
    }

    /// Without recursion, since a script decides how deep the tree is.
    fn tree(o: *Out, top: NodeId, itself: bool) Error!void {
        if (itself) try o.open(top);
        var x = o.inner(top);
        while (x != dom.none) {
            try o.open(x);
            const first = o.inner(x);
            if (first != dom.none) {
                x = first;
                continue;
            }
            while (true) {
                try o.close(x);
                const next = o.w.doc.get(x).next;
                if (next != dom.none) {
                    x = next;
                    break;
                }
                x = o.up(x);
                if (x == top) {
                    x = dom.none;
                    break;
                }
            }
        }
        if (itself) try o.close(top);
    }
};

/// Owned by the caller, from `w.a`.
pub fn write(w: *World, id: NodeId, itself: bool) Error![]u8 {
    var o: Out = .{ .w = w };
    errdefer o.b.deinit(w.a);
    try o.tree(id, itself);
    return o.b.toOwnedSlice(w.a);
}

/// Parse `text` as the contents of `context`, an element, or of `body` when it is `none`. Gives a
/// pinned fragment. Scripts in it never run unless `scripts`.
pub fn read(w: *World, text: []const u8, context: NodeId, scripts: bool) Error!NodeId {
    try w.rt.tick(text.len);
    // The parser wants LF line endings, as pages get them when they are decoded.
    const lf = try std.mem.replaceOwned(u8, w.a, text, "\r\n", "\n");
    defer w.a.free(lf);
    std.mem.replaceScalar(u8, lf, '\r', '\n');
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const c: parser.Context = if (context == dom.none) .{ .name = "body" } else .{ .ns = w.doc.get(context).ns, .name = w.doc.get(context).data };
    const d = try parser.parse(arena.allocator(), w.a, lf, .{ .context = c, .scripting = true, .max_nodes = w.doc.max_nodes });
    if (!scripts) for (d.nodes.items) |*n| if (n.tag == .script) {
        n.script.started = true;
    };
    const f = try w.pin(try node.grow(w, w.doc.create(.{ .kind = .fragment })));
    var x = d.get(d.get(dom.Document.root).first).first;
    while (x != dom.none) : ({ d.walked(); x = d.get(x).next; }) {
        const m = w.pins.items.len;
        defer w.pins.shrinkRetainingCapacity(m);
        w.doc.append(f, try node.clone(w, &d, x, true));
    }
    return f;
}

/// Parse a whole page into a document of its own, which is pinned. Nothing in it runs or loads.
pub fn document(w: *World, text: []const u8) Error!NodeId {
    try w.rt.tick(text.len);
    const lf = try std.mem.replaceOwned(u8, w.a, text, "\r\n", "\n");
    defer w.a.free(lf);
    std.mem.replaceScalar(u8, lf, '\r', '\n');
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const d = try parser.parse(arena.allocator(), w.a, lf, .{ .max_nodes = w.doc.max_nodes });
    for (d.nodes.items) |*n| if (n.tag == .script) {
        n.script.started = true;
    };
    const id = try w.pin(try node.grow(w, w.doc.create(.{ .kind = .document })));
    w.more_documents = true;
    var x = d.get(dom.Document.root).first;
    while (x != dom.none) : ({ d.walked(); x = d.get(x).next; }) {
        const m = w.pins.items.len;
        defer w.pins.shrinkRetainingCapacity(m);
        w.doc.append(id, try node.clone(w, &d, x, true));
    }
    return id;
}

const Parser = struct { world: *World, object: *js.Object = undefined };

fn newParser(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return .{ .object = (try bind.make(Parser, w, try bind.protoFor(w, c, .DOMParser), .{ .world = w })).object };
}

fn parseFromString(rt: *Runtime, c: *const Call) Error!Value {
    const w = (try bind.self(Parser, rt, c)).world;
    try bind.need(rt, c, 2);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const kind = try bind.text(rt, c.args[1]);
    defer kind.deinit();
    if (!std.mem.eql(u8, kind.s, "text/html")) {
        for ([_][]const u8{ "text/xml", "application/xml", "application/xhtml+xml", "image/svg+xml" }) |x|
            if (std.mem.eql(u8, kind.s, x)) return exception.throw(w, .NotSupportedError, "XML documents are not supported", .{});
        return rt.throwType("'{s}' is not a supported type", .{kind.s[0..@min(kind.s.len, 100)]});
    }
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const id = try document(w, t.s);
    // Such a document has the page's address.
    try node.grow(w, w.doc.setExtra2(id, "page"));
    return w.value(id);
}

pub const interfaces = [_]bind.Interface{
    .{ .id = .DOMParser, .construct = newParser, .methods = &.{.{ .name = "parseFromString", .f = parseFromString, .len = 2 }} },
};
