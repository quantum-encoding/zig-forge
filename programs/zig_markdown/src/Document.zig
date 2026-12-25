//! A parsed document: a tree of nodes in one array, and the text that they refer to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @This();

pub const Index = u32;
/// Stands for no node. Node 0 is the document itself, which is nobody's child.
pub const none: Index = 0;

pub const Tag = enum(u8) {
    document,
    quote,
    /// `flags.ordered`, `flags.loose`; the first number is `extra.number`.
    list,
    /// `level` is a `Task`; its own number is `extra.number`.
    item,
    paragraph,
    /// `level` is 1 to 6.
    heading,
    /// `text`, and what stands after the fence is `extra.span`.
    code_block,
    html_block,
    thematic_break,
    /// `extra.number` columns. The first row is the header.
    table,
    row,
    /// `level` is an `Alignment`.
    cell,
    /// The text of a note. Those that are referred to are the last blocks of the document, in
    /// the order of their numbers. `text` is the label; `extra.note` has the number, and how
    /// many references there are.
    footnote,

    text,
    soft_break,
    hard_break,
    code,
    html,
    emphasis,
    strong,
    strikethrough,
    /// The destination is `text` with `prefix()` before it; the title is `extra.span`.
    link,
    image,
    /// A reference to a footnote. `text` is the footnote's label; `extra.note` has its number,
    /// and which of the references to it this is.
    note,

    pub fn isBlock(t: Tag) bool {
        return @intFromEnum(t) < @intFromEnum(Tag.text);
    }

    pub fn isLeaf(t: Tag) bool {
        return switch (t) {
            .code_block, .html_block, .thematic_break, .text, .soft_break, .hard_break, .code, .html, .note => true,
            else => false,
        };
    }
};

pub const Task = enum(u8) { none, open, done };
pub const Alignment = enum(u8) { none, left, center, right };
/// What to put before the address of a link that was written without it.
pub const Prefix = enum(u8) { none, http, mailto };

/// A piece of the document's text; see `slice`.
pub const Span = struct {
    /// With `decoded_bit` set, an offset in `decoded`, else in `content`.
    start: u32 = 0,
    len: u32 = 0,
};
pub const decoded_bit: u32 = 1 << 31;

pub const Node = struct {
    tag: Tag,
    level: u8 = 0,
    flags: packed struct(u8) {
        ordered: bool = false,
        loose: bool = false,
        fenced: bool = false,
        header: bool = false,
        _: u4 = 0,
    } = .{},
    parent: Index = none,
    prev: Index = none,
    next: Index = none,
    first: Index = none,
    last: Index = none,
    text: Span = .{},
    extra: union { span: Span, number: u32, note: struct { number: u32, uses: u32 } } = .{ .span = .{} },
    /// First and last line in the source, from 1. Only of blocks.
    line: u32 = 0,
    end_line: u32 = 0,
};

gpa: Allocator,
nodes: std.ArrayList(Node) = .empty,
content: std.ArrayList(u8) = .empty,
decoded: std.ArrayList(u8) = .empty,

pub fn deinit(d: *Document) void {
    d.nodes.deinit(d.gpa);
    d.content.deinit(d.gpa);
    d.decoded.deinit(d.gpa);
    d.* = undefined;
}

/// Valid until the document is changed.
pub fn slice(d: *const Document, s: Span) []const u8 {
    if (s.start & decoded_bit != 0) return d.decoded.items[s.start & ~decoded_bit ..][0..s.len];
    return d.content.items[s.start..][0..s.len];
}

pub fn at(d: *const Document, i: Index) *Node {
    return &d.nodes.items[i];
}

/// What comes before the destination of a link.
pub fn prefix(d: *const Document, i: Index) []const u8 {
    return switch (@as(Prefix, @enumFromInt(d.at(i).level))) {
        .none => "",
        .http => "http://",
        .mailto => "mailto:",
    };
}

pub fn create(d: *Document, node: Node) !Index {
    if (d.nodes.items.len >= std.math.maxInt(u32)) return error.InputTooLong;
    try d.nodes.append(d.gpa, node);
    return @intCast(d.nodes.items.len - 1);
}

pub fn append(d: *Document, parent: Index, child: Index) void {
    const p = d.at(parent);
    const c = d.at(child);
    c.parent = parent;
    c.next = none;
    c.prev = p.last;
    if (p.last != none) d.at(p.last).next = child else p.first = child;
    p.last = child;
}

pub fn insertAfter(d: *Document, sibling: Index, new: Index) void {
    const s = d.at(sibling);
    const n = d.at(new);
    n.parent = s.parent;
    n.prev = sibling;
    n.next = s.next;
    if (s.next != none) d.at(s.next).prev = new else d.at(s.parent).last = new;
    s.next = new;
}

pub fn unlink(d: *Document, i: Index) void {
    const n = d.at(i);
    if (n.prev != none) d.at(n.prev).next = n.next else d.at(n.parent).first = n.next;
    if (n.next != none) d.at(n.next).prev = n.prev else d.at(n.parent).last = n.prev;
    n.parent = none;
    n.prev = none;
    n.next = none;
}

/// Makes the siblings from `from` to `to` the children of `parent`, which has none.
pub fn move(d: *Document, from: Index, to: Index, parent: Index) void {
    const before = d.at(from).prev;
    const after = d.at(to).next;
    const old = d.at(from).parent;
    if (before != none) d.at(before).next = after else d.at(old).first = after;
    if (after != none) d.at(after).prev = before else d.at(old).last = before;
    d.at(from).prev = none;
    d.at(to).next = none;
    d.at(parent).first = from;
    d.at(parent).last = to;
    var i = from;
    while (i != none) : (i = d.at(i).next) d.at(i).parent = parent;
}

pub const Event = struct { node: Index, enter: bool };

/// Goes through a node and all below it, in order. Every node is entered and left, except
/// that leaves (`Tag.isLeaf`) are only entered.
pub const Walker = struct {
    doc: *const Document,
    root: Index,
    next_event: ?Event,

    pub fn next(w: *Walker) ?Event {
        const e = w.next_event orelse return null;
        const n = w.doc.at(e.node);
        if (e.enter and !n.tag.isLeaf()) {
            w.next_event = if (n.first != none) .{ .node = n.first, .enter = true } else .{ .node = e.node, .enter = false };
        } else w.leave(e.node);
        return e;
    }

    /// After `node` was entered: goes on behind it, without its children and without leaving it.
    pub fn skip(w: *Walker, node: Index) void {
        w.leave(node);
    }

    fn leave(w: *Walker, node: Index) void {
        const n = w.doc.at(node);
        w.next_event = if (node == w.root)
            null
        else if (n.next != none)
            .{ .node = n.next, .enter = true }
        else
            .{ .node = n.parent, .enter = false };
    }
};

pub fn walk(d: *const Document, root: Index) Walker {
    return .{ .doc = d, .root = root, .next_event = .{ .node = root, .enter = true } };
}
