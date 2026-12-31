//! The document tree: nodes in one array, linked by index. What the parser writes lives in the
//! arena the document was built with, so a page is freed in one step. What scripts write is
//! allocated from `Document.heap` and marked `owned`; it is freed when it is replaced or with
//! its node, and the number of a freed node is used again.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const NodeId = u32;
/// The absent node.
pub const none: NodeId = std.math.maxInt(NodeId);

/// `other`: only scripts make these; `extra` is the address of the namespace, empty for none.
pub const Ns = enum(u8) { html, svg, math, other };
/// From `_` on, places in `Document.spaces`: only scripts make those.
pub const AttrNs = enum(u8) {
    none,
    xlink,
    xml,
    xmlns,
    _,

    const first_free = 4;
};
/// A namespace of attributes and the prefix they are written with.
pub const Space = struct { uri: []const u8, prefix: []const u8 };
pub const Kind = enum(u8) { document, fragment, doctype, element, text, comment, pi, free };

pub const Attr = struct {
    name: []const u8,
    value: []const u8,
    ns: AttrNs = .none,
    owned: packed struct { name: bool = false, value: bool = false } = .{},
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
    slot,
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
    /// A template's contents, a `fragment` node outside the tree. Of a document: the one the contents
    /// of its templates belong to, once a script has asked; that one is its own.
    content: NodeId = none,
    /// Allocated bytes behind `data` for a text node, which grows as the parser appends.
    cap: u32 = 0,
    /// Element name, text, comment, doctype name or processing-instruction target.
    data: []const u8 = "",
    /// Doctype public identifier; processing-instruction data; an element's namespace if `other`.
    extra: []const u8 = "",
    /// Doctype system identifier; an element's prefix.
    extra2: []const u8 = "",
    attrs: []Attr = &.{},
    /// Byte offset of the start tag in the source; `no_pos` for elements the parser made up.
    pos: u32 = no_pos,
    /// The template whose contents this fragment is, or the element whose shadow tree it tops.
    host: NodeId = none,
    /// Of the top of a tree outside any document: the document it belongs to.
    owner: NodeId = 0,
    /// How many nodes have had this number before.
    gen: u32 = 0,
    /// The collection that last found the node alive, and its list of what is left to look at.
    mark: u32 = 0,
    gray: NodeId = none,
    script: ScriptState = .{},
    owned: packed struct { data: bool = false, extra: bool = false, extra2: bool = false, attrs: bool = false } = .{},
};

/// Of `script` elements, and `link`s that load a sheet.
pub const ScriptState = packed struct {
    /// It has run or been loaded, or never will be.
    started: bool = false,
    /// A script set `async`, so it waits for those before it.
    in_order: bool = false,
};

const reserved = std.StaticStringMap(void).initComptime(.{
    .{"annotation-xml"}, .{"color-profile"}, .{"font-face"}, .{"font-face-src"}, .{"font-face-uri"}, .{"font-face-format"}, .{"font-face-name"}, .{"missing-glyph"},
});

pub fn isCustomName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0]) or std.mem.indexOfScalar(u8, s, '-') == null or reserved.has(s)) return false;
    for (s) |c| if (c <= ' ' or std.ascii.isUpper(c) or c == '/' or c == '>') return false;
    return true;
}

/// The tree behind an element (DOM §4.8), kept by that element.
pub const Shadow = struct {
    /// A `fragment` whose `host` is the element.
    root: NodeId,
    /// Not to be had through `Element.shadowRoot`.
    closed: bool = false,
    /// Slots show what `assign()` gave them, whatever they are named.
    manual: bool = false,
    delegates_focus: bool = false,
    clonable: bool = false,
    serializable: bool = false,
    /// From a `template` in the page's text, and no script has taken it over yet.
    declared: bool = false,
    /// `ElementInternals.shadowRoot` gives it.
    internal: bool = false,
};

/// A node remembered from one event to the next, when it may be gone and its number reused.
pub const Ref = struct {
    id: NodeId = none,
    gen: u32 = 0,
};

/// What a form control holds apart from its attributes.
pub const Control = struct {
    /// What was typed or set; null while the attribute counts. Owned by `Document.heap`.
    value: ?[]const u8 = null,
    checked: ?bool = null,
    /// `checked` was set by the user or a script, so the attribute counts no more.
    dirty: bool = false,
    /// It was a password's or a like field once. A page that shows what is typed turns its type.
    secret: bool = false,
    indeterminate: bool = false,
    /// A dialog opened with `showModal`.
    modal: bool = false,
    /// The selected part of the text, in UTF-16 units; null for the end.
    selection: ?[2]u32 = null,
    /// Which end of the selection moves.
    direction: Direction = .none,
    /// The user typed the value: only then can it be too long or too short.
    typed: bool = false,
    /// What `setCustomValidity` said. Owned by `Document.heap`.
    complaint: ?[]const u8 = null,
};

pub const Direction = enum { none, forward, backward };

/// States of elements that style rules ask for and the tree does not hold.
pub const State = enum { valid, invalid, @"in-range", @"out-of-range", @"read-only", @"read-write", @"placeholder-shown", modal, defined, target };

pub const Asks = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, id: NodeId, s: State) bool,
    /// `:state(name)` of a custom element.
    named: *const fn (ctx: *anyopaque, id: NodeId, name: []const u8) bool,
    /// Called with true before many questions that come outside of a script, and with false after.
    around: *const fn (ctx: *anyopaque, on: bool) void,
};

/// Of a custom element that is a form control: what it was last told.
pub const Associated = struct {
    form: Ref = .{},
    disabled: bool = false,
    /// Its constructor is through: forms and fieldsets count it.
    ready: bool = false,
};

pub const xlink_uri = "http://www.w3.org/1999/xlink";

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
    spare: if (builtin.is_test) []Node else void = if (builtin.is_test) &.{} else {},
    /// The first of the mistakes found, at most `max_problems`.
    problems: std.ArrayList(Problem) = .empty,
    /// Where scripts' text and attributes live; null for a document without scripts.
    heap: ?Allocator = null,
    /// Freed numbers, linked through `Node.next`.
    free: NodeId = none,
    alive: u32 = 0,
    /// Names scripts have used, kept once each in the arena.
    names: std.StringHashMapUnmanaged(void) = .empty,
    spaces: std.ArrayList(Space) = .empty,
    /// State of form controls that is not in the tree. Allocated from `heap`.
    controls: std.AutoHashMapUnmanaged(NodeId, Control) = .empty,
    /// The form of a control that the parser put outside of it, as in a table. Allocated from `heap`.
    owners: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,
    /// Custom elements that are form controls.
    associated: std.AutoHashMapUnmanaged(NodeId, Associated) = .empty,
    /// By the element they belong to. Allocated from `heap`.
    shadows: std.AutoHashMapUnmanaged(NodeId, Shadow) = .empty,
    /// What `assign()` put in each slot. Allocated from `heap`.
    handed: std.AutoHashMapUnmanaged(NodeId, []Ref) = .empty,
    /// A `base` element was made at some time, so the tree must be asked for one.
    has_base: bool = false,
    /// Whether any element has ever had `autofocus`.
    has_autofocus: bool = false,
    asks: ?Asks = null,
    /// Counts the nodes that are gone past, for whoever limits the work of scripts.
    steps: ?*u64 = null,
    focus: Ref = .{},
    /// Whether the focus is to be shown (`:focus-visible`): it came by the keyboard, or to a field.
    focus_visible: bool = false,
    hover: Ref = .{},
    active: Ref = .{},
    /// The control of a label that is being pressed.
    active_too: Ref = .{},

    pub const max_problems = 200;

    pub inline fn walked(d: *const Document) void {
        if (d.steps) |n| n.* +%= 1;
    }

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
        if (d.alive >= d.max_nodes) return error.TooManyNodes;
        if (n.tag == .base and n.kind == .element) d.has_base = true;
        if (!d.has_autofocus) for (n.attrs) |x| if (x.ns == .none and std.mem.eql(u8, x.name, "autofocus")) {
            d.has_autofocus = true;
        };
        d.alive += 1;
        if (builtin.is_test) try d.move();
        if (d.free != none) {
            const id = d.free;
            const slot = d.get(id);
            const gen = slot.gen;
            d.free = slot.next;
            slot.* = n;
            slot.gen = gen;
            return id;
        }
        const id: NodeId = @intCast(d.nodes.items.len);
        try d.nodes.append(d.arena, n);
        return id;
    }

    /// In tests every new node moves the others, as growth may at any time, so that a pointer kept
    /// from before shows at once: what it reads is no node, and what it writes is found here.
    fn move(d: *Document) Error!void {
        const old = d.nodes.allocatedSlice();
        if (old.len == 0 or old.len > 1024) return;
        d.checkSpare();
        const to = if (d.spare.len >= old.len) d.spare else try d.arena.alloc(Node, old.len);
        @memcpy(to[0..d.nodes.items.len], d.nodes.items);
        @memset(std.mem.sliceAsBytes(old), 0xAA);
        d.nodes.items = to[0..d.nodes.items.len];
        d.nodes.capacity = to.len;
        d.spare = old;
    }

    fn checkSpare(d: *const Document) void {
        if (!std.mem.allEqual(u8, std.mem.sliceAsBytes(d.spare), 0xAA)) @panic("a node was written through a pointer from before another was made");
    }

    // ---- what scripts change --------------------------------------------------------------------

    pub fn ref(d: *const Document, id: NodeId) Ref {
        return if (id == none) .{} else .{ .id = id, .gen = d.get(id).gen };
    }

    /// The node `r` was made for, or `none` when it is gone.
    pub fn deref(d: *const Document, r: Ref) NodeId {
        return if (r.id != none and d.get(r.id).gen == r.gen) r.id else none;
    }

    /// Longest name, and most names, kept for good.
    const max_kept_name = 64;
    const max_kept_names = 4096;

    /// `name` in the arena, or null when it has to be allocated like any other text.
    fn keptName(d: *Document, name: []const u8) Error!?[]const u8 {
        if (d.names.getKey(name)) |k| return k;
        if (name.len > max_kept_name or d.names.count() >= max_kept_names) return null;
        try d.names.ensureUnusedCapacity(d.arena, 1);
        const k = try d.arena.dupe(u8, name);
        d.names.putAssumeCapacity(k, {});
        return k;
    }

    pub fn createElement(d: *Document, ns: Ns, name: []const u8) Error!NodeId {
        const tag = Tag.of(name);
        const kept: ?[]const u8 = if (tag != .other) @tagName(tag) else try d.keptName(name);
        const data = kept orelse try d.heap.?.dupe(u8, name);
        errdefer if (kept == null) d.heap.?.free(data);
        var n: Node = .{ .kind = .element, .ns = ns, .tag = tag, .data = data, .owned = .{ .data = kept == null } };
        if (ns == .html and tag == .template) n.content = try d.create(.{ .kind = .fragment });
        const id = d.create(n) catch |e| {
            if (n.content != none) d.destroy(n.content);
            return e;
        };
        if (n.content != none) d.get(n.content).host = id;
        return id;
    }

    /// A text, comment or other node without children whose text is `bytes`.
    pub fn createData(d: *Document, kind: Kind, bytes: []const u8) Error!NodeId {
        const id = try d.create(.{ .kind = kind });
        errdefer d.destroy(id);
        try d.setData(id, bytes);
        return id;
    }

    pub fn setData(d: *Document, id: NodeId, bytes: []const u8) Error!void {
        const h = d.heap.?;
        const new: []const u8 = if (bytes.len == 0) "" else try h.dupe(u8, bytes);
        const n = d.get(id);
        if (n.owned.data) h.free(n.data.ptr[0..@max(n.cap, n.data.len)]);
        n.data = new;
        n.cap = 0;
        n.owned.data = bytes.len != 0;
    }

    pub fn setExtra(d: *Document, id: NodeId, bytes: []const u8) Error!void {
        const h = d.heap.?;
        const new = try h.dupe(u8, bytes);
        const n = d.get(id);
        if (n.owned.extra) h.free(n.extra);
        n.extra = new;
        n.owned.extra = true;
    }

    pub fn setExtra2(d: *Document, id: NodeId, bytes: []const u8) Error!void {
        const h = d.heap.?;
        const new = try h.dupe(u8, bytes);
        const n = d.get(id);
        if (n.owned.extra2) h.free(n.extra2);
        n.extra2 = new;
        n.owned.extra2 = true;
    }

    /// The mark of attributes in namespace `uri` written with `prefix`, or null when there are too
    /// many already.
    pub fn space(d: *Document, uri: []const u8, prefix: []const u8) Error!?AttrNs {
        for (d.spaces.items, AttrNs.first_free..) |s, i| if (std.mem.eql(u8, s.uri, uri) and std.mem.eql(u8, s.prefix, prefix)) return @enumFromInt(i);
        if (d.spaces.items.len >= 250 or uri.len + prefix.len > 1000) return null;
        const own: Space = .{ .uri = try d.arena.dupe(u8, uri), .prefix = try d.arena.dupe(u8, prefix) };
        try d.spaces.append(d.arena, own);
        return @enumFromInt(d.spaces.items.len - 1 + AttrNs.first_free);
    }

    pub fn attrUri(d: *const Document, ns: AttrNs) []const u8 {
        return switch (ns) {
            .none => "",
            .xlink => xlink_uri,
            .xml => "http://www.w3.org/XML/1998/namespace",
            .xmlns => "http://www.w3.org/2000/xmlns/",
            _ => d.spaces.items[@intFromEnum(ns) - AttrNs.first_free].uri,
        };
    }

    /// Without the colon.
    pub fn attrPrefix(d: *const Document, ns: AttrNs, name: []const u8) []const u8 {
        return switch (ns) {
            .none => "",
            .xlink => "xlink",
            .xml => "xml",
            .xmlns => if (std.mem.eql(u8, name, "xmlns")) "" else "xmlns",
            _ => d.spaces.items[@intFromEnum(ns) - AttrNs.first_free].prefix,
        };
    }

    /// Whether `name` is what `a` is called with its prefix.
    pub fn isCalled(d: *const Document, a: *const Attr, name: []const u8) bool {
        const p = d.attrPrefix(a.ns, a.name);
        if (p.len == 0) return std.mem.eql(u8, name, a.name);
        return name.len == p.len + 1 + a.name.len and name[p.len] == ':' and std.mem.startsWith(u8, name, p) and std.mem.eql(u8, name[p.len + 1 ..], a.name);
    }

    /// The attributes of a node to write to. A list from the parser is in the arena, where several
    /// nodes may have the same one, so it is never written: a node's first change gives it its own.
    fn ownAttrs(d: *Document, id: NodeId) Error![]Attr {
        const n = d.get(id);
        if (!n.owned.attrs) {
            n.attrs = try d.heap.?.dupe(Attr, n.attrs);
            n.owned.attrs = true;
        }
        return @constCast(n.attrs);
    }

    /// Whether a field holds what is only for the user and the page's server.
    pub fn isSecret(d: *const Document, id: NodeId) bool {
        if (!d.isHtml(id, .input) and !d.isHtml(id, .textarea)) return false;
        if (d.controls.get(id)) |c| if (c.secret) return true;
        const kind = d.attr(id, "type") orelse "";
        return std.ascii.eqlIgnoreCase(kind, "hidden") or d.asksSecret(id);
    }

    fn asksSecret(d: *const Document, id: NodeId) bool {
        if (std.ascii.eqlIgnoreCase(d.attr(id, "type") orelse "", "password")) return true;
        var it = std.mem.tokenizeAny(u8, d.attr(id, "autocomplete") orelse "", " \t\n\r\x0c");
        while (it.next()) |t| for ([_][]const u8{ "current-password", "new-password", "one-time-code", "cc-number", "cc-csc" }) |x| {
            if (std.ascii.eqlIgnoreCase(t, x)) return true;
        };
        return false;
    }

    /// An attribute that says what a field is for changes: what was secret stays so.
    fn keepSecret(d: *Document, id: NodeId, ns: AttrNs, name: []const u8) Error!void {
        if (ns != .none or !std.mem.eql(u8, name, "type") and !std.mem.eql(u8, name, "autocomplete")) return;
        if ((d.isHtml(id, .input) or d.isHtml(id, .textarea)) and d.asksSecret(id)) (try d.control(id)).secret = true;
    }

    pub fn setAttr(d: *Document, id: NodeId, ns: AttrNs, name: []const u8, value: []const u8) Error!void {
        const h = d.heap.?;
        try d.keepSecret(id, ns, name);
        if (ns == .none and std.mem.eql(u8, name, "autofocus")) d.has_autofocus = true;
        const v = try h.dupe(u8, value);
        errdefer h.free(v);
        const n = d.get(id);
        for (n.attrs, 0..) |x, i| if (x.ns == ns and std.mem.eql(u8, x.name, name)) {
            const a = &(try d.ownAttrs(id))[i];
            if (a.owned.value) h.free(a.value);
            a.value = v;
            a.owned.value = true;
            return;
        };
        const kept = try d.keptName(name);
        const key = kept orelse try h.dupe(u8, name);
        errdefer if (kept == null) h.free(key);
        const list = try h.alloc(Attr, n.attrs.len + 1);
        @memcpy(list[0..n.attrs.len], n.attrs);
        list[n.attrs.len] = .{ .name = key, .value = v, .ns = ns, .owned = .{ .name = kept == null, .value = true } };
        if (n.owned.attrs) h.free(n.attrs);
        n.attrs = list;
        n.owned.attrs = true;
    }

    /// Give an attribute another prefix, which `AttrNs` holds.
    pub fn renameAttr(d: *Document, id: NodeId, name: []const u8, old: AttrNs, new: AttrNs) Error!void {
        const n = d.get(id);
        const at = for (n.attrs, 0..) |a, i| {
            if (a.ns == old and std.mem.eql(u8, a.name, name)) break i;
        } else return;
        (try d.ownAttrs(id))[at].ns = new;
    }

    /// Whether there was such an attribute.
    pub fn removeAttr(d: *Document, id: NodeId, ns: AttrNs, name: []const u8) Error!bool {
        const h = d.heap.?;
        const n = d.get(id);
        const at = for (n.attrs, 0..) |a, i| {
            if (a.ns == ns and std.mem.eql(u8, a.name, name)) break i;
        } else return false;
        try d.keepSecret(id, ns, name);
        const list = try h.alloc(Attr, n.attrs.len - 1);
        @memcpy(list[0..at], n.attrs[0..at]);
        @memcpy(list[at..], n.attrs[at + 1 ..]);
        d.freeAttr(n.attrs[at]);
        if (n.owned.attrs) h.free(n.attrs);
        n.attrs = list;
        n.owned.attrs = true;
        return true;
    }

    fn freeAttr(d: *Document, a: Attr) void {
        if (a.owned.name) d.heap.?.free(a.name);
        if (a.owned.value) d.heap.?.free(a.value);
    }

    /// Copy one node of `from`, without children or contents, into this document.
    pub fn copyNode(d: *Document, from: *const Document, src: NodeId) Error!NodeId {
        const h = d.heap.?;
        const s = from.get(src).*;
        if (from.has_autofocus) d.has_autofocus = true;
        const id = if (s.kind == .element) try d.createElement(s.ns, s.data) else try d.createData(s.kind, s.data);
        if (s.tag == .script) d.get(id).script.started = s.script.started;
        errdefer d.destroy(id);
        if (s.extra.len > 0) try d.setExtra(id, s.extra);
        if (s.extra2.len > 0) try d.setExtra2(id, s.extra2);
        if (s.attrs.len == 0) return id;
        const list = try h.alloc(Attr, s.attrs.len);
        var n: usize = 0;
        errdefer {
            for (list[0..n]) |a| d.freeAttr(a);
            h.free(list);
        }
        for (s.attrs) |a| {
            const v = try h.dupe(u8, a.value);
            errdefer h.free(v);
            const kept = try d.keptName(a.name);
            list[n] = .{ .name = kept orelse try h.dupe(u8, a.name), .value = v, .ns = a.ns, .owned = .{ .name = kept == null, .value = true } };
            n += 1;
        }
        d.get(id).attrs = list;
        d.get(id).owned.attrs = true;
        return id;
    }

    /// Give a node's number back. It must be out of the tree, or go with all of it.
    pub fn destroy(d: *Document, id: NodeId) void {
        const n = d.get(id);
        if (d.heap) |h| {
            if (n.owned.data) h.free(n.data.ptr[0..@max(n.cap, n.data.len)]);
            if (n.owned.extra) h.free(n.extra);
            if (n.owned.extra2) h.free(n.extra2);
            for (n.attrs) |a| d.freeAttr(a);
            if (n.owned.attrs) h.free(n.attrs);
            if (d.controls.fetchRemove(id)) |c| {
                if (c.value.value) |v| h.free(v);
                if (c.value.complaint) |v| h.free(v);
            }
            if (d.shadows.count() > 0) _ = d.shadows.remove(id);
            if (d.associated.count() > 0) _ = d.associated.remove(id);
            if (d.handed.fetchRemove(id)) |x| h.free(x.value);
            if (d.owners.count() > 0) {
                _ = d.owners.remove(id);
                if (n.tag == .form) {
                    var it = d.owners.iterator();
                    while (it.next()) |e| if (e.value_ptr.* == id) d.owners.removeByPtr(e.key_ptr);
                }
            }
        }
        n.* = .{ .kind = .free, .next = d.free, .gen = n.gen +% 1 };
        d.free = id;
        d.alive -= 1;
    }

    /// Free everything that came from `heap`, which is about to go. The tree is not usable after.
    pub fn releaseHeap(d: *Document) void {
        const h = d.heap orelse return;
        if (builtin.is_test) d.checkSpare();
        for (d.nodes.items, 0..) |*n, i| if (n.kind != .free) d.destroy(@intCast(i));
        d.controls.deinit(h);
        d.controls = .empty;
        d.associated.deinit(h);
        d.associated = .empty;
        d.owners.deinit(h);
        d.owners = .empty;
        d.shadows.deinit(h);
        d.shadows = .empty;
        d.handed.deinit(h);
        d.handed = .empty;
        d.heap = null;
    }

    pub fn control(d: *Document, id: NodeId) Error!*Control {
        const g = try d.controls.getOrPut(d.heap.?, id);
        if (!g.found_existing) g.value_ptr.* = .{};
        return g.value_ptr;
    }

    pub fn setControlValue(d: *Document, id: NodeId, value: ?[]const u8) Error!void {
        const h = d.heap.?;
        const new = if (value) |v| try h.dupe(u8, v) else null;
        errdefer if (new) |v| h.free(v);
        const c = try d.control(id);
        if (c.value) |v| h.free(v);
        c.value = new;
    }

    /// What was typed into or set on a control; null while its attribute or contents count.
    pub fn liveValue(d: *const Document, id: NodeId) ?[]const u8 {
        return if (d.controls.get(id)) |c| c.value else null;
    }

    /// Whether a checkbox or radio button is on, or an option chosen by itself.
    pub fn isChecked(d: *const Document, id: NodeId) bool {
        if (d.controls.get(id)) |c| if (c.checked) |x| return x;
        return d.attr(id, if (d.get(id).tag == .option) "selected" else "checked") != null;
    }

    /// A checkbox or radio button.
    pub fn isToggle(d: *const Document, id: NodeId) bool {
        const kind = if (d.isHtml(id, .input)) d.attr(id, "type") orelse return false else return false;
        return std.ascii.eqlIgnoreCase(kind, "checkbox") or std.ascii.eqlIgnoreCase(kind, "radio");
    }

    /// Whether a form control is off, by itself or by the `fieldset` it is in.
    /// What the page says of its language in a `meta`: the last one with a single language in it.
    pub fn pageLanguage(d: *const Document) ?[]const u8 {
        var found: ?[]const u8 = null;
        var x = d.nextInTree(root, root);
        // In the head, which is short; this is asked for every element that a `:lang` rule may fit.
        while (x != none and !d.isHtml(x, .body)) : (x = d.nextInTree(x, root)) {
            if (!d.isHtml(x, .meta) or !std.ascii.eqlIgnoreCase(d.attr(x, "http-equiv") orelse continue, "content-language")) continue;
            const v = d.attr(x, "content") orelse continue;
            if (std.mem.indexOfScalar(u8, v, ',') != null) continue;
            var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0c");
            found = it.next() orelse continue;
        }
        return found;
    }

    pub fn isAssociated(d: *const Document, id: NodeId) bool {
        return d.associated.count() > 0 and d.associated.contains(id);
    }

    pub fn isDisabled(d: *const Document, id: NodeId) bool {
        const n = d.get(id);
        if (n.kind != .element or n.ns != .html) return false;
        switch (n.tag) {
            .button, .input, .select, .textarea, .optgroup, .option, .fieldset => {},
            else => if (!d.isAssociated(id)) return false,
        }
        if (d.attr(id, "disabled") != null) return true;
        if (n.tag == .option) {
            var up = n.parent;
            while (up != none) : ({ d.walked(); up = d.get(up).parent; }) if (d.get(up).ns == .html) switch (d.get(up).tag) {
                .optgroup => return d.attr(up, "disabled") != null,
                // An option inside of these belongs to no group.
                .select, .option, .hr => return false,
                else => if (std.mem.eql(u8, d.get(up).data, "datalist")) return false,
            };
            return false;
        }
        var below = id;
        var at = n.parent;
        while (at != none) : (at = d.get(at).parent) {
            d.walked();
            if (d.isHtml(at, .fieldset) and d.attr(at, "disabled") != null) {
                // What is in the first legend stays usable.
                var legend = d.get(at).first;
                while (legend != none and !d.isHtml(legend, .legend)) : (d.walked()) legend = d.get(legend).next;
                if (legend == none or legend != below) return true;
            }
            below = at;
        }
        return false;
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
            // Text a script has written goes on in the scripts' heap.
            const a = if (n.owned.data) d.heap.? else d.arena;
            const buf = try a.alloc(u8, cap);
            @memcpy(buf[0..n.data.len], n.data);
            if (n.owned.data) a.free(n.data.ptr[0..@max(n.cap, n.data.len)]);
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

    /// Whether `id` is `top` or inside it.
    pub fn contains(d: *const Document, top: NodeId, id: NodeId) bool {
        var n = id;
        while (n != none) : (n = d.get(n).parent) {
            if (n == top) return true;
            d.walked();
        }
        return false;
    }

    pub fn moveChildren(d: *Document, from: NodeId, to: NodeId) void {
        while (d.get(from).first != none) d.append(to, d.get(from).first);
    }

    pub fn attr(d: *const Document, id: NodeId, name: []const u8) ?[]const u8 {
        for (d.get(id).attrs) |a| if (a.ns == .none and std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    // ---- shadow trees -----------------------------------------------------------------------------

    /// The element whose shadow tree `id` tops; `none` for every other node.
    pub fn hostOf(d: *const Document, id: NodeId) NodeId {
        if (id == none) return none;
        const n = d.get(id);
        return if (n.kind == .fragment and n.host != none and d.get(n.host).content != id) n.host else none;
    }

    /// Whether `id` is an element that can have a shadow tree (DOM §4.9, "attach a shadow root").
    pub fn mayHaveShadow(d: *const Document, id: NodeId) bool {
        const n = d.get(id);
        if (n.kind != .element or n.ns != .html) return false;
        return switch (n.tag) {
            .article, .aside, .blockquote, .body, .div, .footer, .h1, .h2, .h3, .h4, .h5, .h6, .header, .main, .nav, .p, .section, .span => true,
            .other => isCustomName(n.data),
            else => false,
        };
    }

    /// Give `host`, which has none, an empty shadow tree.
    pub fn addShadow(d: *Document, host: NodeId, s: Shadow) Error!NodeId {
        const a = d.heap orelse d.arena;
        try d.shadows.ensureUnusedCapacity(a, 1);
        var own = s;
        own.root = try d.create(.{ .kind = .fragment, .host = host });
        d.shadows.putAssumeCapacity(host, own);
        return own.root;
    }

    /// The top of the shadow tree of `id`; `none` without one.
    pub fn shadowOf(d: *const Document, id: NodeId) NodeId {
        if (d.shadows.count() == 0) return none;
        return if (d.shadows.get(id)) |s| s.root else none;
    }

    /// The top of the tree `id` is in, which for a shadow tree is its root.
    pub fn topOf(d: *const Document, id: NodeId) NodeId {
        var at = id;
        while (d.get(at).parent != none) : (d.walked()) at = d.get(at).parent;
        return at;
    }

    /// The same, going on from a shadow tree to the one its element is in.
    pub fn outermost(d: *const Document, id: NodeId) NodeId {
        var at = d.topOf(id);
        while (true) {
            const h = d.hostOf(at);
            if (h == none) return at;
            d.walked();
            at = d.topOf(h);
        }
    }

    /// The parent, or the element a shadow tree belongs to.
    pub fn parentOrHost(d: *const Document, id: NodeId) NodeId {
        const p = d.get(id).parent;
        return if (p != none) p else d.hostOf(id);
    }

    /// The next node in shadow-including tree order: the shadow tree of an element comes between
    /// the element and its children. The tops of shadow trees are visited too.
    pub fn nextInAll(d: *const Document, id: NodeId, top: NodeId) NodeId {
        d.walked();
        const s = d.shadowOf(id);
        if (s != none) return s;
        if (d.get(id).first != none) return d.get(id).first;
        var n = id;
        while (n != top and n != none) {
            if (d.get(n).next != none) return d.get(n).next;
            const p = d.get(n).parent;
            d.walked();
            if (p != none) {
                n = p;
                continue;
            }
            n = d.hostOf(n);
            if (n != none and d.get(n).first != none) return d.get(n).first;
        }
        return none;
    }

    /// Whether the node is in the page, not in a piece a script holds.
    pub fn isConnected(d: *const Document, id: NodeId) bool {
        return d.outermost(id) == root;
    }

    /// The same for any document, such as one a script made.
    pub fn isInDocument(d: *const Document, id: NodeId) bool {
        return d.get(d.outermost(id)).kind == .document;
    }

    /// False for `none`, as callers ask about parents and siblings that may not be there.
    pub fn isHtml(d: *const Document, id: NodeId, tag: Tag) bool {
        if (id == none) return false;
        const n = d.get(id);
        return n.kind == .element and n.ns == .html and n.tag == tag;
    }

    /// The next node after `id` in tree order inside `top`, or `none`.
    pub fn nextInTree(d: *const Document, id: NodeId, top: NodeId) NodeId {
        d.walked();
        if (d.get(id).first != none) return d.get(id).first;
        return d.nextSkippingChildren(id, top);
    }

    pub fn nextSkippingChildren(d: *const Document, id: NodeId, top: NodeId) NodeId {
        var n = id;
        while (n != top and n != none) {
            if (d.get(n).next != none) return d.get(n).next;
            n = d.get(n).parent;
            d.walked();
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

test "numbers are used again, and a reference to a freed node finds nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    d.heap = testing.allocator;
    defer d.releaseHeap();
    d.max_nodes = 6;
    for (0..100) |i| {
        const t = try d.createElement(.html, "template");
        try d.setAttr(t, .none, "id", "x");
        try d.setAttr(t, .none, "id", "longer than before");
        try d.setAttr(t, .none, "a name that is far too long to be kept for good by any document at all", "1");
        const c = try d.copyNode(&d, t);
        try testing.expectEqualStrings("longer than before", d.attr(c, "id").?);
        const r = d.ref(c);
        try testing.expectEqual(c, d.deref(r));
        try testing.expect(try d.removeAttr(t, .none, "id"));
        try testing.expect(!try d.removeAttr(t, .none, "id"));
        try testing.expectError(error.TooManyNodes, d.createElement(.html, "template"));
        for ([_]NodeId{ d.get(c).content, c, d.get(t).content, t }) |n| d.destroy(n);
        try testing.expectEqual(none, d.deref(r));
        try testing.expect(d.nodes.items.len <= 6 and i < 100);
    }
}

test "shadow trees are walked between an element and its children" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    d.heap = testing.allocator;
    defer d.releaseHeap();
    const host = try d.createElement(.html, "div");
    const child = try d.createElement(.html, "b");
    const after = try d.createElement(.html, "i");
    const inner = try d.createElement(.html, "slot");
    const s = try d.create(.{ .kind = .fragment, .host = host });
    try d.shadows.put(testing.allocator, host, .{ .root = s });
    d.append(Document.root, host);
    d.append(Document.root, after);
    d.append(host, child);
    d.append(s, inner);
    var seen: [5]NodeId = undefined;
    var n = d.nextInAll(Document.root, Document.root);
    for (&seen) |*x| {
        x.* = n;
        n = d.nextInAll(n, Document.root);
    }
    try testing.expectEqualSlices(NodeId, &.{ host, s, inner, child, after }, &seen);
    try testing.expectEqual(none, n);
    try testing.expectEqual(none, d.nextInAll(inner, s));
    try testing.expectEqual(child, d.nextInTree(host, Document.root));
    try testing.expect(d.isConnected(inner) and d.topOf(inner) == s);
    // The contents of a template are no shadow tree, though they know their template too.
    const t = try d.createElement(.html, "template");
    d.append(Document.root, t);
    try testing.expectEqual(none, d.hostOf(d.get(t).content));
    try testing.expect(!d.isConnected(d.get(t).content));
}

test "the parser goes on writing where a script has written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    d.heap = testing.allocator;
    defer d.releaseHeap();
    const t = try d.createText("parsed");
    try d.setData(t, "written");
    for (0..20) |_| try d.appendData(t, " more");
    try testing.expectEqual(@as(usize, 107), d.get(t).data.len);
    try d.setData(t, "");
    try d.appendData(t, "end");
    try testing.expectEqualStrings("end", d.get(t).data);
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
