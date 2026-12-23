//! The document tree: nodes in one array, linked by index. Every string and attribute list
//! lives in the arena the document was built with, so a page is freed in one step.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const NodeId = u32;
/// The absent node.
pub const none: NodeId = std.math.maxInt(NodeId);

pub const Ns = enum(u8) { html, svg, math };
pub const AttrNs = enum(u8) { none, xlink, xml, xmlns };
pub const Kind = enum(u8) { document, fragment, doctype, element, text, comment, pi };

pub const Attr = struct {
    name: []const u8,
    value: []const u8,
    ns: AttrNs = .none,
};

/// Element names the parser, the style sheet or the layout treat specially. Anything else is
/// `other`; the name itself is always in `Node.data`.
pub const Tag = enum(u8) {
    other,
    a,
    abbr,
    acronym,
    address,
    applet,
    area,
    article,
    aside,
    audio,
    b,
    base,
    basefont,
    bgsound,
    big,
    blockquote,
    body,
    br,
    button,
    canvas,
    caption,
    center,
    cite,
    code,
    col,
    colgroup,
    dd,
    del,
    details,
    dfn,
    dialog,
    dir,
    div,
    dl,
    dt,
    em,
    embed,
    fieldset,
    figcaption,
    figure,
    font,
    footer,
    form,
    frame,
    frameset,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    head,
    header,
    hgroup,
    hr,
    html,
    i,
    iframe,
    image,
    img,
    input,
    ins,
    kbd,
    keygen,
    label,
    legend,
    li,
    link,
    listing,
    main,
    map,
    mark,
    marquee,
    math,
    menu,
    meta,
    meter,
    nav,
    nobr,
    noembed,
    noframes,
    noscript,
    object,
    ol,
    optgroup,
    option,
    output,
    p,
    param,
    picture,
    plaintext,
    pre,
    progress,
    q,
    rb,
    rp,
    rt,
    rtc,
    ruby,
    s,
    samp,
    script,
    search,
    section,
    select,
    small,
    source,
    span,
    strike,
    strong,
    style,
    sub,
    summary,
    sup,
    svg,
    table,
    tbody,
    td,
    template,
    textarea,
    tfoot,
    th,
    thead,
    title,
    tr,
    track,
    tt,
    u,
    ul,
    @"var",
    video,
    wbr,
    xmp,
    // MathML and SVG names the tree builder checks.
    mi,
    mo,
    mn,
    ms,
    mtext,
    mglyph,
    malignmark,
    @"annotation-xml",
    foreignObject,
    desc,

    const by_name = blk: {
        @setEvalBranchQuota(20000);
        const names = std.enums.values(Tag);
        var kvs: [names.len - 1]struct { []const u8, Tag } = undefined;
        for (names[1..], 0..) |t, k| kvs[k] = .{ @tagName(t), t };
        const final = kvs;
        break :blk std.StaticStringMap(Tag).initComptime(final);
    };

    pub fn of(name: []const u8) Tag {
        return by_name.get(name) orelse .other;
    }
};

pub const Node = struct {
    kind: Kind,
    ns: Ns = .html,
    tag: Tag = .other,
    parent: NodeId = none,
    prev: NodeId = none,
    next: NodeId = none,
    first: NodeId = none,
    last: NodeId = none,
    /// A template's contents, a `fragment` node outside the tree.
    content: NodeId = none,
    /// Allocated bytes behind `data` for a text node, which grows as the parser appends.
    cap: u32 = 0,
    /// Element name, text, comment, doctype name or processing-instruction target.
    data: []const u8 = "",
    /// Doctype public identifier; processing-instruction data.
    extra: []const u8 = "",
    /// Doctype system identifier.
    extra2: []const u8 = "",
    attrs: []Attr = &.{},
    /// Byte offset of the start tag in the source; `no_pos` for elements the parser made up.
    pos: u32 = no_pos,
};

pub const no_pos: u32 = std.math.maxInt(u32);

/// A mistake in the markup that the parser repaired.
pub const Problem = struct {
    pub const What = enum { no_doctype, repeated_attribute, stray_end_tag, unclosed, misnested, nested_link, nested_form, text_in_table, end_p_without_p };
    kind: What,
    /// Element or attribute name.
    name: []const u8 = "",
    /// The other element involved, for `misnested`.
    other: []const u8 = "",
    pos: u32 = 0,
};

pub const Quirks = enum { no, limited, quirks };

pub const Error = error{ OutOfMemory, TooManyNodes };

pub const Document = struct {
    arena: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    quirks: Quirks = .no,
    max_nodes: u32 = 1_000_000,
    /// The first of the mistakes found, at most `max_problems`.
    problems: std.ArrayList(Problem) = .empty,

    pub const max_problems = 200;

    pub fn problem(d: *Document, x: Problem) Error!void {
        if (d.problems.items.len < max_problems) try d.problems.append(d.arena, x);
    }

    /// Node 0 is the document itself.
    pub const root: NodeId = 0;

    pub fn init(arena: Allocator) Error!Document {
        var d: Document = .{ .arena = arena };
        _ = try d.create(.{ .kind = .document });
        return d;
    }

    pub fn create(d: *Document, n: Node) Error!NodeId {
        if (d.nodes.items.len >= d.max_nodes) return error.TooManyNodes;
        const id: NodeId = @intCast(d.nodes.items.len);
        try d.nodes.append(d.arena, n);
        return id;
    }

    pub fn get(d: *const Document, id: NodeId) *Node {
        return &d.nodes.items[id];
    }

    pub fn createText(d: *Document, bytes: []const u8) Error!NodeId {
        const id = try d.create(.{ .kind = .text });
        try d.appendData(id, bytes);
        return id;
    }

    /// Append to a text node; its buffer doubles, so many small appends stay linear.
    pub fn appendData(d: *Document, id: NodeId, bytes: []const u8) Error!void {
        const n = d.get(id);
        const need = n.data.len + bytes.len;
        if (need > std.math.maxInt(u32)) return error.OutOfMemory;
        if (need > n.cap) {
            const cap = @max(need, @min(@as(usize, n.cap) * 2, std.math.maxInt(u32)));
            const buf = try d.arena.alloc(u8, cap);
            @memcpy(buf[0..n.data.len], n.data);
            n.data = buf[0..n.data.len];
            n.cap = @intCast(cap);
        }
        const buf = @constCast(n.data.ptr)[0..need];
        @memcpy(buf[n.data.len..], bytes);
        n.data = buf;
    }

    pub fn detach(d: *Document, id: NodeId) void {
        const n = d.get(id);
        if (n.parent == none) return;
        const p = d.get(n.parent);
        if (n.prev != none) d.get(n.prev).next = n.next else p.first = n.next;
        if (n.next != none) d.get(n.next).prev = n.prev else p.last = n.prev;
        n.parent = none;
        n.prev = none;
        n.next = none;
    }

    /// Insert `id` under `parent` before `before` (`none`: at the end), detaching it first.
    pub fn insert(d: *Document, parent: NodeId, id: NodeId, before: NodeId) void {
        d.detach(id);
        const n = d.get(id);
        const p = d.get(parent);
        n.parent = parent;
        n.next = before;
        if (before == none) {
            n.prev = p.last;
            p.last = id;
        } else {
            n.prev = d.get(before).prev;
            d.get(before).prev = id;
        }
        if (n.prev != none) d.get(n.prev).next = id else p.first = id;
    }

    pub fn append(d: *Document, parent: NodeId, id: NodeId) void {
        d.insert(parent, id, none);
    }

    pub fn moveChildren(d: *Document, from: NodeId, to: NodeId) void {
        while (d.get(from).first != none) d.append(to, d.get(from).first);
    }

    pub fn attr(d: *const Document, id: NodeId, name: []const u8) ?[]const u8 {
        for (d.get(id).attrs) |a| if (a.ns == .none and std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    pub fn isHtml(d: *const Document, id: NodeId, tag: Tag) bool {
        const n = d.get(id);
        return n.kind == .element and n.ns == .html and n.tag == tag;
    }

    /// The next node after `id` in tree order inside `top`, or `none`.
    pub fn nextInTree(d: *const Document, id: NodeId, top: NodeId) NodeId {
        if (d.get(id).first != none) return d.get(id).first;
        return d.nextSkippingChildren(id, top);
    }

    pub fn nextSkippingChildren(d: *const Document, id: NodeId, top: NodeId) NodeId {
        var n = id;
        while (n != top and n != none) {
            if (d.get(n).next != none) return d.get(n).next;
            n = d.get(n).parent;
        }
        return none;
    }

    /// The first HTML element `tag` in tree order.
    pub fn find(d: *const Document, tag: Tag) NodeId {
        var n = d.nextInTree(root, root);
        while (n != none) : (n = d.nextInTree(n, root)) if (d.isHtml(n, tag)) return n;
        return none;
    }

    /// The text of a subtree, joined.
    pub fn textContent(d: *const Document, id: NodeId, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        if (d.get(id).kind == .text) try out.appendSlice(gpa, d.get(id).data);
        var n = d.nextInTree(id, id);
        while (n != none) : (n = d.nextInTree(n, id)) {
            if (d.get(n).kind == .text) try out.appendSlice(gpa, d.get(n).data);
        }
        return out.toOwnedSlice(gpa);
    }
};

const testing = std.testing;

test "insert, move and detach keep both directions of the links" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    const a = try d.create(.{ .kind = .element, .data = "a" });
    const b = try d.create(.{ .kind = .element, .data = "b" });
    const t = try d.createText("x");
    d.append(Document.root, b);
    d.insert(Document.root, a, b);
    d.append(a, t);
    try testing.expectEqual(a, d.get(b).prev);
    try testing.expectEqual(b, d.nextInTree(t, Document.root));
    try testing.expectEqual(none, d.nextInTree(b, Document.root));
    d.moveChildren(a, b);
    try testing.expectEqual(none, d.get(a).first);
    try testing.expectEqual(b, d.get(t).parent);
    d.detach(a);
    try testing.expectEqual(b, d.get(Document.root).first);
    try testing.expectEqual(none, d.get(b).prev);
}

test "text appended in many pieces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    const t = try d.createText("");
    for (0..1000) |_| try d.appendData(t, "ab");
    try testing.expectEqual(@as(usize, 2000), d.get(t).data.len);
    try testing.expect(std.mem.startsWith(u8, d.get(t).data, "abab"));
}
