//! What single HTML elements can do beyond their attributes.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const console = @import("console.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const input = @import("input.zig");
const node = @import("node.zig");
const reflect = @import("reflect.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;

// ---- dialog --------------------------------------------------------------------------------------------

const Dialog = enum { show, showModal, close, returnValue };

fn dialog(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const open = w.doc.attr(id, "open") != null;
    switch (@as(Dialog, @fromBackingInt(@intCast(c.native().magic)))) {
        .show, .showModal => |how| {
            if (open) return if (how == .show) .undefined else exception.throw(w, .InvalidStateError, "The dialog is already open", .{});
            if (how == .showModal and !w.doc.isConnected(id)) return exception.throw(w, .InvalidStateError, "The dialog is not in a document", .{});
            try element.setAttr(w, id, .none, "open", "");
            (try node.grow(w, w.doc.control(id))).modal = how == .showModal;
        },
        .close => {
            const v = try bind.optionalText(rt, c.arg(0));
            defer if (v) |x| x.deinit();
            try close(w, id, if (v) |x| x.s else null);
        },
        .returnValue => return bind.string(rt, w.doc.liveValue(id) orelse ""),
    }
    return .undefined;
}

fn setReturnValue(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try node.grow(w, w.doc.setControlValue(id, t.s));
    return .undefined;
}

fn close(w: *World, id: NodeId, value: ?[]const u8) Error!void {
    if (w.doc.attr(id, "open") == null) return;
    try element.removeAttr(w, id, .none, "open");
    if (value) |v| try node.grow(w, w.doc.setControlValue(id, v));
    try w.loop.post(w, .{ .run = closed, .a = try w.value(id) });
}

fn closed(w: *World, target: Value, _: Value) Error!void {
    _ = try events.dispatch(w, try events.create(w, .Event, "close", .{}), target.object);
}

/// A form with `method=dialog` closes the dialog around it, with the value of its button.
pub fn closeDialogOf(w: *World, form: NodeId, submitter: NodeId) Error!void {
    var at = form;
    while (at != none and !w.doc.isHtml(at, .dialog)) at = w.doc.get(at).parent;
    if (at == none) return;
    if (submitter == none) return close(w, at, null);
    const v = try forms.valueOf(w, submitter);
    defer w.a.free(v);
    try close(w, at, v);
}

/// Close the open dialog that was opened last, as Escape does.
pub fn escape(w: *World) Error!bool {
    const d = w.doc;
    var last: NodeId = none;
    var c = d.nextInTree(dom.Document.root, dom.Document.root);
    while (c != none) : (c = d.nextInTree(c, dom.Document.root)) if (d.isHtml(c, .dialog) and d.attr(c, "open") != null) if (d.controls.get(c)) |x| if (x.modal) {
        last = c;
    };
    if (last == none) return false;
    _ = try w.pin(last);
    const e = try events.create(w, .Event, "cancel", .{ .cancelable = true });
    if (try events.dispatch(w, e, (try w.wrap(last)).base.object)) try close(w, last, null);
    return true;
}

// ---- details ----------------------------------------------------------------------------------------------

/// The first `summary` of a `details`, which opens and closes it.
pub fn isSummary(d: *const dom.Document, id: NodeId) bool {
    const p = d.get(id).parent;
    if (!d.isHtml(p, .details)) return false;
    var c = d.get(p).first;
    while (c != none and !d.isHtml(c, .summary)) c = d.get(c).next;
    return c == id;
}

pub fn toggle(w: *World, details: NodeId) Error!void {
    if (w.doc.attr(details, "open") != null) try element.removeAttr(w, details, .none, "open") else try element.setAttr(w, details, .none, "open", "");
}

/// A `details` whose event is still to come.
pub const Toggle = struct { id: dom.Ref, was_open: bool, serial: u32 };

/// The `open` attribute came or went. One event tells of all that happens before it.
pub fn openChanged(w: *World, details: NodeId, open: bool) Error!void {
    const r = w.doc.ref(details);
    w.toggle_serial +%= 1;
    const x = for (w.toggles.items) |*t| {
        if (std.meta.eql(t.id, r)) break t;
    } else blk: {
        const new = try w.toggles.addOne(w.a);
        new.* = .{ .id = r, .was_open = !open, .serial = 0 };
        break :blk new;
    };
    x.serial = w.toggle_serial;
    try w.loop.post(w, .{ .run = toggled, .a = try w.value(details), .b = bind.number(x.serial) });
}

fn toggled(w: *World, target: Value, serial: Value) Error!void {
    const i = for (w.toggles.items, 0..) |t, i| {
        if (@as(f64, @floatFromInt(t.serial)) == serial.number) break i;
    } else return;
    const x = w.toggles.orderedRemove(i);
    const states = [2][]const u8{ "closed", "open" };
    const now = w.doc.attr(bind.cast(@import("world.zig").Wrap, target).?.id, "open") != null;
    const e = try events.create(w, .ToggleEvent, "toggle", .{});
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    try w.rt.heap.root(&e.object.cell);
    e.set(.ToggleEvent, "oldState", try bind.name_(w.rt, states[@intFromBool(x.was_open)]));
    e.set(.ToggleEvent, "newState", try bind.name_(w.rt, states[@intFromBool(now)]));
    _ = try events.dispatch(w, e, target.object);
}

// ---- every element ------------------------------------------------------------------------------------------

const Act = enum { click, focus, blur };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const d = w.doc;
    switch (@as(Act, @fromBackingInt(@intCast(c.native().magic)))) {
        .click => {
            // A click handler that clicks its own element would never end.
            const x = try w.wrap(id);
            if (x.clicking) return .undefined;
            x.clicking = true;
            defer x.clicking = false;
            try input.clickByScript(w, id);
        },
        .focus => {
            const to = try input.focusTarget(w, id);
            if (to == none) return .undefined;
            try input.focus(w, to);
            if (!try bind.flag(rt, c.arg(0), "preventScroll")) try geometry.reveal(w, to);
        },
        .blur => if (d.deref(d.focus) == id) try input.focus(w, none),
    }
    return .undefined;
}

fn tabIndex(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    if (w.doc.attr(id, "tabindex")) |t| if (reflect.integer(t)) |n| return bind.number(n);
    const n = w.doc.get(id);
    const zero = n.ns == .html and switch (n.tag) {
        .a, .area => w.doc.attr(id, "href") != null,
        .button, .input, .select, .textarea, .iframe => true,
        .summary => isSummary(w.doc, id),
        else => false,
    };
    return bind.number(@as(i32, if (zero) 0 else -1));
}

fn setTabIndex(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    var buf: [16]u8 = undefined;
    try element.setAttr(w, id, .none, "tabindex", std.fmt.bufPrint(&buf, "{d}", .{try bind.long(rt, c.arg(0))}) catch unreachable); // zig-lens-ignore: CATCH-UNREACHABLE an i32 has at most 11 characters
    return .undefined;
}

/// Booleans written as "true" and "false".
const words = [_]struct { []const u8, []const u8, bool }{ .{ "draggable", "draggable", false }, .{ "spellcheck", "spellcheck", true }, .{ "translate", "translate", true }, .{ "isContentEditable", "contenteditable", false } };

fn word(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const x = words[c.native().magic];
    if (std.mem.eql(u8, x[0], "translate")) {
        var at = id;
        while (at != none) : (at = w.doc.get(at).parent) {
            try rt.tick(1);
            if (w.doc.get(at).kind != .element or w.doc.get(at).ns != .html) continue;
            const v = w.doc.attr(at, "translate") orelse continue;
            if (v.len == 0 or std.ascii.eqlIgnoreCase(v, "yes")) return bind.boolean(true);
            if (std.ascii.eqlIgnoreCase(v, "no")) return bind.boolean(false);
        }
        return bind.boolean(true);
    }
    const v = w.doc.attr(id, x[1]) orelse return bind.boolean(x[2] or c.native().magic == 0 and (w.doc.isHtml(id, .img) or w.doc.isHtml(id, .a) and w.doc.attr(id, "href") != null));
    return bind.boolean(!std.ascii.eqlIgnoreCase(v, "false") and !std.ascii.eqlIgnoreCase(v, "no"));
}

fn setWord(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const on = rt.toBoolean(c.arg(0));
    const i = c.native().magic;
    try element.setAttr(w, id, .none, words[i][1], if (std.mem.eql(u8, words[i][0], "translate")) (if (on) "yes" else "no") else if (on) "true" else "false");
    return .undefined;
}

/// HTML §3.2.7, "the innerText getter": the text as it is laid out, by the elements' own display.
fn innerText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const d = w.doc;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    const v = w.view;
    if (v) |x| _ = try x.fresh();
    if (v == null or !d.isConnected(id) or !v.?.isShown(id)) {
        const s = try d.textContent(id, w.a);
        defer w.a.free(s);
        return bind.string(rt, s);
    }
    var t: Text = .{ .w = w, .out = &out };
    var at = d.get(id).first;
    // Walks without recursion: a script chooses how deep a tree is.
    while (at != none) {
        try rt.tick(1);
        const n = d.get(at);
        const deeper = n.kind == .element and try t.enter(at) and n.first != none;
        if (n.kind == .text) try t.text(at);
        if (deeper) {
            at = n.first;
            continue;
        }
        if (n.kind == .element) t.leave(at);
        while (at != id and d.get(at).next == none) {
            at = d.get(at).parent;
            if (at == id) break;
            t.leave(at);
        }
        at = if (at == id) none else d.get(at).next;
    }
    return bind.string(rt, out.items);
}

/// SVG 2 §3.4 and Appendix G, what is only there to be referred to.
const never_rendered = std.StaticStringMap(void).initComptime(.{
    .{"clipPath"}, .{"defs"},           .{"desc"},   .{"linearGradient"}, .{"marker"}, .{"mask"},   .{"metadata"},
    .{"pattern"},  .{"radialGradient"}, .{"script"}, .{"stop"},           .{"style"},  .{"symbol"}, .{"title"},
});

const Text = struct {
    w: *World,
    out: *std.ArrayList(u8),
    /// Line breaks wanted before the next text.
    breaks: u8 = 0,
    space: bool = false,

    fn styleOf(t: *Text, id: NodeId) Error!?*const @import("../css/style.zig").Style {
        return t.w.view.?.styleOf(id);
    }

    fn want(t: *Text, n: u8) void {
        if (t.out.items.len > 0) t.breaks = @max(t.breaks, n);
        t.space = false;
    }

    fn isBlock(t: *Text, id: NodeId) Error!bool {
        const s = try t.styleOf(id) orelse return false;
        return switch (s.display) {
            .@"inline", .inline_block, .inline_flex, .inline_grid, .inline_table, .contents, .table_cell, .none => false,
            else => true,
        };
    }

    fn enter(t: *Text, id: NodeId) Error!bool {
        const s = try t.styleOf(id) orelse return false;
        const d = t.w.doc;
        const n = d.get(id);
        if (s.display == .none or n.ns == .svg and never_rendered.has(n.data)) return false;
        if (d.isHtml(id, .br)) {
            t.space = false;
            try t.flush();
            try t.out.append(t.w.a, '\n');
            return false;
        }
        if (s.display == .table_cell and d.get(id).prev != none and t.out.items.len > 0 and t.breaks == 0) try t.out.append(t.w.a, '\t');
        if (try t.isBlock(id)) t.want(if (d.isHtml(id, .p)) 2 else 1);
        return true;
    }

    fn leave(t: *Text, id: NodeId) void {
        if (t.isBlock(id) catch false) t.want(if (t.w.doc.isHtml(id, .p)) 2 else 1);
    }

    fn flush(t: *Text) Error!void {
        while (t.breaks > 0) : (t.breaks -= 1) try t.out.append(t.w.a, '\n');
        if (t.space) try t.out.append(t.w.a, ' ');
        t.space = false;
    }

    fn text(t: *Text, id: NodeId) Error!void {
        const d = t.w.doc;
        const s = try t.styleOf(d.get(id).parent) orelse return;
        if (s.visibility != .visible) return;
        const keep = s.white_space == .pre or s.white_space == .pre_wrap or s.white_space == .break_spaces;
        for (d.get(id).data) |b| {
            if (!keep and std.ascii.isWhitespace(b)) {
                if (b == '\n' and s.white_space == .pre_line) {
                    t.space = false;
                    try t.flush();
                    try t.out.append(t.w.a, '\n');
                    continue;
                }
                const o = t.out.items;
                if (o.len > 0 and o[o.len - 1] != '\n' and o[o.len - 1] != '\t' and t.breaks == 0) t.space = true;
                continue;
            }
            try t.flush();
            try t.out.append(t.w.a, switch (s.text_transform) {
                .uppercase => std.ascii.toUpper(b),
                .lowercase => std.ascii.toLower(b),
                else => b,
            });
        }
    }
};

fn setInnerText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try node.replaceAll(w, id, try rendered(w, t.s));
    return .undefined;
}

/// HTML §3.2.7, the setter of `outerText`.
fn setOuterText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    const parent = d.get(id).parent;
    if (parent == none) return exception.throw(w, .NoModificationAllowedError, "The element has no parent", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const prev = d.get(id).prev;
    const next = d.get(id).next;
    for ([_]NodeId{ parent, prev, next }) |x| if (x != none) {
        _ = try w.pin(x);
    };
    const f = try rendered(w, t.s);
    if (d.get(f).first == none) try node.insert(w, f, try node.grow(w, d.createData(.text, "")), none);
    try node.replace(w, parent, id, f);
    if (next != none and d.get(next).prev != none) try node.join(w, d.get(next).prev);
    if (prev != none) try node.join(w, prev);
    return .undefined;
}

/// Text with a `br` for each line break, in a fragment. Pinned.
fn rendered(w: *World, s: []const u8) Error!NodeId {
    const f = try w.pin(try node.grow(w, w.doc.create(.{ .kind = .fragment })));
    var rest = s;
    while (rest.len > 0) {
        const at = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
        if (at > 0) try node.insert(w, f, try node.grow(w, w.doc.createData(.text, rest[0..at])), none);
        if (at == rest.len) break;
        try node.insert(w, f, try node.grow(w, w.doc.createElement(.html, "br")), none);
        rest = rest[at + @as(usize, if (std.mem.startsWith(u8, rest[at..], "\r\n")) 2 else 1) ..];
    }
    return f;
}

pub const for_elements = blk: {
    var out: [words.len]bind.Attribute = undefined;
    for (words, 0..) |x, i| out[i] = .{ .name = x[0], .get = word, .set = if (std.mem.eql(u8, x[0], "isContentEditable")) null else setWord, .magic = i };
    const all = out;
    break :blk all ++ [_]bind.Attribute{ .{ .name = "innerText", .get = innerText, .set = setInnerText }, .{ .name = "outerText", .get = innerText, .set = setOuterText } };
};

/// Of HTML and SVG elements alike.
pub const for_all = [_]bind.Attribute{.{ .name = "tabIndex", .get = tabIndex, .set = setTabIndex }};
pub const methods_for_all = [_]bind.Method{ .{ .name = "focus", .f = act, .magic = @backingInt(Act.focus) }, .{ .name = "blur", .f = act, .magic = @backingInt(Act.blur) } };
pub const methods_for_elements = [_]bind.Method{.{ .name = "click", .f = act, .magic = @backingInt(Act.click) }};

// ---- text -----------------------------------------------------------------------------------------------------

fn textOf(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try w.doc.textContent(try element.this(rt, c), w.a);
    defer w.a.free(s);
    return bind.string(rt, s);
}

fn ownTextOf(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try @import("loader.zig").ownText(w, try element.this(rt, c));
    defer w.a.free(s);
    return bind.string(rt, s);
}

fn setText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const s = if (t.s.len > 0) try w.pin(try node.grow(w, w.doc.createData(.text, t.s))) else none;
    try node.replaceAll(w, id, s);
    return .undefined;
}

fn templateContent(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    _ = try node.inertOf(w, try node.documentOf(w, id));
    return w.value(w.doc.get(id).content);
}

// ---- pictures ----------------------------------------------------------------------------------------------------

const Img = enum { naturalWidth, naturalHeight, width, height, complete, currentSrc, x, y };

fn img(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const what: Img = @fromBackingInt(@intCast(c.native().magic));
    const v = w.view orelse return bind.number(0);
    _ = try v.fresh();
    const picture = v.pictureOf(id);
    switch (what) {
        .naturalWidth => return bind.number(@as(f64, if (picture) |p| p.size()[0] else 0)),
        .naturalHeight => return bind.number(@as(f64, if (picture) |p| p.size()[1] else 0)),
        .width, .height => {
            if (v.isShown(id)) {
                const r = v.flatOf(id);
                return bind.number(@round(@as(f64, if (what == .width) r.w else r.h)));
            }
            return bind.number(reflect.integer(w.doc.attr(id, @tagName(what)) orelse "") orelse if (picture) |p| @as(i32, @intFromFloat(@min(1e6, p.size()[@intFromBool(what == .height)]))) else 0);
        },
        .x, .y => {
            const r = v.flatOf(id);
            return bind.number(@as(f64, if (what == .x) r.x else r.y));
        },
        .complete => return bind.boolean(w.doc.get(id).script.started or w.doc.attr(id, "src") == null),
        .currentSrc => {
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            const u = try reflect.resolve(w, arena.allocator(), w.doc.attr(id, "src") orelse return bind.string(rt, "")) orelse return bind.string(rt, "");
            return bind.string(rt, try u.toString(arena.allocator()));
        },
    }
}

fn setSide(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    var buf: [16]u8 = undefined;
    const n = @max(0, try bind.long(rt, c.arg(0)));
    try element.setAttr(w, id, .none, @tagName(@as(Img, @fromBackingInt(@intCast(c.native().magic)))), std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable); // zig-lens-ignore: CATCH-UNREACHABLE an i32 has at most 11 characters
    return .undefined;
}

fn settled(rt: *Runtime, _: *const Call) Error!Value {
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    try js.promise.resolvePromise(rt, p, .undefined);
    return .{ .object = p };
}

/// `new Image(width, height)` and `new Option(text, value, defaultSelected, selected)`.
fn named(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (c.new_target == null) return rt.throwType("Please use the 'new' operator, this DOM object constructor cannot be called as a function", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const option = c.native().magic == 1;
    const id = try w.pin(try node.grow(w, w.doc.createElement(.html, if (option) "option" else "img")));
    for ([_][]const u8{ if (option) "" else "width", if (option) "value" else "height" }, 0..) |n, i| {
        if (c.arg(@intCast(i)) == .undefined) continue;
        const t = try bind.text(rt, c.args[i]);
        defer t.deinit();
        if (n.len > 0) try element.setAttr(w, id, .none, n, t.s) else if (t.s.len > 0) try node.insert(w, id, try node.grow(w, w.doc.createData(.text, t.s)), none);
    }
    if (option and rt.toBoolean(c.arg(2))) try element.setAttr(w, id, .none, "selected", "");
    if (option) (try node.grow(w, w.doc.control(id))).checked = rt.toBoolean(c.arg(3));
    return w.value(id);
}

pub fn installNamed(w: *World) Error!void {
    const rt = w.rt;
    for ([_][]const u8{ "Image", "Option" }, [_]bind.Id{ .HTMLImageElement, .HTMLOptionElement }, 0..) |n, id, i| {
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        const f = try js.function.newNative(rt, named, n, 0, @intCast(i), &.{});
        f.flags.constructor = true;
        try f.put(rt, rt.key(.prototype), .{ .object = w.protos.get(id).? }, .none);
        try rt.realm.global.put(rt, try bind.keyOf(rt, n), .{ .object = f }, .hidden);
    }
}

// ---- what is not here: sound, films and drawing --------------------------------------------------------------------

const Media = enum { paused, ended, seeking, muted, volume, currentTime, duration, playbackRate, readyState, networkState, @"error", videoWidth, videoHeight };

fn media(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    return switch (@as(Media, @fromBackingInt(@intCast(c.native().magic)))) {
        .paused => .{ .bool = true },
        .ended, .seeking => .{ .bool = false },
        .muted => bind.boolean(w.doc.attr(id, "muted") != null),
        .volume, .playbackRate => bind.number(1),
        .duration => bind.number(std.math.nan(f64)),
        .currentTime, .readyState, .networkState, .videoWidth, .videoHeight => bind.number(0),
        .@"error" => .null,
    };
}

fn ignored(_: *Runtime, _: *const Call) Error!Value {
    return .undefined;
}

fn play(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    try js.promise.rejectPromise(rt, p, try exception.create(w, .NotSupportedError, "Sound and video are not supported"));
    return .{ .object = p };
}

fn cannotPlay(rt: *Runtime, _: *const Call) Error!Value {
    return bind.string(rt, "");
}

/// Null is how a canvas says that a kind of drawing is not there.
fn getContext(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (!w.told_canvas) {
        w.told_canvas = true;
        try console.line(w, .warn, "Canvas not drawn: getContext() is not supported", 0);
    }
    return .null;
}

// ---- tables --------------------------------------------------------------------------------------------------------------

fn isRow(d: *const dom.Document, top: NodeId, id: NodeId) bool {
    if (!d.isHtml(id, .tr)) return false;
    const p = d.get(id).parent;
    return p == top or isSection(d, top, p);
}
fn isSection(d: *const dom.Document, top: NodeId, id: NodeId) bool {
    return (d.isHtml(id, .thead) or d.isHtml(id, .tbody) or d.isHtml(id, .tfoot)) and d.get(id).parent == top;
}
fn isBody(d: *const dom.Document, top: NodeId, id: NodeId) bool {
    return d.isHtml(id, .tbody) and d.get(id).parent == top;
}
fn isCell(d: *const dom.Document, top: NodeId, id: NodeId) bool {
    return (d.isHtml(id, .td) or d.isHtml(id, .th)) and d.get(id).parent == top;
}

const Table = enum { rows, tBodies, tHead, tFoot, caption, cells, rowIndex, sectionRowIndex, cellIndex };

fn table(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    switch (@as(Table, @fromBackingInt(@intCast(c.native().magic)))) {
        .rows => return collection.kept(w, id, .rows, .{ .where = isRow }),
        .tBodies => return collection.kept(w, id, .bodies, .{ .where = isBody }),
        .cells => return collection.kept(w, id, .rows, .{ .where = isCell }),
        .tHead, .tFoot, .caption => |what| {
            var x = d.get(id).first;
            while (x != none and !d.isHtml(x, switch (what) {
                .tHead => .thead,
                .tFoot => .tfoot,
                else => .caption,
            })) x = d.get(x).next;
            return w.value(x);
        },
        .rowIndex => {
            var top = d.get(id).parent;
            if (d.isHtml(top, .thead) or d.isHtml(top, .tbody) or d.isHtml(top, .tfoot)) top = d.get(top).parent;
            return if (d.isHtml(top, .table)) place(w, top, id, isRow) else bind.number(-1);
        },
        .sectionRowIndex => return if (d.get(id).parent == none) bind.number(-1) else place(w, d.get(id).parent, id, isRow),
        .cellIndex => return if (d.get(id).parent == none) bind.number(-1) else place(w, d.get(id).parent, id, isCell),
    }
}

fn place(w: *World, top: NodeId, id: NodeId, comptime f: fn (*const dom.Document, NodeId, NodeId) bool) Error!Value {
    var n: i32 = 0;
    var x = w.doc.nextInTree(top, top);
    while (x != none) : (x = w.doc.nextInTree(x, top)) {
        try w.rt.tick(1);
        if (x == id) return bind.number(n);
        if (f(w.doc, top, x)) n += 1;
    }
    return bind.number(-1);
}

const Edit = enum { insertRow, deleteRow, insertCell, deleteCell };

fn editTable(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    const what: Edit = @fromBackingInt(@intCast(c.native().magic));
    const at = if (c.arg(0) == .undefined) -1 else try bind.long(rt, c.arg(0));
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const rows = what == .insertRow or what == .deleteRow;
    const f = if (rows) &isRow else &isCell;
    var n: i32 = 0;
    var found: NodeId = none;
    var last: NodeId = none;
    var x = d.nextInTree(id, id);
    while (x != none) : (x = d.nextInTree(x, id)) {
        try rt.tick(1);
        if (!f(d, id, x)) continue;
        if (n == at) found = x;
        last = x;
        n += 1;
    }
    if (at < -1 or at > n) return exception.throw(w, .IndexSizeError, "The index is not in the allowed range", .{});
    if (what == .deleteRow or what == .deleteCell) {
        const gone = if (at == -1) last else found;
        if (gone == none and at != -1) return exception.throw(w, .IndexSizeError, "The index is not in the allowed range", .{});
        if (gone != none) try node.remove(w, gone);
        return .undefined;
    }
    const new = try w.pin(try node.grow(w, d.createElement(.html, if (rows) "tr" else "td")));
    if (found != none) {
        try node.insert(w, d.get(found).parent, new, found);
    } else if (last != none) {
        try node.insert(w, d.get(last).parent, new, none);
    } else if (d.isHtml(id, .table)) {
        const body = try w.pin(try node.grow(w, d.createElement(.html, "tbody")));
        try node.insert(w, body, new, none);
        try node.insert(w, id, body, none);
    } else try node.insert(w, id, new, none);
    return w.value(new);
}

fn cut(comptime e: Edit) bind.Method {
    return .{ .name = @tagName(e), .f = editTable, .magic = @backingInt(e) };
}
fn col(comptime t: Table) bind.Attribute {
    return .{ .name = @tagName(t), .get = table, .magic = @backingInt(t) };
}

fn meter(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const f = struct {
        fn of(s: ?[]const u8) ?f64 {
            return reflect.double(s orelse return null);
        }
    }.of;
    const v = f(w.doc.attr(id, "value")) orelse return bind.number(@as(f64, if (c.native().magic == 0) 0 else -1));
    const m = f(w.doc.attr(id, "max")) orelse 1;
    const max = if (m > 0) m else 1;
    const x = std.math.clamp(v, 0, max);
    return bind.number(if (c.native().magic == 0) x else x / max);
}

const Gauge = enum { value, min, max, low, high, optimum };

/// HTML §4.10.14: each number is kept between those that come before it.
fn gauge(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const f = struct {
        fn of(d: *const dom.Document, e: NodeId, name: Gauge) ?f64 {
            return reflect.double(d.attr(e, @tagName(name)) orelse return null);
        }
    }.of;
    const min = f(w.doc, id, .min) orelse 0;
    const max = @max(min, f(w.doc, id, .max) orelse 1);
    const low = std.math.clamp(f(w.doc, id, .low) orelse min, min, max);
    return bind.number(switch (@as(Gauge, @fromBackingInt(@intCast(c.native().magic)))) {
        .min => min,
        .max => max,
        .low => low,
        .value => std.math.clamp(f(w.doc, id, .value) orelse 0, min, max),
        .high => std.math.clamp(f(w.doc, id, .high) orelse max, low, max),
        .optimum => std.math.clamp(f(w.doc, id, .optimum) orelse min + (max - min) / 2, min, max),
    });
}

fn setGauge(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.text(rt, bind.number(try bind.finite(rt, c.arg(0))));
    defer t.deinit();
    try element.setAttr(w, id, .none, @tagName(@as(Gauge, @fromBackingInt(@intCast(c.native().magic)))), t.s);
    return .undefined;
}

fn setMeter(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.text(rt, bind.number(try bind.finite(rt, c.arg(0))));
    defer t.deinit();
    try element.setAttr(w, id, .none, "value", t.s);
    return .undefined;
}

fn names(comptime E: type, comptime get: js.NativeFn) []const bind.Attribute {
    var out: [std.enums.values(E).len]bind.Attribute = undefined;
    for (std.enums.values(E), 0..) |x, i| out[i] = .{ .name = @tagName(x), .get = get, .magic = @backingInt(x) };
    const all = out;
    return &all;
}

const text_attribute = [_]bind.Attribute{.{ .name = "text", .get = ownTextOf, .set = setText }};

pub fn attributesOf(comptime id: bind.Id) []const bind.Attribute {
    return switch (id) {
        .HTMLDialogElement => &.{.{ .name = "returnValue", .get = dialog, .set = setReturnValue, .magic = @backingInt(Dialog.returnValue) }},
        .HTMLTemplateElement => &.{.{ .name = "content", .get = templateContent }},
        .HTMLScriptElement, .HTMLTitleElement => &text_attribute,
        .HTMLAnchorElement => &.{.{ .name = "text", .get = textOf, .set = setText }},
        .HTMLImageElement => blk: {
            var out = names(Img, img)[0..].*;
            for (&out) |*a| if (std.mem.eql(u8, a.name, "width") or std.mem.eql(u8, a.name, "height")) {
                a.set = setSide;
            };
            const all = out;
            break :blk &all;
        },
        .HTMLMediaElement => names(Media, media),
        .HTMLTableElement => &.{ col(.rows), col(.tBodies), col(.tHead), col(.tFoot), col(.caption) },
        .HTMLTableSectionElement => &.{col(.rows)},
        .HTMLTableRowElement => &.{ col(.cells), col(.rowIndex), col(.sectionRowIndex) },
        .HTMLTableCellElement => &.{col(.cellIndex)},
        .HTMLMeterElement => blk: {
            var out = names(Gauge, gauge)[0..].*;
            for (&out) |*a| a.set = setGauge;
            const all = out;
            break :blk &all;
        },
        .HTMLProgressElement => &.{ .{ .name = "value", .get = meter, .set = setMeter, .magic = 0 }, .{ .name = "position", .get = meter, .magic = 1 } },
        else => &.{},
    };
}

pub fn methodsOf(comptime id: bind.Id) []const bind.Method {
    return switch (id) {
        .HTMLDialogElement => &.{
            .{ .name = "show", .f = dialog, .magic = @backingInt(Dialog.show) },
            .{ .name = "showModal", .f = dialog, .magic = @backingInt(Dialog.showModal) },
            .{ .name = "close", .f = dialog, .magic = @backingInt(Dialog.close) },
        },
        .HTMLImageElement => &.{.{ .name = "decode", .f = settled }},
        .HTMLMediaElement => &.{ .{ .name = "play", .f = play }, .{ .name = "pause", .f = ignored }, .{ .name = "load", .f = ignored }, .{ .name = "canPlayType", .f = cannotPlay, .len = 1 } },
        .HTMLCanvasElement => &.{.{ .name = "getContext", .f = getContext, .len = 1 }},
        .HTMLTableElement, .HTMLTableSectionElement => &.{ cut(.insertRow), cut(.deleteRow) },
        .HTMLTableRowElement => &.{ cut(.insertCell), cut(.deleteCell) },
        else => &.{},
    };
}
