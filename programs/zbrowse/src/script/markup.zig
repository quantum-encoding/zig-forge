//! Between trees and HTML text: `innerHTML` and its relatives, by HTML §13.3 and §13.4.

const std = @import("std");
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const bind = @import("bind.zig");
const node = @import("node.zig");
const World = @import("world.zig").World;
const NodeId = dom.NodeId;
const Error = bind.Error;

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

pub fn attrPrefix(ns: dom.AttrNs, name: []const u8) []const u8 {
    return switch (ns) {
        .none => "",
        .xlink => "xlink:",
        .xml => "xml:",
        .xmlns => if (std.mem.eql(u8, name, "xmlns")) "" else "xmlns:",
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
                    try o.put(attrPrefix(a.ns, a.name));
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
        return if (n.content != dom.none) o.w.doc.get(n.content).first else n.first;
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
    while (x != dom.none) : (x = d.get(x).next) {
        const m = w.pins.items.len;
        defer w.pins.shrinkRetainingCapacity(m);
        w.doc.append(f, try node.clone(w, &d, x, true));
    }
    return f;
}
