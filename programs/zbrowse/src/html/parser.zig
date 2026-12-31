//! The WHATWG HTML tree builder (§13.2.6): tokens in, a `Document` out, with the same repairs
//! to broken markup every browser makes. `noscript` holds real content unless scripts run.
//!
//! Left out: `template for` patching, and parse-error reporting. Declarative shadow roots are made
//! for pages whose scripts run; elsewhere they are templates like any other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const tk = @import("tokenizer.zig");
const Document = dom.Document;
const NodeId = dom.NodeId;
const none = dom.none;
const Tag = dom.Tag;
const Ns = dom.Ns;
const Token = tk.Token;
const TagToken = tk.TagToken;

pub const limits = struct {
    /// Open elements at once. At the limit a new element replaces the innermost one, as Blink
    /// does at the same depth, so later stages can recurse over the tree.
    pub const max_depth = 512;
    /// Formatting elements remembered for reconstruction; the oldest are forgotten first.
    pub const max_formatting = 128;
};

pub const Error = dom.Error;

pub const Context = struct { ns: Ns = .html, name: []const u8 };

pub const Options = struct {
    max_nodes: u32 = 1_000_000,
    /// Parse as the contents of this element (the fragment case); the result's nodes are the
    /// children of an `html` element under the document.
    context: ?Context = null,
    /// Scripts run: `noscript` holds text, and `Parser.next` stops at the end of each script.
    scripting: bool = false,
    /// `<template shadowrootmode>` gives its parent a shadow tree.
    shadows: bool = false,
};

/// Parse `input` (UTF-8, LF line endings). The tree lives in `arena`; `gpa` holds scratch
/// buffers that are gone on return. Past `max_nodes` the rest of the input is dropped.
pub fn parse(arena: Allocator, gpa: Allocator, input: []const u8, options: Options) Allocator.Error!Document {
    var doc = Document.init(arena) catch |e| return oom(e);
    var p: Parser = undefined;
    p.init(&doc, arena, gpa, input, options) catch |e| return oom(e);
    defer p.deinit();
    while (true) {
        const step = p.next() catch |e| switch (e) {
            error.TooManyNodes => break,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (step == .end) break;
    }
    return doc;
}

fn oom(e: Error) Allocator.Error {
    return switch (e) {
        error.OutOfMemory, error.TooManyNodes => error.OutOfMemory,
    };
}

const Mode = enum {
    initial,
    before_html,
    before_head,
    in_head,
    in_head_noscript,
    after_head,
    in_body,
    text,
    in_table,
    in_table_text,
    in_caption,
    in_column_group,
    in_table_body,
    in_row,
    in_cell,
    in_template,
    after_body,
    in_frameset,
    after_frameset,
    after_after_body,
    after_after_frameset,
};

const Scope = enum { default, list_item, button, table };

const Location = struct { parent: NodeId, before: NodeId = none };

fn isSpaceByte(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == 0x0C or c == '\r';
}

fn isSpecial(n: *const dom.Node) bool {
    return switch (n.ns) {
        .html => switch (n.tag) {
            .address, .applet, .area, .article, .aside, .base, .basefont, .bgsound, .blockquote, .body, .br, .button, .caption, .center, .col, .colgroup, .dd, .details, .dir, .div, .dl, .dt, .embed, .fieldset, .figcaption, .figure, .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .head, .header, .hgroup, .hr, .html, .iframe, .img, .input, .keygen, .li, .link, .listing, .main, .marquee, .menu, .meta, .nav, .noembed, .noframes, .noscript, .object, .ol, .p, .param, .plaintext, .pre, .script, .search, .section, .select, .source, .style, .summary, .table, .tbody, .td, .template, .textarea, .tfoot, .th, .thead, .title, .tr, .track, .ul, .wbr, .xmp => true,
            else => false,
        },
        .math => switch (n.tag) {
            .mi, .mo, .mn, .ms, .mtext, .@"annotation-xml" => true,
            else => false,
        },
        .svg => switch (n.tag) {
            .foreignObject, .desc, .title => true,
            else => false,
        },
        .other => false,
    };
}

fn isHeading(t: Tag) bool {
    return switch (t) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
}

pub const Step = union(enum) {
    /// The end tag of this script has just been read.
    script: NodeId,
    end,
};

/// What a page's scripts take part in while its text is read.
pub const Host = struct {
    ctx: *anyopaque,
    /// An element of this name, if a script defines it; it has the attributes already.
    element: *const fn (ctx: *anyopaque, name: []const u8, attrs: []const dom.Attr) Error!?NodeId,
    /// The one `element` gave last is in its place.
    inserted: *const fn (ctx: *anyopaque, id: NodeId) Error!void,
};

/// A node was put into the tree.
pub const Put = struct { parent: NodeId, id: NodeId, prev: NodeId, next: NodeId };

/// The tree builder, which can be left at the end of a script and entered again.
pub const Parser = struct {
    doc: *Document,
    tok: tk.Tokenizer,
    arena: Allocator,
    gpa: Allocator,
    host: ?Host = null,
    /// What was put where, while somebody wants to know.
    puts: std.ArrayList(Put) = .empty,
    noting: bool = false,
    mode: Mode = .initial,
    original_mode: Mode = .initial,
    stack: std.ArrayList(NodeId) = .empty,
    /// Active formatting elements; `none` is a marker.
    formatting: std.ArrayList(NodeId) = .empty,
    /// The attributes each of them was read with, which its copies get whatever scripts have done to
    /// it since. In the arena.
    given: std.AutoHashMapUnmanaged(NodeId, []dom.Attr) = .empty,
    template_modes: std.ArrayList(Mode) = .empty,
    table_text: std.ArrayList(u8) = .empty,
    head: NodeId = none,
    form: NodeId = none,
    context: NodeId = none,
    frameset_ok: bool = true,
    foster: bool = false,
    skip_lf: bool = false,
    stopped: bool = false,
    scripting: bool = false,
    shadows: bool = false,
    script: NodeId = none,

    /// `input` must outlive the parser.
    pub fn init(p: *Parser, doc: *Document, arena: Allocator, gpa: Allocator, input: []const u8, options: Options) Error!void {
        p.* = .{ .doc = doc, .tok = tk.Tokenizer.init(arena, gpa, input), .arena = arena, .gpa = gpa, .scripting = options.scripting, .shadows = options.shadows };
        errdefer p.deinit();
        doc.max_nodes = options.max_nodes;
        if (options.context) |c| try p.start(c);
    }

    pub fn deinit(p: *Parser) void {
        p.tok.deinit();
        p.stack.deinit(p.gpa);
        p.formatting.deinit(p.gpa);
        p.given.deinit(p.gpa);
        p.template_modes.deinit(p.gpa);
        p.table_text.deinit(p.gpa);
        p.puts.deinit(p.gpa);
    }

    fn start(p: *Parser, c: Context) Error!void {
        p.context = try p.doc.create(.{ .kind = .element, .ns = c.ns, .tag = Tag.of(c.name), .data = c.name });
        const root = try p.doc.create(.{ .kind = .element, .tag = .html, .data = "html" });
        p.doc.append(Document.root, root);
        try p.stack.append(p.gpa, root);
        if (c.ns == .html) switch (Tag.of(c.name)) {
            .title, .textarea => p.tok.setTextState(.rcdata),
            .style, .xmp, .iframe, .noembed, .noframes => p.tok.setTextState(.rawtext),
            .noscript => if (p.scripting) p.tok.setTextState(.rawtext),
            .script => p.tok.setTextState(.script_data),
            .plaintext => p.tok.setTextState(.plaintext),
            .template => try p.template_modes.append(p.gpa, .in_template),
            .form => p.form = p.context,
            else => {},
        };
        p.resetMode();
    }

    /// Build the tree up to the end of the next script, or to the end of the page.
    pub fn next(p: *Parser) Error!Step {
        p.script = none;
        while (!p.stopped) {
            p.tok.allow_cdata = p.stack.items.len > 0 and p.node(p.adjustedCurrent()).ns != .html;
            const t = try p.tok.next();
            if (p.skip_lf) {
                p.skip_lf = false;
                if (t == .chars and t.chars[0] == '\n') {
                    if (t.chars.len > 1) try p.dispatch(.{ .chars = t.chars[1..] });
                    continue;
                }
            }
            if (t == .start_tag) if (t.start_tag.repeated) |name| try p.doc.problem(.{ .kind = .repeated_attribute, .name = name, .pos = t.start_tag.pos });
            try p.dispatch(t);
            // It stays among those held for as long as the caller is busy with it.
            if (p.script != none) return .{ .script = p.script };
        }
        return .end;
    }

    /// Nodes the parser will come back to. The collector must leave them alone.
    pub fn held(p: *const Parser) Held {
        return .{ .lists = .{ p.stack.items, p.formatting.items }, .single = .{ p.head, p.form, p.context, p.script } };
    }

    pub const Held = struct {
        lists: [2][]const NodeId,
        /// Those not there are `none`.
        single: [4]NodeId,
    };

    fn stray(p: *Parser, s: *const TagToken) Error!void {
        try p.doc.problem(.{ .kind = .stray_end_tag, .name = s.name, .pos = s.pos });
    }

    /// Note when `</s>` closes elements still open inside it.
    fn closing(p: *Parser, s: *const TagToken) Error!void {
        const n = p.node(p.current());
        if (sameName(n, s) or (isHeading(s.tag) and n.ns == .html and isHeading(n.tag))) return;
        try p.doc.problem(.{ .kind = .misnested, .name = n.data, .other = s.name, .pos = n.pos });
    }

    // ---- small helpers -----------------------------------------------------------------------

    fn node(p: *const Parser, id: NodeId) *dom.Node {
        return p.doc.get(id);
    }

    fn current(p: *const Parser) NodeId {
        return p.stack.items[p.stack.items.len - 1];
    }

    fn adjustedCurrent(p: *const Parser) NodeId {
        return if (p.context != none and p.stack.items.len == 1) p.context else p.current();
    }

    fn currentIs(p: *const Parser, tag: Tag) bool {
        return p.doc.isHtml(p.current(), tag);
    }

    fn currentIn(p: *const Parser, comptime tags: []const Tag) bool {
        const n = p.node(p.current());
        if (n.ns != .html) return false;
        inline for (tags) |t| if (n.tag == t) return true;
        return false;
    }

    /// Pop the current node. The root `html` element stays until parsing ends.
    fn pop(p: *Parser) void {
        if (p.stack.items.len > 1) p.stack.items.len -= 1;
    }

    fn sameName(n: *const dom.Node, t: *const TagToken) bool {
        return n.ns == .html and n.tag == t.tag and (n.tag != .other or std.mem.eql(u8, n.data, t.name));
    }

    fn popUntil(p: *Parser, tag: Tag) void {
        while (p.stack.items.len > 1) {
            const hit = p.currentIs(tag);
            p.pop();
            if (hit) return;
        }
    }

    fn popUntilNode(p: *Parser, id: NodeId) void {
        while (p.stack.items.len > 1) {
            const hit = p.current() == id;
            p.pop();
            if (hit) return;
        }
    }

    fn stackIndex(p: *const Parser, id: NodeId) ?usize {
        return std.mem.lastIndexOfScalar(NodeId, p.stack.items, id);
    }

    fn removeFromStack(p: *Parser, id: NodeId) void {
        if (p.stackIndex(id)) |i| if (i > 0) {
            _ = p.stack.orderedRemove(i);
        };
    }

    fn onStack(p: *const Parser, tag: Tag) bool {
        for (p.stack.items) |id| if (p.doc.isHtml(id, tag)) return true;
        return false;
    }

    /// Whether `n` ends a scope search.
    fn endsScope(n: *const dom.Node, scope: Scope) bool {
        if (scope == .table) return n.ns == .html and (n.tag == .html or n.tag == .table or n.tag == .template);
        switch (n.ns) {
            .html => switch (n.tag) {
                .applet, .caption, .html, .table, .td, .th, .marquee, .object, .select, .template => return true,
                .ol, .ul => return scope == .list_item,
                .button => return scope == .button,
                else => return false,
            },
            else => return isSpecial(n),
        }
    }

    fn inScope(p: *const Parser, tag: Tag, scope: Scope) bool {
        var i = p.stack.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.node(p.stack.items[i]);
            if (n.ns == .html and n.tag == tag) return true;
            if (endsScope(n, scope)) return false;
        }
        return false;
    }

    fn nodeInScope(p: *const Parser, id: NodeId) bool {
        var i = p.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (p.stack.items[i] == id) return true;
            if (endsScope(p.node(p.stack.items[i]), .default)) return false;
        }
        return false;
    }

    fn generateImplied(p: *Parser, except: Tag) void {
        while (true) {
            const n = p.node(p.current());
            if (n.ns != .html or n.tag == except) return;
            switch (n.tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => p.pop(),
                else => return,
            }
        }
    }

    fn generateImpliedThoroughly(p: *Parser) void {
        while (p.currentIn(&.{ .caption, .colgroup, .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr })) p.pop();
    }

    fn closeP(p: *Parser) void {
        p.generateImplied(.p);
        p.popUntil(.p);
    }

    fn closePInButtonScope(p: *Parser) void {
        if (p.inScope(.p, .button)) p.closeP();
    }

    fn inTemplate(p: *const Parser) bool {
        // What fills a shadow tree is part of the page.
        for (p.stack.items) |id| if (p.doc.isHtml(id, .template) and p.doc.hostOf(p.node(id).content) == none) return true;
        return (p.context != none and p.doc.isHtml(p.context, .template));
    }

    fn resetMode(p: *Parser) void {
        var i = p.stack.items.len;
        while (i > 0) {
            i -= 1;
            const last = i == 0;
            const id = if (last and p.context != none) p.context else p.stack.items[i];
            const n = p.node(id);
            if (n.ns == .html) switch (n.tag) {
                .td, .th => if (!last) return p.setMode(.in_cell),
                .tr => return p.setMode(.in_row),
                .tbody, .thead, .tfoot => return p.setMode(.in_table_body),
                .caption => return p.setMode(.in_caption),
                .colgroup => return p.setMode(.in_column_group),
                .table => return p.setMode(.in_table),
                .template => return p.setMode(p.template_modes.getLastOrNull() orelse .in_body),
                .head => if (!last) return p.setMode(.in_head),
                .body => return p.setMode(.in_body),
                .frameset => return p.setMode(.in_frameset),
                .html => return p.setMode(if (p.head == none) .before_head else .after_head),
                else => {},
            };
        }
        p.mode = .in_body;
    }

    fn setMode(p: *Parser, m: Mode) void {
        p.mode = m;
    }

    // ---- inserting ---------------------------------------------------------------------------

    fn place(p: *const Parser, override: ?NodeId) Location {
        const target = override orelse p.current();
        const n = p.node(target);
        var loc: Location = .{ .parent = target };
        if (p.foster and n.ns == .html) switch (n.tag) {
            .table, .tbody, .tfoot, .thead, .tr => {
                var i = p.stack.items.len;
                loc = .{ .parent = p.stack.items[0] };
                while (i > 0) {
                    i -= 1;
                    const id = p.stack.items[i];
                    if (p.doc.isHtml(id, .template)) {
                        loc = .{ .parent = id };
                        break;
                    }
                    if (p.doc.isHtml(id, .table)) {
                        const parent = p.node(id).parent;
                        loc = if (parent != none)
                            .{ .parent = parent, .before = id }
                        else
                            .{ .parent = p.stack.items[i -| 1] };
                        break;
                    }
                }
            },
            else => {},
        };
        const c = p.node(loc.parent).content;
        if (c != none) return .{ .parent = c };
        return loc;
    }

    fn insertAt(p: *Parser, loc: Location, id: NodeId) Error!void {
        // A script may have moved open elements into one another.
        if (p.scripting and p.node(id).first != none and p.doc.contains(id, loc.parent)) return;
        p.doc.insert(loc.parent, id, loc.before);
        if (p.noting or p.scripting and p.doc.has_autofocus) try p.puts.append(p.gpa, .{ .parent = loc.parent, .id = id, .prev = p.node(id).prev, .next = p.node(id).next });
    }

    fn createElement(p: *Parser, ns: Ns, t: *const TagToken) Error!NodeId {
        const content: NodeId = if (ns == .html and t.tag == .template) try p.doc.create(.{ .kind = .fragment }) else none;
        const id = try p.doc.create(.{ .kind = .element, .ns = ns, .tag = t.tag, .data = t.name, .attrs = t.attrs, .content = content, .pos = t.pos });
        if (content != none) p.doc.get(content).host = id;
        p.doc.get(id).script.in_order = ns == .html and t.tag == .script;
        return id;
    }

    fn insertElement(p: *Parser, ns: Ns, t: *const TagToken) Error!NodeId {
        const made = if (ns == .html and std.mem.indexOfScalar(u8, t.name, '-') != null and !p.inTemplate())
            if (p.host) |h| try h.element(h.ctx, t.name, t.attrs) else null
        else
            null;
        if (made) |x| p.node(x).pos = t.pos;
        const id = made orelse try p.createElement(ns, t);
        try p.insertAt(p.place(null), id);
        if (ns == .html and p.form != none) try p.associate(id);
        try p.stack.append(p.gpa, id);
        if (made != null) try p.host.?.inserted(p.host.?.ctx, id);
        return id;
    }

    /// Remember the open form as that of a control which is not inside it, for scripts.
    fn associate(p: *Parser, id: NodeId) Error!void {
        const d = p.doc;
        const h = d.heap orelse return;
        switch (d.get(id).tag) {
            .button, .fieldset, .input, .object, .output, .select, .textarea => if (d.attr(id, "form") != null) return,
            .img => {},
            else => return,
        }
        if (p.inTemplate()) return;
        var top = id;
        while (d.get(top).parent != none) {
            top = d.get(top).parent;
            if (top == p.form) return;
        }
        var other = p.form;
        while (d.get(other).parent != none) other = d.get(other).parent;
        if (top == other) try d.owners.put(h, id, p.form);
    }

    fn insertHtml(p: *Parser, t: *const TagToken) Error!NodeId {
        return p.insertElement(.html, t);
    }

    fn insertNamed(p: *Parser, tag: Tag) Error!NodeId {
        return p.insertHtml(&.{ .name = @tagName(tag), .tag = tag });
    }

    fn insertVoid(p: *Parser, t: *const TagToken) Error!void {
        _ = try p.insertHtml(t);
        p.pop();
    }

    fn insertText(p: *Parser, s: []const u8) Error!void {
        if (s.len == 0) return;
        const loc = p.place(null);
        if (p.node(loc.parent).kind == .document) return;
        const prev = if (loc.before != none) p.node(loc.before).prev else p.node(loc.parent).last;
        if (prev != none and p.node(prev).kind == .text) return p.doc.appendData(prev, s);
        try p.insertAt(loc, try p.doc.createText(s));
    }

    /// Insert a comment or processing instruction at `parent`, or at the usual place.
    fn insertMarkup(p: *Parser, t: Token, parent: ?NodeId) Error!void {
        const id = switch (t) {
            .comment => |c| try p.doc.create(.{ .kind = .comment, .data = c }),
            .pi => |x| try p.doc.create(.{ .kind = .pi, .data = x.target, .extra = x.data }),
            else => unreachable,
        };
        try p.insertAt(if (parent) |x| .{ .parent = x } else p.place(null), id);
    }

    fn mergeAttrs(p: *Parser, id: NodeId, t: *const TagToken) Error!void {
        var list: std.ArrayList(dom.Attr) = .empty;
        const n = p.node(id);
        for (t.attrs) |a| {
            const have = for (n.attrs) |b| {
                if (std.mem.eql(u8, a.name, b.name)) break true;
            } else false;
            if (!have and n.attrs.len + list.items.len < tk.limits.max_attrs) try list.append(p.arena, a);
        }
        if (list.items.len == 0) return;
        if (n.owned.attrs) {
            for (list.items) |a| try p.doc.setAttr(id, a.ns, a.name, a.value);
            return;
        }
        try list.insertSlice(p.arena, 0, n.attrs);
        n.attrs = list.items;
    }

    // ---- active formatting elements ------------------------------------------------------------

    fn pushMarker(p: *Parser) Error!void {
        try p.formatting.append(p.gpa, none);
    }

    fn sameAttrs(a: []const dom.Attr, b: []const dom.Attr) bool {
        if (a.len != b.len) return false;
        outer: for (a) |x| {
            for (b) |y| if (std.mem.eql(u8, x.name, y.name)) {
                if (!std.mem.eql(u8, x.value, y.value)) return false;
                continue :outer;
            };
            return false;
        }
        return true;
    }

    fn pushFormatting(p: *Parser, id: NodeId, attrs: []dom.Attr) Error!void {
        const n = p.node(id);
        var same: usize = 0;
        var earliest: usize = 0;
        var i = p.formatting.items.len;
        while (i > 0) {
            i -= 1;
            const e = p.formatting.items[i];
            if (e == none) break;
            const m = p.node(e);
            if (m.tag == n.tag and m.ns == n.ns and sameAttrs(p.given.get(e).?, attrs)) {
                same += 1;
                earliest = i;
            }
        }
        if (same >= 3) _ = p.formatting.orderedRemove(earliest);
        if (p.formatting.items.len >= limits.max_formatting) {
            for (p.formatting.items, 0..) |e, k| if (e != none) {
                _ = p.formatting.orderedRemove(k);
                break;
            };
        }
        try p.given.put(p.gpa, id, attrs);
        try p.formatting.append(p.gpa, id);
    }

    fn clearToMarker(p: *Parser) void {
        while (p.formatting.pop()) |e| if (e == none) return;
    }

    fn formattingIndex(p: *const Parser, id: NodeId) ?usize {
        return std.mem.lastIndexOfScalar(NodeId, p.formatting.items, id);
    }

    /// Another of the active formatting element `id`.
    fn cloneOf(p: *Parser, id: NodeId) Error!NodeId {
        const n = p.node(id).*;
        const attrs = p.given.get(id).?;
        const new = try p.createElement(.html, &.{ .name = n.data, .tag = n.tag, .attrs = attrs, .pos = n.pos });
        try p.given.put(p.gpa, new, attrs);
        return new;
    }

    fn reconstruct(p: *Parser) Error!void {
        const list = p.formatting.items;
        if (list.len == 0) return;
        var i = list.len - 1;
        if (list[i] == none or p.stackIndex(list[i]) != null) return;
        while (i > 0 and list[i - 1] != none and p.stackIndex(list[i - 1]) == null) i -= 1;
        while (i < p.formatting.items.len) : (i += 1) {
            if (p.stack.items.len >= limits.max_depth) return;
            const id = try p.cloneOf(p.formatting.items[i]);
            try p.insertAt(p.place(null), id);
            try p.stack.append(p.gpa, id);
            p.formatting.items[i] = id;
        }
    }

    /// The adoption agency algorithm.
    fn adoptionAgency(p: *Parser, t: *const TagToken) Error!void {
        if (sameName(p.node(p.current()), t) and p.formattingIndex(p.current()) == null) return p.pop();
        var outer: usize = 0;
        while (outer < 8) : (outer += 1) {
            const fe = blk: {
                var i = p.formatting.items.len;
                while (i > 0) {
                    i -= 1;
                    const e = p.formatting.items[i];
                    if (e == none) break;
                    if (sameName(p.node(e), t)) break :blk e;
                }
                return p.anyOtherEndTag(t);
            };
            const fe_at = p.stackIndex(fe) orelse {
                _ = p.formatting.orderedRemove(p.formattingIndex(fe).?);
                return;
            };
            if (!p.nodeInScope(fe)) return;
            var fb_at: usize = fe_at + 1;
            while (fb_at < p.stack.items.len and !isSpecial(p.node(p.stack.items[fb_at]))) fb_at += 1;
            if (fb_at == p.stack.items.len) {
                p.popUntilNode(fe);
                _ = p.formatting.orderedRemove(p.formattingIndex(fe).?);
                return;
            }
            const fb = p.stack.items[fb_at];
            const ancestor = p.stack.items[fe_at -| 1];
            var bookmark = p.formattingIndex(fe).?;
            var last = fb;
            var at = fb_at;
            var inner: usize = 0;
            while (true) {
                inner += 1;
                at -= 1;
                const n = p.stack.items[at];
                if (n == fe) break;
                var f = p.formattingIndex(n);
                if (inner > 3) if (f) |k| {
                    _ = p.formatting.orderedRemove(k);
                    if (k < bookmark) bookmark -= 1;
                    f = null;
                };
                if (f == null) {
                    _ = p.stack.orderedRemove(at);
                    continue;
                }
                const clone = try p.cloneOf(n);
                p.formatting.items[f.?] = clone;
                p.stack.items[at] = clone;
                if (last == fb) bookmark = f.? + 1;
                p.doc.append(clone, last);
                last = clone;
            }
            p.doc.detach(last);
            try p.insertAt(p.place(ancestor), last);
            const new = try p.cloneOf(fe);
            p.doc.moveChildren(fb, new);
            p.doc.append(fb, new);
            const old = p.formattingIndex(fe).?;
            _ = p.formatting.orderedRemove(old);
            if (old < bookmark) bookmark -= 1;
            try p.formatting.insert(p.gpa, @min(bookmark, p.formatting.items.len), new);
            p.removeFromStack(fe);
            try p.stack.insert(p.gpa, p.stackIndex(fb).? + 1, new);
        }
    }

    // ---- dispatch ------------------------------------------------------------------------------

    fn isMathTextPoint(n: *const dom.Node) bool {
        return n.ns == .math and switch (n.tag) {
            .mi, .mo, .mn, .ms, .mtext => true,
            else => false,
        };
    }

    fn isHtmlPoint(n: *const dom.Node) bool {
        if (n.ns == .svg) return n.tag == .foreignObject or n.tag == .desc or n.tag == .title;
        if (n.ns == .math and n.tag == .@"annotation-xml") {
            for (n.attrs) |a| if (std.mem.eql(u8, a.name, "encoding"))
                return std.ascii.eqlIgnoreCase(a.value, "text/html") or std.ascii.eqlIgnoreCase(a.value, "application/xhtml+xml");
        }
        return false;
    }

    fn dispatch(p: *Parser, t: Token) Error!void {
        const html = blk: {
            if (p.stack.items.len == 0 or t == .eof) break :blk true;
            const n = p.node(p.adjustedCurrent());
            if (n.ns == .html) break :blk true;
            if (isMathTextPoint(n)) {
                if (t == .chars) break :blk true;
                if (t == .start_tag and t.start_tag.tag != .mglyph and t.start_tag.tag != .malignmark) break :blk true;
            }
            if (n.ns == .math and n.tag == .@"annotation-xml" and t == .start_tag and t.start_tag.tag == .svg) break :blk true;
            break :blk isHtmlPoint(n) and (t == .start_tag or t == .chars);
        };
        if (t == .start_tag and p.stack.items.len >= limits.max_depth) {
            if (p.currentIs(.template)) return;
            p.pop();
            if (p.mode != .text) p.resetMode();
        }
        if (html) try p.process(t) else try p.foreign(t);
    }

    /// Process `t` by the rules of the current insertion mode.
    fn process(p: *Parser, t: Token) Error!void {
        if (t == .chars) return p.processChars(t.chars);
        return p.processIn(p.mode, t);
    }

    /// Text goes in one segment at a time: a run of spaces, a run of anything else, or a NUL.
    fn processChars(p: *Parser, s: []const u8) Error!void {
        var i: usize = 0;
        while (i < s.len) {
            const from = i;
            if (s[i] == 0) {
                i += 1;
                if (p.mode != .in_body and p.mode != .in_table_text) try p.processIn(p.mode, .{ .chars = s[from..i] });
                continue;
            }
            const space = isSpaceByte(s[i]);
            // In the body spaces and other text are treated alike, so they stay together.
            const mixed = p.mode == .in_body or p.mode == .text;
            while (i < s.len and s[i] != 0 and (mixed or isSpaceByte(s[i]) == space)) i += 1;
            try p.processIn(p.mode, .{ .chars = s[from..i] });
        }
    }

    fn allSpace(s: []const u8) bool {
        for (s) |c| if (!isSpaceByte(c)) return false;
        return true;
    }

    fn processIn(p: *Parser, mode: Mode, t: Token) Error!void {
        switch (mode) {
            .initial => try p.modeInitial(t),
            .before_html => try p.modeBeforeHtml(t),
            .before_head => try p.modeBeforeHead(t),
            .in_head => try p.modeInHead(t),
            .in_head_noscript => try p.modeInHeadNoscript(t),
            .after_head => try p.modeAfterHead(t),
            .in_body => try p.modeInBody(t),
            .text => try p.modeText(t),
            .in_table => try p.modeInTable(t),
            .in_table_text => try p.modeInTableText(t),
            .in_caption => try p.modeInCaption(t),
            .in_column_group => try p.modeInColumnGroup(t),
            .in_table_body => try p.modeInTableBody(t),
            .in_row => try p.modeInRow(t),
            .in_cell => try p.modeInCell(t),
            .in_template => try p.modeInTemplate(t),
            .after_body => try p.modeAfterBody(t),
            .in_frameset => try p.modeInFrameset(t),
            .after_frameset => try p.modeAfterFrameset(t),
            .after_after_body => try p.modeAfterAfterBody(t),
            .after_after_frameset => try p.modeAfterAfterFrameset(t),
        }
    }

    fn switchAndReprocess(p: *Parser, m: Mode, t: Token) Error!void {
        p.mode = m;
        try p.process(t);
    }

    fn modeInitial(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| if (allSpace(s)) return,
            .comment, .pi => return p.insertMarkup(t, Document.root),
            .doctype => |d| {
                const id = try p.doc.create(.{ .kind = .doctype, .data = d.name orelse "", .extra = d.public_id orelse "", .extra2 = d.system_id orelse "" });
                p.doc.append(Document.root, id);
                p.doc.quirks = quirksOf(d);
                p.mode = .before_html;
                return;
            },
            else => {},
        }
        p.doc.quirks = .quirks;
        if (p.context == none) try p.doc.problem(.{ .kind = .no_doctype });
        try p.switchAndReprocess(.before_html, t);
    }

    fn modeBeforeHtml(p: *Parser, t: Token) Error!void {
        switch (t) {
            .doctype => return,
            .comment, .pi => return p.insertMarkup(t, Document.root),
            .chars => |s| if (allSpace(s)) return,
            .start_tag => |*s| if (s.tag == .html) {
                const id = try p.createElement(.html, s);
                p.doc.append(Document.root, id);
                try p.stack.append(p.gpa, id);
                p.mode = .before_head;
                return;
            },
            .end_tag => |e| switch (e.tag) {
                .head, .body, .html, .br => {},
                else => return,
            },
            .eof => {},
        }
        const id = try p.createElement(.html, &.{ .name = "html", .tag = .html });
        p.doc.append(Document.root, id);
        try p.stack.append(p.gpa, id);
        try p.switchAndReprocess(.before_head, t);
    }

    fn modeBeforeHead(p: *Parser, t: Token) Error!void {
        switch (t) {
            .doctype => return,
            .comment, .pi => return p.insertMarkup(t, null),
            .chars => |s| if (allSpace(s)) return,
            .start_tag => |*s| switch (s.tag) {
                .html => return p.modeInBody(t),
                .head => {
                    p.head = try p.insertHtml(s);
                    p.mode = .in_head;
                    return;
                },
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .head, .body, .html, .br => {},
                else => return,
            },
            .eof => {},
        }
        p.head = try p.insertNamed(.head);
        try p.switchAndReprocess(.in_head, t);
    }

    fn textElement(p: *Parser, t: *const TagToken, state: tk.State) Error!void {
        _ = try p.insertHtml(t);
        p.tok.setTextState(state);
        p.original_mode = p.mode;
        p.mode = .text;
    }

    fn modeInHead(p: *Parser, t: Token) Error!void {
        switch (t) {
            .doctype => return,
            .comment, .pi => return p.insertMarkup(t, null),
            .chars => |s| if (allSpace(s)) return p.insertText(s),
            .start_tag => |*s| switch (s.tag) {
                .html => return p.modeInBody(t),
                .base, .basefont, .bgsound, .link, .meta => return p.insertVoid(s),
                .title => return p.textElement(s, .rcdata),
                .noframes, .style => return p.textElement(s, .rawtext),
                .script => return p.textElement(s, .script_data),
                .noscript => {
                    if (p.scripting) return p.textElement(s, .rawtext);
                    _ = try p.insertHtml(s);
                    p.mode = .in_head_noscript;
                    return;
                },
                .template => {
                    try p.pushMarker();
                    p.frameset_ok = false;
                    p.mode = .in_template;
                    try p.template_modes.append(p.gpa, .in_template);
                    if (!try p.openShadow(s)) _ = try p.insertHtml(s);
                    return;
                },
                .head => return,
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .head => {
                    p.pop();
                    p.mode = .after_head;
                    return;
                },
                .body, .html, .br => {},
                .template => {
                    if (!p.onStack(.template)) return;
                    p.generateImpliedThoroughly();
                    p.popTemplate();
                    return;
                },
                else => return,
            },
            .eof => {},
        }
        p.pop();
        try p.switchAndReprocess(.after_head, t);
    }

    /// A template that stands for a shadow tree is not put into the page; what comes in it goes
    /// into the tree. False when this one does not, or its parent cannot have one.
    fn openShadow(p: *Parser, t: *const TagToken) Error!bool {
        if (!p.shadows) return false;
        const mode = attrOf(t, "shadowrootmode") orelse return false;
        const closed = std.ascii.eqlIgnoreCase(mode, "closed");
        if (!closed and !std.ascii.eqlIgnoreCase(mode, "open")) return false;
        const host = if (p.stack.items.len == 1 and p.context != none) return false else p.current();
        if (host == p.stack.items[0] or !p.doc.mayHaveShadow(host) or p.doc.shadowOf(host) != none) return false;
        const root = try p.doc.addShadow(host, .{
            .root = none,
            .closed = closed,
            .manual = std.ascii.eqlIgnoreCase(attrOf(t, "shadowrootslotassignment") orelse "", "manual"),
            .delegates_focus = attrOf(t, "shadowrootdelegatesfocus") != null,
            .clonable = attrOf(t, "shadowrootclonable") != null,
            .serializable = attrOf(t, "shadowrootserializable") != null,
            .declared = true,
            .internal = true,
        });
        const id = try p.doc.create(.{ .kind = .element, .tag = .template, .data = t.name, .pos = t.pos, .content = root });
        try p.stack.append(p.gpa, id);
        return true;
    }

    fn attrOf(t: *const TagToken, name: []const u8) ?[]const u8 {
        for (t.attrs) |a| if (a.ns == .none and std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    fn popTemplate(p: *Parser) void {
        p.popUntil(.template);
        p.clearToMarker();
        _ = p.template_modes.pop();
        p.resetMode();
    }

    fn modeInHeadNoscript(p: *Parser, t: Token) Error!void {
        switch (t) {
            .doctype => return,
            .comment, .pi => return p.modeInHead(t),
            .chars => |s| if (allSpace(s)) return p.modeInHead(t),
            .start_tag => |s| switch (s.tag) {
                .html => return p.modeInBody(t),
                .basefont, .bgsound, .link, .meta, .noframes, .style => return p.modeInHead(t),
                .head, .noscript => return,
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .noscript => {
                    p.pop();
                    p.mode = .in_head;
                    return;
                },
                .br => {},
                else => return,
            },
            .eof => {},
        }
        p.pop();
        try p.switchAndReprocess(.in_head, t);
    }

    fn modeAfterHead(p: *Parser, t: Token) Error!void {
        switch (t) {
            .doctype => return,
            .comment, .pi => return p.insertMarkup(t, null),
            .chars => |s| if (allSpace(s)) return p.insertText(s),
            .start_tag => |*s| switch (s.tag) {
                .html => return p.modeInBody(t),
                .body => {
                    _ = try p.insertHtml(s);
                    p.frameset_ok = false;
                    p.mode = .in_body;
                    return;
                },
                .frameset => {
                    _ = try p.insertHtml(s);
                    p.mode = .in_frameset;
                    return;
                },
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
                    if (p.head == none) return;
                    try p.stack.append(p.gpa, p.head);
                    try p.modeInHead(t);
                    p.removeFromStack(p.head);
                    return;
                },
                .head => return,
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .template => return p.modeInHead(t),
                .body, .html, .br => {},
                else => return,
            },
            .eof => {},
        }
        _ = try p.insertNamed(.body);
        p.frameset_ok = true;
        try p.switchAndReprocess(.in_body, t);
    }

    fn bodyIsSecond(p: *const Parser) bool {
        return p.stack.items.len > 1 and p.doc.isHtml(p.stack.items[1], .body);
    }

    fn modeInBody(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| {
                if (s[0] == 0) return;
                try p.reconstruct();
                try p.insertText(s);
                if (p.frameset_ok and !allSpace(s)) p.frameset_ok = false;
            },
            .comment, .pi => try p.insertMarkup(t, null),
            .doctype => {},
            .eof => {
                if (p.template_modes.items.len > 0) return p.modeInTemplate(t);
                for (p.stack.items) |id| {
                    const n = p.node(id);
                    switch (n.tag) {
                        .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr, .body, .html => {},
                        else => try p.doc.problem(.{ .kind = .unclosed, .name = n.data, .pos = n.pos }),
                    }
                }
                p.stopped = true;
            },
            .start_tag => |*s| try p.bodyStart(t, s),
            .end_tag => |*s| try p.bodyEnd(t, s),
        }
    }

    fn bodyStart(p: *Parser, t: Token, s: *const TagToken) Error!void {
        switch (s.tag) {
            .html => if (!p.onStack(.template)) try p.mergeAttrs(p.stack.items[0], s),
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => try p.modeInHead(t),
            .body => {
                if (!p.bodyIsSecond() or p.onStack(.template)) return;
                p.frameset_ok = false;
                try p.mergeAttrs(p.stack.items[1], s);
            },
            .frameset => {
                if (!p.bodyIsSecond() or !p.frameset_ok) return;
                p.doc.detach(p.stack.items[1]);
                p.stack.items.len = 1;
                _ = try p.insertHtml(s);
                p.mode = .in_frameset;
            },
            .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
                p.closePInButtonScope();
                _ = try p.insertHtml(s);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                p.closePInButtonScope();
                const n = p.node(p.current());
                if (n.ns == .html and isHeading(n.tag)) p.pop();
                _ = try p.insertHtml(s);
            },
            .pre, .listing => {
                p.closePInButtonScope();
                _ = try p.insertHtml(s);
                p.skip_lf = true;
                p.frameset_ok = false;
            },
            .form => {
                const in_template = p.inTemplate();
                if (p.form != none and !in_template) return p.doc.problem(.{ .kind = .nested_form, .name = "form", .pos = s.pos });
                p.closePInButtonScope();
                const id = try p.insertHtml(s);
                if (!in_template) p.form = id;
            },
            .li, .dd, .dt => {
                p.frameset_ok = false;
                var i = p.stack.items.len;
                while (i > 0) {
                    i -= 1;
                    const n = p.node(p.stack.items[i]);
                    const hit = n.ns == .html and (if (s.tag == .li) n.tag == .li else (n.tag == .dd or n.tag == .dt));
                    if (hit) {
                        p.generateImplied(n.tag);
                        p.popUntil(n.tag);
                        break;
                    }
                    if (isSpecial(n) and !(n.ns == .html and (n.tag == .address or n.tag == .div or n.tag == .p))) break;
                }
                p.closePInButtonScope();
                _ = try p.insertHtml(s);
            },
            .plaintext => {
                p.closePInButtonScope();
                _ = try p.insertHtml(s);
                p.tok.setTextState(.plaintext);
            },
            .button => {
                if (p.inScope(.button, .default)) {
                    p.generateImplied(.other);
                    p.popUntil(.button);
                }
                try p.reconstruct();
                _ = try p.insertHtml(s);
                p.frameset_ok = false;
            },
            .a => {
                var i = p.formatting.items.len;
                while (i > 0) {
                    i -= 1;
                    const e = p.formatting.items[i];
                    if (e == none) break;
                    if (p.node(e).tag != .a) continue;
                    try p.doc.problem(.{ .kind = .nested_link, .name = "a", .pos = s.pos });
                    try p.adoptionAgency(s);
                    if (p.formattingIndex(e)) |k| _ = p.formatting.orderedRemove(k);
                    p.removeFromStack(e);
                    break;
                }
                try p.formattingStart(s);
            },
            .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => try p.formattingStart(s),
            .nobr => {
                try p.reconstruct();
                if (p.inScope(.nobr, .default)) {
                    try p.adoptionAgency(s);
                    try p.reconstruct();
                }
                try p.pushFormatting(try p.insertHtml(s), s.attrs);
            },
            .applet, .marquee, .object => {
                try p.reconstruct();
                _ = try p.insertHtml(s);
                try p.pushMarker();
                p.frameset_ok = false;
            },
            .table => {
                if (p.doc.quirks != .quirks) p.closePInButtonScope();
                _ = try p.insertHtml(s);
                p.frameset_ok = false;
                p.mode = .in_table;
            },
            .area, .br, .embed, .img, .keygen, .wbr => {
                try p.reconstruct();
                try p.insertVoid(s);
                p.frameset_ok = false;
            },
            .input => {
                if (p.context != none and p.doc.isHtml(p.context, .select)) return;
                if (p.inScope(.select, .default)) p.popUntil(.select);
                try p.reconstruct();
                try p.insertVoid(s);
                if (!isHiddenInput(s)) p.frameset_ok = false;
            },
            .param, .source, .track => try p.insertVoid(s),
            .hr => {
                p.closePInButtonScope();
                if (p.inScope(.select, .default)) p.generateImplied(.other);
                try p.insertVoid(s);
                p.frameset_ok = false;
            },
            .image => {
                var img = s.*;
                img.name = "img";
                img.tag = .img;
                try p.bodyStart(.{ .start_tag = img }, &img);
            },
            .textarea => {
                try p.textElement(s, .rcdata);
                p.skip_lf = true;
                p.frameset_ok = false;
            },
            .xmp => {
                p.closePInButtonScope();
                try p.reconstruct();
                p.frameset_ok = false;
                try p.textElement(s, .rawtext);
            },
            .iframe => {
                p.frameset_ok = false;
                try p.textElement(s, .rawtext);
            },
            .noembed => try p.textElement(s, .rawtext),
            .noscript => {
                if (p.scripting) return p.textElement(s, .rawtext);
                try p.reconstruct();
                _ = try p.insertHtml(s);
            },
            .select => {
                if (p.context != none and p.doc.isHtml(p.context, .select)) return;
                if (p.inScope(.select, .default)) return p.popUntil(.select);
                try p.reconstruct();
                _ = try p.insertHtml(s);
                p.frameset_ok = false;
            },
            .option => {
                if (p.inScope(.select, .default)) {
                    p.generateImplied(.optgroup);
                } else if (p.currentIs(.option)) p.pop();
                try p.reconstruct();
                _ = try p.insertHtml(s);
            },
            .optgroup => {
                if (p.inScope(.select, .default)) {
                    p.generateImplied(.other);
                } else if (p.currentIs(.option)) p.pop();
                try p.reconstruct();
                _ = try p.insertHtml(s);
            },
            .rb, .rtc => {
                if (p.inScope(.ruby, .default)) p.generateImplied(.other);
                _ = try p.insertHtml(s);
            },
            .rp, .rt => {
                if (p.inScope(.ruby, .default)) p.generateImplied(.rtc);
                _ = try p.insertHtml(s);
            },
            .math, .svg => {
                try p.reconstruct();
                try p.insertForeign(if (s.tag == .math) .math else .svg, s);
            },
            .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
            else => {
                try p.reconstruct();
                _ = try p.insertHtml(s);
            },
        }
    }

    fn isHiddenInput(s: *const TagToken) bool {
        return std.ascii.eqlIgnoreCase(s.attr("type") orelse "", "hidden");
    }

    fn formattingStart(p: *Parser, s: *const TagToken) Error!void {
        try p.reconstruct();
        try p.pushFormatting(try p.insertHtml(s), s.attrs);
    }

    fn bodyEnd(p: *Parser, t: Token, s: *const TagToken) Error!void {
        switch (s.tag) {
            .template => try p.modeInHead(t),
            .body, .html => {
                if (!p.inScope(.body, .default)) return;
                p.mode = .after_body;
                if (s.tag == .html) try p.process(t);
            },
            .address, .article, .aside, .blockquote, .button, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .listing, .main, .menu, .nav, .ol, .pre, .search, .section, .select, .summary, .ul => {
                if (!p.inScope(s.tag, .default)) return p.stray(s);
                p.generateImplied(.other);
                try p.closing(s);
                p.popUntil(s.tag);
            },
            .form => if (!p.inTemplate()) {
                const id = p.form;
                p.form = none;
                if (id == none or !p.nodeInScope(id)) return;
                p.generateImplied(.other);
                p.removeFromStack(id);
            } else {
                if (!p.inScope(.form, .default)) return;
                p.generateImplied(.other);
                p.popUntil(.form);
            },
            .p => {
                if (!p.inScope(.p, .button)) {
                    try p.doc.problem(.{ .kind = .end_p_without_p, .name = "p", .pos = s.pos });
                    _ = try p.insertNamed(.p);
                }
                p.closeP();
            },
            .li => {
                if (!p.inScope(.li, .list_item)) return p.stray(s);
                p.generateImplied(.li);
                try p.closing(s);
                p.popUntil(.li);
            },
            .dd, .dt => {
                if (!p.inScope(s.tag, .default)) return p.stray(s);
                p.generateImplied(s.tag);
                try p.closing(s);
                p.popUntil(s.tag);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                const any = inline for (.{ .h1, .h2, .h3, .h4, .h5, .h6 }) |h| {
                    if (p.inScope(h, .default)) break true;
                } else false;
                if (!any) return p.stray(s);
                p.generateImplied(.other);
                try p.closing(s);
                while (p.stack.items.len > 1) {
                    const n = p.node(p.current());
                    const hit = n.ns == .html and isHeading(n.tag);
                    p.pop();
                    if (hit) break;
                }
            },
            .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => try p.adoptionAgency(s),
            .applet, .marquee, .object => {
                if (!p.inScope(s.tag, .default)) return;
                p.generateImplied(.other);
                p.popUntil(s.tag);
                p.clearToMarker();
            },
            .br => {
                const br: TagToken = .{ .name = "br", .tag = .br };
                try p.bodyStart(.{ .start_tag = br }, &br);
            },
            else => try p.anyOtherEndTag(s),
        }
    }

    fn anyOtherEndTag(p: *Parser, s: *const TagToken) Error!void {
        var i = p.stack.items.len;
        while (i > 0) {
            i -= 1;
            const id = p.stack.items[i];
            const n = p.node(id);
            if (sameName(n, s)) {
                // An element outside the `Tag` list never has an implied end tag.
                p.generateImplied(if (s.tag == .other) .html else s.tag);
                try p.closing(s);
                return p.popUntilNode(id);
            }
            if (isSpecial(n)) return p.stray(s);
        }
    }

    fn modeText(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| try p.insertText(s),
            .eof => {
                p.pop();
                try p.switchAndReprocess(p.original_mode, t);
            },
            .end_tag => {
                if (p.scripting and p.currentIs(.script)) p.script = p.current();
                p.pop();
                p.mode = p.original_mode;
            },
            else => {},
        }
    }

    // ---- tables ----------------------------------------------------------------------------------

    fn clearToTable(p: *Parser) void {
        while (!p.currentIn(&.{ .table, .template, .html })) p.pop();
    }

    fn clearToTableBody(p: *Parser) void {
        while (!p.currentIn(&.{ .tbody, .tfoot, .thead, .template, .html })) p.pop();
    }

    fn clearToRow(p: *Parser) void {
        while (!p.currentIn(&.{ .tr, .template, .html })) p.pop();
    }

    fn fostered(p: *Parser, t: Token) Error!void {
        p.foster = true;
        defer p.foster = false;
        try p.modeInBody(t);
    }

    fn modeInTable(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => if (p.currentIn(&.{ .table, .tbody, .template, .tfoot, .thead, .tr })) {
                p.table_text.clearRetainingCapacity();
                p.original_mode = p.mode;
                return p.switchAndReprocess(.in_table_text, t);
            },
            .comment, .pi => return p.insertMarkup(t, null),
            .doctype => return,
            .eof => return p.modeInBody(t),
            .start_tag => |*s| switch (s.tag) {
                .caption => {
                    p.clearToTable();
                    try p.pushMarker();
                    _ = try p.insertHtml(s);
                    p.mode = .in_caption;
                    return;
                },
                .colgroup => {
                    p.clearToTable();
                    _ = try p.insertHtml(s);
                    p.mode = .in_column_group;
                    return;
                },
                .col => {
                    p.clearToTable();
                    _ = try p.insertNamed(.colgroup);
                    return p.switchAndReprocess(.in_column_group, t);
                },
                .tbody, .tfoot, .thead => {
                    p.clearToTable();
                    _ = try p.insertHtml(s);
                    p.mode = .in_table_body;
                    return;
                },
                .td, .th, .tr => {
                    p.clearToTable();
                    _ = try p.insertNamed(.tbody);
                    return p.switchAndReprocess(.in_table_body, t);
                },
                .table => {
                    if (!p.inScope(.table, .table)) return;
                    p.popUntil(.table);
                    p.resetMode();
                    return p.process(t);
                },
                .style, .script, .template => return p.modeInHead(t),
                .input => if (isHiddenInput(s)) return p.insertVoid(s),
                .form => {
                    const in_template = p.inTemplate();
                    if (p.form != none and !in_template) return;
                    const id = try p.insertHtml(s);
                    if (!in_template) p.form = id;
                    p.pop();
                    return;
                },
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .table => {
                    if (!p.inScope(.table, .table)) return;
                    p.popUntil(.table);
                    p.resetMode();
                    return;
                },
                .body, .caption, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
                .template => return p.modeInHead(t),
                else => {},
            },
        }
        try p.fostered(t);
    }

    fn modeInTableText(p: *Parser, t: Token) Error!void {
        if (t == .chars) {
            if (t.chars[0] != 0) try p.table_text.appendSlice(p.gpa, t.chars);
            return;
        }
        p.mode = p.original_mode;
        if (allSpace(p.table_text.items)) {
            try p.insertText(p.table_text.items);
        } else {
            try p.doc.problem(.{ .kind = .text_in_table, .name = p.node(p.current()).data, .pos = p.node(p.current()).pos });
            try p.fostered(.{ .chars = p.table_text.items });
        }
        p.table_text.clearRetainingCapacity();
        try p.process(t);
    }

    fn modeInCaption(p: *Parser, t: Token) Error!void {
        const reprocess = switch (t) {
            .end_tag => |e| switch (e.tag) {
                .caption => false,
                .table => true,
                .body, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
                else => return p.modeInBody(t),
            },
            .start_tag => |s| switch (s.tag) {
                .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => true,
                else => return p.modeInBody(t),
            },
            else => return p.modeInBody(t),
        };
        if (!p.inScope(.caption, .table)) return;
        p.generateImplied(.other);
        p.popUntil(.caption);
        p.clearToMarker();
        p.mode = .in_table;
        if (reprocess) try p.process(t);
    }

    fn modeInColumnGroup(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| if (allSpace(s)) return p.insertText(s),
            .comment, .pi => return p.insertMarkup(t, null),
            .doctype => return,
            .eof => return p.modeInBody(t),
            .start_tag => |*s| switch (s.tag) {
                .html => return p.modeInBody(t),
                .col => return p.insertVoid(s),
                .template => return p.modeInHead(t),
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .colgroup => {
                    if (!p.currentIs(.colgroup)) return;
                    p.pop();
                    p.mode = .in_table;
                    return;
                },
                .col => return,
                .template => return p.modeInHead(t),
                else => {},
            },
        }
        if (!p.currentIs(.colgroup)) return;
        p.pop();
        try p.switchAndReprocess(.in_table, t);
    }

    fn modeInTableBody(p: *Parser, t: Token) Error!void {
        switch (t) {
            .start_tag => |*s| switch (s.tag) {
                .tr => {
                    p.clearToTableBody();
                    _ = try p.insertHtml(s);
                    p.mode = .in_row;
                    return;
                },
                .th, .td => {
                    p.clearToTableBody();
                    _ = try p.insertNamed(.tr);
                    return p.switchAndReprocess(.in_row, t);
                },
                .caption, .col, .colgroup, .tbody, .tfoot, .thead => return p.leaveTableBody(t),
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .tbody, .tfoot, .thead => {
                    if (!p.inScope(e.tag, .table)) return;
                    p.clearToTableBody();
                    p.pop();
                    p.mode = .in_table;
                    return;
                },
                .table => return p.leaveTableBody(t),
                .body, .caption, .col, .colgroup, .html, .td, .th, .tr => return,
                else => {},
            },
            else => {},
        }
        try p.modeInTable(t);
    }

    fn leaveTableBody(p: *Parser, t: Token) Error!void {
        if (!p.inScope(.tbody, .table) and !p.inScope(.thead, .table) and !p.inScope(.tfoot, .table)) return;
        p.clearToTableBody();
        p.pop();
        try p.switchAndReprocess(.in_table, t);
    }

    fn modeInRow(p: *Parser, t: Token) Error!void {
        switch (t) {
            .start_tag => |*s| switch (s.tag) {
                .th, .td => {
                    p.clearToRow();
                    _ = try p.insertHtml(s);
                    p.mode = .in_cell;
                    return p.pushMarker();
                },
                .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => {
                    if (p.leaveRow()) try p.process(t);
                    return;
                },
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .tr => {
                    _ = p.leaveRow();
                    return;
                },
                .table => {
                    if (p.leaveRow()) try p.process(t);
                    return;
                },
                .tbody, .tfoot, .thead => {
                    if (!p.inScope(e.tag, .table)) return;
                    if (p.leaveRow()) try p.process(t);
                    return;
                },
                .body, .caption, .col, .colgroup, .html, .td, .th => return,
                else => {},
            },
            else => {},
        }
        try p.modeInTable(t);
    }

    fn leaveRow(p: *Parser) bool {
        if (!p.inScope(.tr, .table)) return false;
        p.clearToRow();
        p.pop();
        p.mode = .in_table_body;
        return true;
    }

    fn closeCell(p: *Parser) void {
        p.generateImplied(.other);
        while (p.stack.items.len > 1) {
            const hit = p.currentIn(&.{ .td, .th });
            p.pop();
            if (hit) break;
        }
        p.clearToMarker();
        p.mode = .in_row;
    }

    fn modeInCell(p: *Parser, t: Token) Error!void {
        switch (t) {
            .start_tag => |s| switch (s.tag) {
                .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                    if (!p.inScope(.td, .table) and !p.inScope(.th, .table)) return;
                    p.closeCell();
                    return p.process(t);
                },
                else => {},
            },
            .end_tag => |e| switch (e.tag) {
                .td, .th => {
                    if (!p.inScope(e.tag, .table)) return;
                    p.generateImplied(.other);
                    p.popUntil(e.tag);
                    p.clearToMarker();
                    p.mode = .in_row;
                    return;
                },
                .body, .caption, .col, .colgroup, .html => return,
                .table, .tbody, .tfoot, .thead, .tr => {
                    if (!p.inScope(e.tag, .table)) return;
                    p.closeCell();
                    return p.process(t);
                },
                else => {},
            },
            else => {},
        }
        try p.modeInBody(t);
    }

    // ---- templates, the end, framesets -----------------------------------------------------------

    fn modeInTemplate(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars, .comment, .pi, .doctype => try p.modeInBody(t),
            .start_tag => |s| {
                const m: Mode = switch (s.tag) {
                    .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => return p.modeInHead(t),
                    .caption, .colgroup, .tbody, .tfoot, .thead => .in_table,
                    .col => .in_column_group,
                    .tr => .in_table_body,
                    .td, .th => .in_row,
                    else => .in_body,
                };
                _ = p.template_modes.pop();
                try p.template_modes.append(p.gpa, m);
                try p.switchAndReprocess(m, t);
            },
            .end_tag => |e| if (e.tag == .template) try p.modeInHead(t),
            .eof => {
                if (!p.onStack(.template)) {
                    p.stopped = true;
                    return;
                }
                p.popTemplate();
                try p.process(t);
            },
        }
    }

    fn modeAfterBody(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| if (allSpace(s)) return p.modeInBody(t),
            .comment, .pi => return p.insertMarkup(t, p.stack.items[0]),
            .doctype => return,
            .start_tag => |s| if (s.tag == .html) return p.modeInBody(t),
            .end_tag => |e| if (e.tag == .html) {
                if (p.context == none) p.mode = .after_after_body;
                return;
            },
            .eof => {
                p.stopped = true;
                return;
            },
        }
        try p.switchAndReprocess(.in_body, t);
    }

    fn modeInFrameset(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| if (allSpace(s)) try p.insertText(s),
            .comment, .pi => try p.insertMarkup(t, null),
            .doctype => {},
            .start_tag => |*s| switch (s.tag) {
                .html => try p.modeInBody(t),
                .frameset => _ = try p.insertHtml(s),
                .frame => try p.insertVoid(s),
                .noframes => try p.modeInHead(t),
                else => {},
            },
            .end_tag => |e| if (e.tag == .frameset) {
                if (p.stack.items.len == 1) return;
                p.pop();
                if (p.context == none and !p.currentIs(.frameset)) p.mode = .after_frameset;
            },
            .eof => p.stopped = true,
        }
    }

    fn modeAfterFrameset(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| if (allSpace(s)) try p.insertText(s),
            .comment, .pi => try p.insertMarkup(t, null),
            .doctype => {},
            .start_tag => |s| switch (s.tag) {
                .html => try p.modeInBody(t),
                .noframes => try p.modeInHead(t),
                else => {},
            },
            .end_tag => |e| if (e.tag == .html) {
                p.mode = .after_after_frameset;
            },
            .eof => p.stopped = true,
        }
    }

    fn modeAfterAfterBody(p: *Parser, t: Token) Error!void {
        switch (t) {
            .comment, .pi => return p.insertMarkup(t, Document.root),
            .doctype => return,
            .chars => |s| if (allSpace(s)) return p.modeInBody(t),
            .start_tag => |s| if (s.tag == .html) return p.modeInBody(t),
            .eof => {
                p.stopped = true;
                return;
            },
            .end_tag => {},
        }
        try p.switchAndReprocess(.in_body, t);
    }

    fn modeAfterAfterFrameset(p: *Parser, t: Token) Error!void {
        switch (t) {
            .comment, .pi => try p.insertMarkup(t, Document.root),
            .chars => |s| if (allSpace(s)) try p.modeInBody(t),
            .start_tag => |s| switch (s.tag) {
                .html => try p.modeInBody(t),
                .noframes => try p.modeInHead(t),
                else => {},
            },
            .eof => p.stopped = true,
            .doctype, .end_tag => {},
        }
    }

    // ---- SVG and MathML --------------------------------------------------------------------------

    fn insertForeign(p: *Parser, ns: Ns, t: *const TagToken) Error!void {
        var s = t.*;
        for (s.attrs) |*a| {
            if (ns == .math and std.mem.eql(u8, a.name, "definitionurl")) a.name = "definitionURL";
            if (ns == .svg) if (svg_attrs.get(a.name)) |x| {
                a.name = x;
            };
            if (foreign_attrs.get(a.name)) |x| a.* = .{ .name = x[1], .value = a.value, .ns = x[0] };
        }
        _ = try p.insertElement(ns, &s);
        if (s.self_closing) p.pop();
    }

    fn foreign(p: *Parser, t: Token) Error!void {
        switch (t) {
            .chars => |s| {
                var i: usize = 0;
                while (i < s.len) {
                    const end = std.mem.indexOfScalarPos(u8, s, i, 0) orelse s.len;
                    try p.insertText(s[i..end]);
                    if (!allSpace(s[i..end])) p.frameset_ok = false;
                    if (end < s.len) try p.insertText("\u{FFFD}");
                    i = end + 1;
                }
            },
            .comment, .pi => try p.insertMarkup(t, null),
            .doctype => {},
            .eof => unreachable,
            .start_tag => |*s| {
                if (breaksOut(s)) return p.leaveForeign(t);
                const ns = p.node(p.adjustedCurrent()).ns;
                var x = s.*;
                if (ns == .svg) if (svg_tags.get(x.name)) |n| {
                    x.name = n;
                    x.tag = Tag.of(n);
                };
                try p.insertForeign(ns, &x);
            },
            .end_tag => |*s| {
                if (s.tag == .br or s.tag == .p) return p.leaveForeign(t);
                var i = p.stack.items.len - 1;
                while (true) {
                    if (i == 0) return;
                    const id = p.stack.items[i];
                    if (std.ascii.eqlIgnoreCase(p.node(id).data, s.name)) return p.popUntilNode(id);
                    i -= 1;
                    if (p.node(p.stack.items[i]).ns == .html) return p.process(t);
                }
            },
        }
    }

    fn leaveForeign(p: *Parser, t: Token) Error!void {
        while (p.stack.items.len > 1) {
            const n = p.node(p.current());
            if (n.ns == .html or isMathTextPoint(n) or isHtmlPoint(n)) break;
            p.pop();
        }
        try p.process(t);
    }

    fn breaksOut(s: *const TagToken) bool {
        return switch (s.tag) {
            .b, .big, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em, .embed, .h1, .h2, .h3, .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing, .menu, .meta, .nobr, .ol, .p, .pre, .ruby, .s, .small, .span, .strong, .strike, .sub, .sup, .table, .tt, .u, .ul, .@"var" => true,
            .font => s.attr("color") != null or s.attr("face") != null or s.attr("size") != null,
            else => false,
        };
    }
};

/// Pairs of a lower-case name and its camel-case form.
fn caseMap(comptime names: []const []const u8) std.StaticStringMap([]const u8) {
    @setEvalBranchQuota(20000);
    var kvs: [names.len]struct { []const u8, []const u8 } = undefined;
    for (names, 0..) |n, i| {
        var buf: [n.len]u8 = undefined;
        _ = std.ascii.lowerString(&buf, n);
        const lower = buf;
        kvs[i] = .{ &lower, n };
    }
    const final = kvs;
    return std.StaticStringMap([]const u8).initComptime(final);
}

const svg_attrs = caseMap(&.{
    "attributeName",     "attributeType",    "baseFrequency",    "baseProfile",         "calcMode",
    "clipPathUnits",     "diffuseConstant",  "edgeMode",         "filterUnits",         "glyphRef",
    "gradientTransform", "gradientUnits",    "kernelMatrix",     "kernelUnitLength",    "keyPoints",
    "keySplines",        "keyTimes",         "lengthAdjust",     "limitingConeAngle",   "markerHeight",
    "markerUnits",       "markerWidth",      "maskContentUnits", "maskUnits",           "numOctaves",
    "pathLength",        "patternContentUnits", "patternTransform", "patternUnits",     "pointsAtX",
    "pointsAtY",         "pointsAtZ",        "preserveAlpha",    "preserveAspectRatio", "primitiveUnits",
    "refX",              "refY",             "repeatCount",      "repeatDur",           "requiredExtensions",
    "requiredFeatures",  "specularConstant", "specularExponent", "spreadMethod",        "startOffset",
    "stdDeviation",      "stitchTiles",      "surfaceScale",     "systemLanguage",      "tableValues",
    "targetX",           "targetY",          "textLength",       "viewBox",             "viewTarget",
    "xChannelSelector",  "yChannelSelector", "zoomAndPan",
});

const svg_tags = caseMap(&.{
    "altGlyph",         "altGlyphDef",      "altGlyphItem",        "animateColor",     "animateMotion",
    "animateTransform", "clipPath",         "feBlend",             "feColorMatrix",    "feComponentTransfer",
    "feComposite",      "feConvolveMatrix", "feDiffuseLighting",   "feDisplacementMap", "feDistantLight",
    "feDropShadow",     "feFlood",          "feFuncA",             "feFuncB",          "feFuncG",
    "feFuncR",          "feGaussianBlur",   "feImage",             "feMerge",          "feMergeNode",
    "feMorphology",     "feOffset",         "fePointLight",        "feSpecularLighting", "feSpotLight",
    "feTile",           "feTurbulence",     "foreignObject",       "glyphRef",         "linearGradient",
    "radialGradient",   "textPath",
});

const foreign_attrs = std.StaticStringMap(struct { dom.AttrNs, []const u8 }).initComptime(.{
    .{ "xlink:actuate", .{ .xlink, "actuate" } },
    .{ "xlink:arcrole", .{ .xlink, "arcrole" } },
    .{ "xlink:href", .{ .xlink, "href" } },
    .{ "xlink:role", .{ .xlink, "role" } },
    .{ "xlink:show", .{ .xlink, "show" } },
    .{ "xlink:title", .{ .xlink, "title" } },
    .{ "xlink:type", .{ .xlink, "type" } },
    .{ "xml:lang", .{ .xml, "lang" } },
    .{ "xml:space", .{ .xml, "space" } },
    .{ "xmlns", .{ .xmlns, "xmlns" } },
    .{ "xmlns:xlink", .{ .xmlns, "xlink" } },
});

const quirky_prefixes = [_][]const u8{
    "+//Silmaril//dtd html Pro v0r11 19970101//",
    "-//AS//DTD HTML 3.0 asWedit + extensions//",
    "-//AdvaSoft Ltd//DTD HTML 3.0 asWedit + extensions//",
    "-//IETF//DTD HTML 2.0 Level 1//",
    "-//IETF//DTD HTML 2.0 Level 2//",
    "-//IETF//DTD HTML 2.0 Strict Level 1//",
    "-//IETF//DTD HTML 2.0 Strict Level 2//",
    "-//IETF//DTD HTML 2.0 Strict//",
    "-//IETF//DTD HTML 2.0//",
    "-//IETF//DTD HTML 2.1E//",
    "-//IETF//DTD HTML 3.0//",
    "-//IETF//DTD HTML 3.2 Final//",
    "-//IETF//DTD HTML 3.2//",
    "-//IETF//DTD HTML 3//",
    "-//IETF//DTD HTML Level 0//",
    "-//IETF//DTD HTML Level 1//",
    "-//IETF//DTD HTML Level 2//",
    "-//IETF//DTD HTML Level 3//",
    "-//IETF//DTD HTML Strict Level 0//",
    "-//IETF//DTD HTML Strict Level 1//",
    "-//IETF//DTD HTML Strict Level 2//",
    "-//IETF//DTD HTML Strict Level 3//",
    "-//IETF//DTD HTML Strict//",
    "-//IETF//DTD HTML//",
    "-//Metrius//DTD Metrius Presentational//",
    "-//Microsoft//DTD Internet Explorer 2.0 HTML Strict//",
    "-//Microsoft//DTD Internet Explorer 2.0 HTML//",
    "-//Microsoft//DTD Internet Explorer 2.0 Tables//",
    "-//Microsoft//DTD Internet Explorer 3.0 HTML Strict//",
    "-//Microsoft//DTD Internet Explorer 3.0 HTML//",
    "-//Microsoft//DTD Internet Explorer 3.0 Tables//",
    "-//Netscape Comm. Corp.//DTD HTML//",
    "-//Netscape Comm. Corp.//DTD Strict HTML//",
    "-//O'Reilly and Associates//DTD HTML 2.0//",
    "-//O'Reilly and Associates//DTD HTML Extended 1.0//",
    "-//O'Reilly and Associates//DTD HTML Extended Relaxed 1.0//",
    "-//SQ//DTD HTML 2.0 HoTMetaL + extensions//",
    "-//SoftQuad Software//DTD HoTMetaL PRO 6.0::19990601::extensions to HTML 4.0//",
    "-//SoftQuad//DTD HoTMetaL PRO 4.0::19971010::extensions to HTML 4.0//",
    "-//Spyglass//DTD HTML 2.0 Extended//",
    "-//Sun Microsystems Corp.//DTD HotJava HTML//",
    "-//Sun Microsystems Corp.//DTD HotJava Strict HTML//",
    "-//W3C//DTD HTML 3 1995-03-24//",
    "-//W3C//DTD HTML 3.2 Draft//",
    "-//W3C//DTD HTML 3.2 Final//",
    "-//W3C//DTD HTML 3.2//",
    "-//W3C//DTD HTML 3.2S Draft//",
    "-//W3C//DTD HTML 4.0 Frameset//",
    "-//W3C//DTD HTML 4.0 Transitional//",
    "-//W3C//DTD HTML Experimental 19960712//",
    "-//W3C//DTD HTML Experimental 970421//",
    "-//W3C//DTD W3 HTML//",
    "-//W3O//DTD W3 HTML 3.0//",
    "-//WebTechs//DTD Mozilla HTML 2.0//",
    "-//WebTechs//DTD Mozilla HTML//",
};

fn quirksOf(d: tk.Doctype) dom.Quirks {
    const starts = std.ascii.startsWithIgnoreCase;
    const eql = std.ascii.eqlIgnoreCase;
    if (d.force_quirks or !std.mem.eql(u8, d.name orelse "", "html")) return .quirks;
    if (d.system_id) |s| if (eql(s, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")) return .quirks;
    const pub_id = d.public_id orelse return .no;
    if (eql(pub_id, "-//W3O//DTD W3 HTML Strict 3.0//EN//") or eql(pub_id, "-/W3C/DTD HTML 4.0 Transitional/EN") or eql(pub_id, "HTML")) return .quirks;
    for (quirky_prefixes) |q| if (starts(pub_id, q)) return .quirks;
    const html401 = starts(pub_id, "-//W3C//DTD HTML 4.01 Frameset//") or starts(pub_id, "-//W3C//DTD HTML 4.01 Transitional//");
    const system: []const u8 = d.system_id orelse "";
    if (html401) return if (system.len == 0) .quirks else .limited;
    if (starts(pub_id, "-//W3C//DTD XHTML 1.0 Frameset//") or starts(pub_id, "-//W3C//DTD XHTML 1.0 Transitional//")) return .limited;
    return .no;
}
