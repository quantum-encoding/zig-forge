//! `NodeList` and `HTMLCollection`: lists that follow the tree, and the fixed ones of
//! `querySelectorAll`.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const forms = @import("forms.zig");
const node = @import("node.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const NodeId = dom.NodeId;
const Error = bind.Error;
const Value = js.Value;

pub const What = union(enum) {
    /// The items never change.
    fixed,
    child_nodes,
    children,
    /// Descendants by tag name; `*` for all. Owned.
    tag: []const u8,
    /// Descendants by namespace and local name, each `*` for all: "name\nnamespace". Owned.
    tag_ns: []const u8,
    /// Descendants that have every class of a list. Owned.
    class: []const u8,
    /// Descendants that pass a test.
    where: *const fn (d: *const dom.Document, top: NodeId, id: NodeId) bool,
    /// The controls of a form, wherever they stand.
    controls,
    /// Elements of the page that `window[name]` finds. Owned.
    window_named: []const u8,
    /// The controls of a form with one name or `id`. Owned.
    form_named: []const u8,
    /// The labels of a control.
    label_of: NodeId,
    /// The options of a `select`.
    options,
    /// The rows of a table, those of its heads first and those of its feet last.
    table_rows,
    /// Those of them that are selected.
    selected,
};

pub const List = struct {
    world: *World,
    object: *js.Object = undefined,
    /// `none` for a fixed list.
    top: NodeId,
    what: What,
    /// As of `version`.
    items: std.ArrayList(NodeId) = .empty,
    version: ?u64 = null,

    pub const exotic: js.Exotic = @import("custom.zig").reactingExotic(.{ .get_own = getOwn, .set = set, .delete = delete, .names_give_way = true, .keys = keys });

    pub fn trace(l: *List, h: *js.Heap) void {
        if (l.what == .fixed) {
            for (l.items.items) |id| l.world.keepTree(h, id);
        } else l.world.keepTree(h, l.top);
    }

    pub fn deinit(l: *List) void {
        l.items.deinit(l.world.a);
        switch (l.what) {
            .tag, .tag_ns, .class, .window_named, .form_named => |s| l.world.a.free(s),
            else => {},
        }
    }

    /// On HTML elements capitals in what is looked for count as small letters.
    fn sameName(n: *const dom.Node, own: []const u8, want: []const u8) bool {
        if (n.ns != .html) return std.mem.eql(u8, own, want);
        if (own.len != want.len) return false;
        for (own, want) |a, b| if (a != std.ascii.toLower(b)) return false;
        return true;
    }

    fn holds(l: *List, id: NodeId) bool {
        const d = l.world.doc;
        const n = d.get(id);
        if (n.kind != .element) return false;
        switch (l.what) {
            .tag => |want| {
                if (std.mem.eql(u8, want, "*")) return true;
                const p = n.extra2;
                if (p.len > 0 and (want.len <= p.len or !sameName(n, p, want[0..p.len]) or want[p.len] != ':')) return false;
                return sameName(n, n.data, if (p.len > 0) want[p.len + 1 ..] else want);
            },
            .tag_ns => |want| {
                const i = std.mem.indexOfScalar(u8, want, '\n').?;
                const uri = @import("element.zig").spaceOf(n);
                return (std.mem.eql(u8, want[0..i], "*") or std.mem.eql(u8, want[0..i], n.data)) and (std.mem.eql(u8, want[i + 1 ..], "*") or std.mem.eql(u8, want[i + 1 ..], uri));
            },
            .class => |want| {
                const have = d.attr(id, "class") orelse return false;
                var any = false;
                var it = std.mem.tokenizeAny(u8, want, space);
                while (it.next()) |c| {
                    any = true;
                    var own = std.mem.tokenizeAny(u8, have, space);
                    while (own.next()) |o| {
                        if (if (d.quirks == .quirks) std.ascii.eqlIgnoreCase(o, c) else std.mem.eql(u8, o, c)) break;
                    } else return false;
                }
                return any;
            },
            .window_named => |name| return isWindowNamed(d, id, name),
            .where => |f| return f(d, l.top, id),
            .options => return d.isHtml(id, .option) and forms.selectOf(d, id) == l.top,
            .label_of => |x| return d.isHtml(id, .label) and forms.controlOf(d, id) == x,
            else => unreachable,
        }
    }

    fn at(l: *List, i: u32) Error!?Value {
        const items = try l.update();
        return if (i < items.len) try l.world.value(items[i]) else null;
    }

    pub fn update(l: *List) Error![]const NodeId {
        const w = l.world;
        const d = w.doc;
        if (l.what == .fixed or l.version == w.version) return l.items.items;
        l.version = null;
        l.items.clearRetainingCapacity();
        switch (l.what) {
            .fixed => unreachable,
            .selected => try forms.chosenOptions(w, l.top, &l.items),
            .table_rows => try @import("html.zig").rowsOf(w, l.top, &l.items),
            .child_nodes, .children => {
                var c = d.get(l.top).first;
                while (c != dom.none) : (c = d.get(c).next) {
                    try w.rt.tick(1);
                    if (l.what == .child_nodes or d.get(c).kind == .element) try l.items.append(w.a, c);
                }
            },
            .controls, .form_named => {
                var top = l.top;
                while (d.get(top).parent != dom.none) : (d.walked()) top = d.get(top).parent;
                var c = d.nextInTree(top, top);
                while (c != dom.none) : (c = d.nextInTree(c, top)) {
                    try w.rt.tick(2);
                    try w.worked();
                    if (forms.isListed(d, c) and forms.formOf(d, c) == l.top and (l.what == .controls or isNamed(d, c, l.what.form_named))) try l.items.append(w.a, c);
                }
                // Pictures answer to a name no control has.
                if (l.what == .form_named and l.items.items.len == 0) {
                    c = d.nextInTree(top, top);
                    while (c != dom.none) : (c = d.nextInTree(c, top)) {
                        try w.worked();
                        if (d.isHtml(c, .img) and isNamed(d, c, l.what.form_named) and forms.formOf(d, c) == l.top) try l.items.append(w.a, c);
                    }
                }
            },
            .tag, .tag_ns, .class, .where, .options, .label_of, .window_named => {
                var c = d.nextInTree(l.top, l.top);
                while (c != dom.none) : (c = d.nextInTree(c, l.top)) {
                    try w.rt.tick(1);
                    try w.worked();
                    if (l.holds(c)) try l.items.append(w.a, c);
                }
            },
        }
        l.version = w.version;
        return l.items.items;
    }

    fn of(o: *js.Object) *List {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    /// Elements of a collection answer to their `id`, and HTML ones to their `name`.
    fn named(l: *List, rt: *js.Runtime, o: *js.Object, k: js.Key) Error!?NodeId {
        if (k != .string or k.string.len == 0 or l.what == .fixed or l.what == .child_nodes or l.what == .label_of or l.what == .form_named or try bind.isHidden(rt, o, k)) return null;
        const t = try bind.text(rt, .{ .string = k.string });
        defer t.deinit();
        return l.byName(t.s);
    }

    /// A form's controls of one name are a list when there are several.
    fn answer(l: *List, id: NodeId, name: []const u8) Error!Value {
        return if (l.what == .controls) controlsNamed(l.world, l.top, name) else l.world.value(id);
    }

    fn byName(l: *List, name: []const u8) Error!?NodeId {
        if (name.len == 0) return null;
        const d = l.world.doc;
        const items = try l.update();
        try l.world.rt.tick(items.len);
        for (items) |id| {
            if (d.attr(id, "id")) |x| if (std.mem.eql(u8, x, name)) return id;
            if (d.get(id).ns == .html) if (d.attr(id, "name")) |x| if (std.mem.eql(u8, x, name)) return id;
        }
        return null;
    }

    fn getOwn(rt: *js.Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        const l = of(o);
        if (k == .index) {
            const items = try l.update();
            if (k.index >= items.len) return null;
            return .{ .value = try l.world.value(items[k.index]), .attr = .{ .enumerable = true, .configurable = true } };
        }
        const id = try l.named(rt, o, k) orelse return null;
        const t = try bind.text(rt, .{ .string = k.string });
        defer t.deinit();
        return .{ .value = try l.answer(id, t.s), .attr = .{ .configurable = true } };
    }

    fn set(rt: *js.Runtime, o: *js.Object, k: js.Key, v: Value) Error!?bool {
        if (k == .index and of(o).what == .options) {
            try forms.setOption(of(o).world, of(o).top, k.index, v);
            return true;
        }
        return if (k == .index or try of(o).named(rt, o, k) != null) false else null;
    }

    fn delete(rt: *js.Runtime, o: *js.Object, k: js.Key) Error!?bool {
        if (k == .index) return k.index >= (try of(o).update()).len;
        return if (try of(o).named(rt, o, k) != null) false else null;
    }

    fn keys(rt: *js.Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        const l = of(o);
        const d = l.world.doc;
        const n = (try l.update()).len;
        try rt.tick(n);
        for (0..n) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
        if (l.what == .fixed or l.what == .child_nodes or l.what == .label_of or l.what == .form_named) return;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(rt.gpa);
        const from = out.items.len;
        for (l.items.items) |id| for ([_][]const u8{ "id", "name" }) |a| {
            const s = d.attr(id, a) orelse continue;
            if (s.len == 0 or a.len == 4 and d.get(id).ns != .html or (try seen.getOrPut(rt.gpa, s)).found_existing) continue;
            const k = try bind.nameKey(rt, s);
            if (k == .string) try out.append(rt.gpa, k);
        };
        // All are read before the first question, which may run a script that changes the list.
        var kept_: usize = from;
        for (from..out.items.len) |i| {
            const k = out.items[i];
            if (try bind.isHidden(rt, o, k)) continue;
            out.items[kept_] = k;
            kept_ += 1;
        }
        out.shrinkRetainingCapacity(kept_);
    }
};

fn isNamed(d: *const dom.Document, id: NodeId, name: []const u8) bool {
    for ([_][]const u8{ "id", "name" }) |a| if (std.mem.eql(u8, d.attr(id, a) orelse continue, name)) return true;
    return false;
}

/// The control of a form with that name, a list of them when there are several, or null.
fn controlsNamed(w: *World, form: NodeId, name: []const u8) Error!Value {
    const o = try live(w, form, .{ .form_named = try w.a.dupe(u8, name) });
    const l = List.of(o);
    const items = try l.update();
    return switch (items.len) {
        0 => .null,
        1 => w.value(items[0]),
        else => .{ .object = o },
    };
}

/// A form knows its controls by name: `form.email`. The standard puts them before the form's own
/// properties; here they come after, so that every use of a form does not search it.
///
/// A form and a `select` also know their controls and options by number.
pub const form_names: js.Exotic = @import("custom.zig").reactingExotic(.{ .get_own = formNamed, .set = putNumbered, .delete = undeletable, .keys = numbers });

fn numbered(x: *world.Wrap) Error!*List {
    const form = x.world.doc.isHtml(x.id, .form);
    return bind.cast(List, if (form) try kept(x.world, x.id, .elements, .controls) else try kept(x.world, x.id, .options, .options)).?;
}

fn formNamed(rt: *js.Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
    const x: *world.Wrap = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (k == .index) {
        const v = try (try numbered(x)).at(k.index) orelse return null;
        return .{ .value = v, .attr = .{ .enumerable = true, .configurable = true } };
    }
    if (k != .string or !x.world.doc.isHtml(x.id, .form) or try bind.isHidden(rt, o, k)) return null;
    const t = try bind.text(rt, .{ .string = k.string });
    defer t.deinit();
    if (t.s.len == 0) return null;
    const v = try controlsNamed(x.world, x.id, t.s);
    return if (v == .null) null else .{ .value = v, .attr = .{ .configurable = true } };
}

/// What a script puts on a form by name is an ordinary property and hides the control.
fn putNumbered(_: *js.Runtime, o: *js.Object, k: js.Key, v: Value) Error!?bool {
    if (k != .index) return null;
    const x: *world.Wrap = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (x.world.doc.isHtml(x.id, .form)) return false;
    try forms.setOption(x.world, x.id, k.index, v);
    return true;
}
fn undeletable(_: *js.Runtime, o: *js.Object, k: js.Key) Error!?bool {
    if (k != .index) return null;
    return k.index >= (try (try numbered(@ptrCast(@alignCast(o.data.host.ptr.?)))).update()).len;
}
fn numbers(rt: *js.Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
    const n = (try (try numbered(@ptrCast(@alignCast(o.data.host.ptr.?)))).update()).len;
    try rt.tick(n);
    for (0..n) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
}

/// `RadioNodeList.value`.
fn radioValue(rt: *js.Runtime, c: *const js.Call) Error!Value {
    const l = try bind.self(List, rt, c);
    const w = l.world;
    const put = c.native().magic == 1;
    const want = if (put) try bind.text(rt, c.arg(0)) else null;
    defer if (want) |t| t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    for (try l.update()) |id| {
        if (!forms.isInput(w.doc, id, .radio) or !put and !w.doc.isChecked(id)) continue;
        const v = try forms.valueOf(w, id);
        defer w.a.free(v);
        if (!put) return bind.string(rt, v);
        if (!std.mem.eql(u8, v, want.?.s)) continue;
        try forms.setChecked(w, id, true);
        break;
    }
    return if (put) .undefined else bind.string(rt, "");
}

/// HTML §7.2.2.3, "named access on the Window object".
fn isWindowNamed(d: *const dom.Document, id: NodeId, name: []const u8) bool {
    const n = d.get(id);
    if (n.kind != .element or n.attrs.len == 0) return false;
    if (d.attr(id, "id")) |x| if (std.mem.eql(u8, x, name)) return true;
    if (n.ns != .html) return false;
    return switch (n.tag) {
        .embed, .form, .img, .object => if (d.attr(id, "name")) |x| std.mem.eql(u8, x, name) else false,
        else => false,
    };
}

/// The object behind the window's own properties that knows the page's elements by name.
pub const Named = struct {
    world: *World,
    object: *js.Object = undefined,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = set, .delete = delete, .names_give_way = true, .keys = keys };

    fn getOwn(rt: *js.Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        if (k != .string or try bind.isHidden(rt, o, k)) return null;
        const w: *World = @as(*Named, @ptrCast(@alignCast(o.data.host.ptr.?))).world;
        const d = w.doc;
        const t = try bind.text(rt, .{ .string = k.string });
        defer t.deinit();
        if (t.s.len == 0) return null;
        var found: NodeId = dom.none;
        var x = d.nextInTree(dom.Document.root, dom.Document.root);
        while (x != dom.none) : (x = d.nextInTree(x, dom.Document.root)) {
            try rt.tick(1);
            if (!isWindowNamed(d, x, t.s)) continue;
            if (found != dom.none) {
                const s = try w.a.dupe(u8, t.s);
                return .{ .value = .{ .object = try live(w, dom.Document.root, .{ .window_named = s }) }, .attr = .{ .writable = true, .configurable = true } };
            }
            found = x;
        }
        if (found == dom.none) return null;
        return .{ .value = try w.value(found), .attr = .{ .writable = true, .configurable = true } };
    }

    /// Nothing can be put here; an assignment makes a property of the window.
    fn set(_: *js.Runtime, _: *js.Object, _: js.Key, _: Value) Error!?bool {
        return false;
    }
    fn delete(_: *js.Runtime, _: *js.Object, _: js.Key) Error!?bool {
        return false;
    }
    fn keys(_: *js.Runtime, _: *js.Object, _: *std.ArrayList(js.Key)) Error!void {}
};

const space = " \t\n\x0c\r";

pub fn fixed(w: *World, ids: []const NodeId) Error!Value {
    var items: std.ArrayList(NodeId) = .empty;
    errdefer items.deinit(w.a);
    try items.appendSlice(w.a, ids);
    // Making the object may collect, and until then only this holds the nodes.
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try w.pins.appendSlice(w.a, ids);
    const taken = items;
    items = .empty;
    const l = try bind.makeAs(List, w, .NodeList, .{ .world = w, .top = dom.none, .what = .fixed, .items = taken });
    return .{ .object = l.object };
}

/// A list that follows the tree under `top`, which the caller holds. Takes over the text in `what`.
pub fn live(w: *World, top: NodeId, what: What) Error!*js.Object {
    const id: bind.Id = switch (what) {
        .child_nodes => .NodeList,
        .label_of => .NodeList,
        .form_named => .RadioNodeList,
        .controls => .HTMLFormControlsCollection,
        .options => .HTMLOptionsCollection,
        else => .HTMLCollection,
    };
    return (try bind.makeAs(List, w, id, .{ .world = w, .top = top, .what = what })).object;
}

/// The list that is the same object each time.
pub fn kept(w: *World, id: NodeId, slot: world.Wrap.Extra, what: What) Error!Value {
    const x = try w.wrap(id);
    if (x.extra.get(slot)) |o| return .{ .object = o };
    const o = try live(w, id, what);
    x.extra.set(slot, o);
    return .{ .object = o };
}

fn length(rt: *js.Runtime, c: *const js.Call) Error!Value {
    return bind.number((try (try bind.self(List, rt, c)).update()).len);
}

fn item(rt: *js.Runtime, c: *const js.Call) Error!Value {
    const l = try bind.self(List, rt, c);
    try bind.need(rt, c, 1);
    return try l.at(try rt.toUint32(c.args[0])) orelse .null;
}

fn namedItem(rt: *js.Runtime, c: *const js.Call) Error!Value {
    const l = try bind.self(List, rt, c);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    return l.answer(try l.byName(t.s) orelse return .null, t.s);
}

/// `getElementsByTagName` and `getElementsByClassName`.
fn search(rt: *js.Runtime, c: *const js.Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try node.this(rt, c);
    try bind.need(rt, c, 1);
    const by_ns = c.native().magic == 2;
    if (by_ns) try bind.need(rt, c, 2);
    const t: bind.Text = if (by_ns) try bind.textOrEmpty(rt, c.args[0]) else try bind.text(rt, c.args[0]);
    defer t.deinit();
    if (by_ns) {
        const name = try bind.text(rt, c.args[1]);
        defer name.deinit();
        if (std.mem.indexOfScalar(u8, name.s, '\n') != null) return fixed(w, &.{});
        return .{ .object = try live(w, id, .{ .tag_ns = try std.mem.concat(w.a, u8, &.{ name.s, "\n", t.s }) }) };
    }
    const s = try w.a.dupe(u8, t.s);
    return .{ .object = try live(w, id, if (c.native().magic == 0) .{ .tag = s } else .{ .class = s }) };
}

const ParentGet = enum { children, childElementCount, firstElementChild, lastElementChild, previousElementSibling, nextElementSibling };

fn parentGet(rt: *js.Runtime, c: *const js.Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try node.this(rt, c);
    const n = d.get(id);
    const what: ParentGet = @enumFromInt(c.native().magic);
    if (what == .children) return kept(w, id, .children, .children);
    const back = what == .lastElementChild or what == .previousElementSibling;
    var count: usize = 0;
    var x = switch (what) {
        .firstElementChild, .childElementCount => n.first,
        .lastElementChild => n.last,
        .previousElementSibling => n.prev,
        .nextElementSibling => n.next,
        .children => unreachable,
    };
    while (x != dom.none) : (x = if (back) d.get(x).prev else d.get(x).next) {
        try rt.tick(1);
        if (d.get(x).kind != .element) continue;
        if (what != .childElementCount) return w.value(x);
        count += 1;
    }
    return if (what == .childElementCount) bind.number(count) else .null;
}

pub fn childNodes(rt: *js.Runtime, c: *const js.Call) Error!Value {
    return kept(bind.ofRuntime(rt), try node.this(rt, c), .child_nodes, .child_nodes);
}

fn attribute(comptime g: ParentGet) bind.Attribute {
    return .{ .name = @tagName(g), .get = parentGet, .magic = @intFromEnum(g) };
}

pub const parent_attributes = [_]bind.Attribute{ attribute(.children), attribute(.childElementCount), attribute(.firstElementChild), attribute(.lastElementChild) };
pub const sibling_attributes = [_]bind.Attribute{ attribute(.previousElementSibling), attribute(.nextElementSibling) };
pub const search_methods = [_]bind.Method{
    .{ .name = "getElementsByTagName", .f = search, .len = 1, .magic = 0 },
    .{ .name = "getElementsByTagNameNS", .f = search, .len = 2, .magic = 2 },
    .{ .name = "getElementsByClassName", .f = search, .len = 1, .magic = 1 },
};

pub const interfaces = [_]bind.Interface{
    .{ .id = .NodeList, .attributes = &.{.{ .name = "length", .get = length }}, .methods = &.{.{ .name = "item", .f = item, .len = 1 }}, .list = .full },
    .{
        .id = .HTMLCollection,
        .attributes = &.{.{ .name = "length", .get = length }},
        .methods = &.{ .{ .name = "item", .f = item, .len = 1 }, .{ .name = "namedItem", .f = namedItem, .len = 1 } },
        .list = .iterable,
    },
    .{ .id = .RadioNodeList, .parent = .NodeList, .attributes = &.{.{ .name = "value", .get = radioValue, .set = radioValue, .set_magic = 1 }} },
    .{ .id = .HTMLFormControlsCollection, .parent = .HTMLCollection },
    .{ .id = .HTMLOptionsCollection, .parent = .HTMLCollection, .attributes = &forms.options_attributes, .methods = &forms.options_methods },
};
