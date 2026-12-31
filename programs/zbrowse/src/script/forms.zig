//! Form controls: their live value and state, how they are checked and what a form sends.
//! HTML §4.10.

const std = @import("std");
const dom = @import("../html/dom.zig");
const js_regexp = bind.js.regexp;
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const dates = @import("dates.zig");
const values = @import("../css/values.zig");
const element = @import("element.zig");
const blob = @import("blob.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const custom = @import("custom.zig");
const internals = @import("internals.zig");
const node = @import("node.zig");
const reflect = @import("reflect.zig");
const world = @import("world.zig");
const transfer = @import("transfer.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const Document = dom.Document;
const none = dom.none;

pub const InputType = enum {
    hidden, text, search, tel, url, email, password, date, month, week, time, @"datetime-local", number, range, color, checkbox, radio, file, submit, image, reset, button,

    pub fn of(d: *const Document, id: NodeId) InputType {
        var buf: [16]u8 = undefined;
        const s = d.attr(id, "type") orelse return .text;
        if (s.len > buf.len) return .text;
        return std.meta.stringToEnum(InputType, std.ascii.lowerString(&buf, s)) orelse .text;
    }

    /// Typed into, one line of text.
    pub fn isText(t: InputType) bool {
        return switch (t) {
            .text, .search, .tel, .url, .email, .password, .number, .date, .month, .week, .time, .@"datetime-local" => true,
            else => false,
        };
    }

    fn dated(t: InputType) ?dates.Kind {
        return switch (t) {
            .date => .date,
            .month => .month,
            .week => .week,
            .time => .time,
            .@"datetime-local" => .@"datetime-local",
            else => null,
        };
    }

    /// Any text will do, so its length and pattern can be asked for.
    pub fn isFree(t: InputType) bool {
        return switch (t) {
            .text, .search, .tel, .url, .email, .password => true,
            else => false,
        };
    }

    fn hasOwnValue(t: InputType) bool {
        return t.isText() or t == .range or t == .color;
    }
};

pub fn isInput(d: *const Document, id: NodeId, t: InputType) bool {
    return d.isHtml(id, .input) and InputType.of(d, id) == t;
}

/// A control that takes typed text.
pub fn isEditable(d: *const Document, id: NodeId) bool {
    if (d.isHtml(id, .textarea)) return true;
    return d.isHtml(id, .input) and InputType.of(d, id).isText();
}

pub fn isListed(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    if (n.kind != .element or n.ns != .html) return false;
    return switch (n.tag) {
        .button, .fieldset, .output, .select, .textarea, .object => true,
        .input => InputType.of(d, id) != .image,
        else => if (d.associated.count() == 0) false else if (d.associated.get(id)) |x| x.ready else false,
    };
}

/// The form a control belongs to, or `none`.
pub fn formOf(d: *const Document, id: NodeId) NodeId {
    // In a tree that is not in a document the attribute does not count.
    if (d.attr(id, "form")) |want| if (d.get(d.outermost(id)).kind == .document) {
        if (want.len == 0) return none;
        var top = id;
        while (d.get(top).parent != none) : (d.walked()) top = d.get(top).parent;
        var c = d.nextInTree(top, top);
        while (c != none) : (c = d.nextInTree(c, top)) if (d.get(c).kind == .element) if (d.attr(c, "id")) |x| if (std.mem.eql(u8, x, want))
            return if (d.isHtml(c, .form)) c else none;
        return none;
    };
    if (d.owners.get(id)) |f| return f;
    var at = d.get(id).parent;
    while (at != none) : (at = d.get(at).parent) {
        if (d.isHtml(at, .form)) return at;
        d.walked();
    }
    return none;
}

/// `id` is about to be taken out of its parent. A control the parser gave to a form stays with it
/// only while both are in one tree.
pub fn leaving(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    if (d.owners.count() > 0) try disown(w, id);
    if (w.cleared_select) try offer(w, listAround(d, d.get(id).parent));
    // The text a textarea starts with is what is in it.
    const parent = d.get(id).parent;
    if (parent != none and d.isHtml(parent, .textarea) and d.liveValue(parent) == null) if (d.controls.getPtr(parent)) |c| {
        c.selection = .{ 0, 0 };
    };
}

/// Forget the parser's forms of controls that part from them when `top` goes.
fn disown(w: *World, top: NodeId) Error!void {
    const d = w.doc;
    var going: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
    defer going.deinit(w.a);
    var with_form = false;
    var x = top;
    while (x != none) : (x = d.nextInTree(x, top)) {
        try w.rt.tick(1);
        try w.worked();
        const is_form = d.isHtml(x, .form);
        if (!is_form and !d.owners.contains(x)) continue;
        with_form = with_form or is_form;
        try going.put(w.a, x, {});
    }
    if (with_form) {
        try w.rt.tick(d.owners.count());
        var it = d.owners.iterator();
        while (it.next()) |e| if (going.contains(e.key_ptr.*) != going.contains(e.value_ptr.*)) d.owners.removeByPtr(e.key_ptr);
        return;
    }
    // Without a form each control among them goes alone.
    var it = going.keyIterator();
    while (it.next()) |k| _ = d.owners.remove(k.*);
}

/// The nodes from `first` to its sibling `last` were put into the tree.
pub fn arrived(w: *World, first: NodeId, last: NodeId) Error!void {
    const d = w.doc;
    const parent = d.get(first).parent;
    const list = listAround(d, parent);
    if (list != none and w.cleared_select) try offer(w, list);
    const connected = d.isConnected(parent);
    const deep = list != none or connected;
    var radios: std.ArrayList(NodeId) = .empty;
    defer radios.deinit(w.a);
    // Of several that come chosen the last one stays so.
    var last_chosen = none;
    var top = first;
    while (top != none) : (top = if (top == last) none else d.get(top).next) {
        var x = top;
        while (x != none) : (x = if (deep) d.nextInTree(x, top) else none) {
            try w.rt.tick(1);
            try w.worked();
            switch (d.get(x).tag) {
                .option => if (list != none and d.isChecked(x) and selectOf(d, x) == list) {
                    last_chosen = x;
                },
                .input => if (isInput(d, x, .radio) and d.isChecked(x) and (connected or formOf(d, x) != none)) try radios.append(w.a, x),
                else => {},
            }
        }
    }
    // They come one after another, so that the last of a group stays on.
    var i = radios.items.len;
    while (i > 0) {
        i -= 1;
        if (d.isChecked(radios.items[i])) try onlyRadio(w, radios.items[i]);
    }
    if (last_chosen != none) try onlyOption(w, list, last_chosen);
}

/// The `select` that `at` is in or is, whatever stands between.
fn listAround(d: *const Document, at_in: NodeId) NodeId {
    var at = at_in;
    while (at != none) : ({ d.walked(); at = d.get(at).parent; }) if (d.isHtml(at, .select)) return at;
    return none;
}

/// An attribute was set or taken away.
pub fn attributeChanged(w: *World, id: NodeId, name: []const u8) Error!void {
    const d = w.doc;
    const n = d.get(id);
    if (n.ns != .html) return;
    const is = std.mem.eql;
    if (is(u8, name, "id") and d.controls.count() > 0) try regroup(w, none);
    if (d.owners.count() > 0 and is(u8, name, "form")) _ = d.owners.remove(id);
    switch (n.tag) {
        .input => {
            const checked = is(u8, name, "checked");
            if (checked) if (d.controls.getPtr(id)) |c| if (!c.dirty) {
                c.checked = null;
            };
            if (checked or is(u8, name, "name") or is(u8, name, "form") or is(u8, name, "type")) if (isInput(d, id, .radio) and d.isChecked(id)) try onlyRadio(w, id);
            if (is(u8, name, "multiple") or is(u8, name, "min") or is(u8, name, "max") or is(u8, name, "step")) if (d.liveValue(id)) |v| {
                const t = InputType.of(d, id);
                if (t != .email and t != .range) return;
                const s = try clean(w, id, t, v);
                defer w.a.free(s);
                if (!is(u8, s, v)) try node.grow(w, d.setControlValue(id, s));
            };
        },
        .option => {
            const list = selectOf(d, id);
            if (is(u8, name, "selected")) {
                if (d.controls.getPtr(id)) |c| if (!c.dirty) {
                    c.checked = null;
                };
                if (list != none and d.isChecked(id)) try onlyOption(w, list, id);
            } else if (is(u8, name, "disabled")) try offer(w, list);
        },
        .optgroup => if (is(u8, name, "disabled")) try offer(w, listAround(d, id)),
        .select => if (is(u8, name, "multiple") and d.attr(id, "multiple") == null) {
            const o = try firstChosen(w, id);
            if (o != none) try onlyOption(w, id, o) else try offer(w, id);
        } else if (is(u8, name, "size")) try offer(w, id),
        else => {},
    }
}

/// Radio buttons that name their form may have come to another one: those in `top`, or with `none`
/// anywhere.
pub fn regroup(w: *World, top: NodeId) Error!void {
    const d = w.doc;
    var list: std.ArrayList(NodeId) = .empty;
    defer list.deinit(w.a);
    try w.rt.tick(d.controls.count() / 8);
    var it = d.controls.keyIterator();
    while (it.next()) |key| {
        const id = key.*;
        try w.worked();
        if (d.get(id).tag != .input or d.attr(id, "form") == null or !isInput(d, id, .radio) or !d.isChecked(id)) continue;
        if (top == none or d.contains(top, id)) try list.append(w.a, id);
    }
    for (list.items) |id| if (d.isChecked(id)) try onlyRadio(w, id);
}

/// The files of a file field.
fn filesOf(w: *World, id: NodeId) []const *js.Object {
    const x = if (id < w.wraps.items.len) w.wraps.items[id] orelse return &.{} else return &.{};
    return bind.cast(transfer.Files, .{ .object = x.extra.get(.files) orelse return &.{} }).?.list.items;
}

fn firstChosen(w: *World, select: NodeId) Error!NodeId {
    const d = w.doc;
    var o = try nextOption(w, select, select);
    while (o != none and !d.isChecked(o)) o = try nextOption(w, select, o);
    return o;
}

/// A list that shows one line shows its first option again, even if a script had chosen none.
fn offer(w: *World, select: NodeId) Error!void {
    if (select == none or !w.cleared_select) return;
    const d = w.doc;
    var o = try nextOption(w, select, select);
    while (o != none) : (o = try nextOption(w, select, o)) {
        try w.rt.tick(1);
        if (d.controls.getPtr(o)) |c| c.indeterminate = false;
    }
    w.version += 1;
}

/// In a list with one choice the others go when `option` is chosen.
fn onlyOption(w: *World, select: NodeId, option: NodeId) Error!void {
    const d = w.doc;
    if (d.attr(select, "multiple") != null) return;
    var o = try nextOption(w, select, select);
    while (o != none) : (o = try nextOption(w, select, o)) {
        try w.rt.tick(1);
        if (o != option and d.isChecked(o)) (try node.grow(w, d.control(o))).checked = false;
    }
    w.version += 1;
}

/// One radio button of a group is on.
fn onlyRadio(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    const all = try group(w, id);
    defer w.a.free(all);
    for (all) |c| if (c != id and d.isChecked(c)) {
        (try node.grow(w, d.control(c))).checked = false;
    };
    w.version += 1;
}

pub fn isDisabled(d: *const Document, id: NodeId) bool {
    return d.isDisabled(id);
}

fn firstChild(d: *const Document, id: NodeId, tag: dom.Tag) NodeId {
    var c = d.get(id).first;
    while (c != none) : ({ d.walked(); c = d.get(c).next; }) if (d.isHtml(c, tag)) return c;
    return none;
}

// ---- values ---------------------------------------------------------------------------------------------

/// The value a script or a form sees. Owned by the caller, from `w.a`.
pub fn valueOf(w: *World, id: NodeId) Error![]u8 {
    const v = try typedOf(w, id);
    const d = w.doc;
    if (d.get(id).tag != .input or d.liveValue(id) == null) return v;
    const t = InputType.of(d, id);
    if (t != .number and t != .email and t != .url) return v;
    defer w.a.free(v);
    // What stands in the field may be a number in the making.
    const end = v.len - @intFromBool(t == .number and std.mem.endsWith(u8, v, "."));
    return clean(w, id, t, v[0..end]);
}

/// What stands in a field, which for some kinds is not yet a value. Owned by the caller, from `w.a`.
pub fn typedOf(w: *World, id: NodeId) Error![]u8 {
    const d = w.doc;
    switch (d.get(id).tag) {
        .input => {
            const t = InputType.of(d, id);
            if (t == .file) {
                const list = filesOf(w, id);
                return if (list.len == 0) w.a.dupe(u8, "") else std.mem.concat(w.a, u8, &.{ "C:\\fakepath\\", bind.cast(blob.Blob, .{ .object = list[0] }).?.name.? });
            }
            const own = d.attr(id, "value");
            if (!t.hasOwnValue()) return w.a.dupe(u8, own orelse if (t == .checkbox or t == .radio) "on" else "");
            if (d.liveValue(id)) |v| return w.a.dupe(u8, v);
            return clean(w, id, t, own orelse "");
        },
        .textarea => {
            if (d.liveValue(id)) |v| return w.a.dupe(u8, v);
            const s = try @import("loader.zig").ownText(w, id);
            defer w.a.free(s);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(w.a);
            try oneBreak(w, &out, s);
            return out.toOwnedSlice(w.a);
        },
        .select => {
            const o = try selectedOption(w, id);
            return if (o == none) w.a.dupe(u8, "") else optionValue(w, o);
        },
        .option => return optionValue(w, id),
        .output => return d.textContent(id, w.a),
        else => return w.a.dupe(u8, d.attr(id, "value") orelse ""),
    }
}

/// The number a value stands for, in milliseconds for dates.
fn numberOf(t: InputType, s: []const u8) ?f64 {
    if (t.dated()) |k| return dates.parse(k, s);
    return if (t == .number or t == .range) floatOf(s) else null;
}

fn numberAt(d: *const Document, id: NodeId, t: InputType, name: []const u8) ?f64 {
    return numberOf(t, d.attr(id, name) orelse return null);
}

/// The value for a number, empty when there is none. Owned by the caller.
fn written(w: *World, t: InputType, x: f64) Error![]u8 {
    if (t.dated()) |k| {
        var buf: [40]u8 = undefined;
        return w.a.dupe(u8, dates.write(&buf, k, x) orelse "");
    }
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    const s = try bind.text(w.rt, bind.number(x));
    defer s.deinit();
    return w.a.dupe(u8, s.s);
}

const Limits = struct {
    min: ?f64,
    max: ?f64,
    /// Null when any value will do.
    step: ?f64,
    /// Where steps are counted from.
    from: f64,
    /// Digits after the point that steps can lead to.
    places: u8,

    fn of(d: *const Document, id: NodeId, t: InputType) Limits {
        const day = 86_400_000;
        const scale: f64 = switch (t) {
            .date => day,
            .week => 7 * day,
            .time, .@"datetime-local" => 1000,
            else => 1,
        };
        const usual: f64 = if (t == .time or t == .@"datetime-local") 60 else 1;
        const s = d.attr(id, "step") orelse "";
        const own = floatOf(s) orelse usual;
        const min = numberAt(d, id, t, "min");
        return .{
            .min = min orelse if (t == .range) 0 else null,
            .max = numberAt(d, id, t, "max") orelse if (t == .range) 100 else null,
            .step = if (std.ascii.eqlIgnoreCase(s, "any")) null else scale * if (own > 0) own else usual,
            .from = min orelse numberAt(d, id, t, "value") orelse if (t == .week) dates.week_base else 0,
            .places = @max(placesOf(s), placesOf(d.attr(id, if (min != null) "min" else "value") orelse "")),
        };
    }

    fn placesOf(s: []const u8) u8 {
        const dot = std.mem.indexOfScalar(u8, s, '.') orelse return 0;
        return @intCast(@min(s.len - dot - 1, 15));
    }

    fn fits(l: Limits, x: f64) bool {
        const k = (x - l.from) / (l.step orelse return true);
        return @abs(k - @round(k)) <= 1e-7;
    }

    /// The step at or next to a value, without the noise of binary fractions.
    fn at(l: Limits, x: f64, comptime way: enum { down, near, up }) f64 {
        const size = l.step.?;
        const k = (x - l.from) / size;
        const n = if (@abs(k - @round(k)) <= 1e-7) @round(k) else switch (way) {
            .down => @floor(k),
            .near => @floor(k + 0.5),
            .up => @ceil(k),
        };
        const y = l.from + n * size;
        const p = std.math.pow(f64, 10, @floatFromInt(l.places));
        const z = @round(y * p) / p;
        return if (std.math.isFinite(z)) z else y;
    }
};

/// The value sanitization algorithm of each type.
fn clean(w: *World, id: NodeId, t: InputType, s: []const u8) Error![]u8 {
    if (t.dated()) |k| {
        const x = dates.parse(k, s) orelse return w.a.dupe(u8, "");
        return if (k == .@"datetime-local") written(w, t, x) else w.a.dupe(u8, s);
    }
    switch (t) {
        .number => {
            const ok = s.len > 0 and floatOf(s) != null;
            return w.a.dupe(u8, if (ok) s else "");
        },
        .range => {
            const l: Limits = .of(w.doc, id, t);
            const min = l.min.?;
            const max = @max(min, l.max.?);
            const was = floatOf(s);
            var x = std.math.clamp(was orelse min + (max - min) / 2, min, max);
            if (!l.fits(x)) {
                x = l.at(x, .near);
                if (x > max) x = l.at(max, .down);
                if (x < min) x = l.at(min, .up);
                if (x > max) x = min;
            }
            return if (was == x) w.a.dupe(u8, s) else written(w, t, x);
        },
        .color => {
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            const c = try colorOf(arena.allocator(), s) orelse return w.a.dupe(u8, "#000000");
            return std.fmt.allocPrint(w.a, "#{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b });
        },
        else => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(w.a);
            for (s) |c| if (c != '\n' and c != '\r') try out.append(w.a, c);
            if (t == .email and w.doc.attr(id, "multiple") != null) {
                const all = try out.toOwnedSlice(w.a);
                defer w.a.free(all);
                var it = std.mem.splitScalar(u8, all, ',');
                while (it.next()) |x| {
                    if (out.items.len > 0 or x.ptr != all.ptr) try out.append(w.a, ',');
                    try out.appendSlice(w.a, std.mem.trim(u8, x, blank));
                }
            } else if (t == .url or t == .email) {
                const trimmed = std.mem.trim(u8, out.items, blank);
                std.mem.copyForwards(u8, out.items[0..trimmed.len], trimmed);
                out.shrinkRetainingCapacity(trimmed.len);
            }
            return out.toOwnedSlice(w.a);
        },
    }
}

const blank = " \t\n\x0c\r";

fn colorOf(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}!?values.Color {
    if (s.len > 1000) return null;
    var toks: values.Reader = .{ .toks = try @import("../css/tokenizer.zig").tokenize(a, s) };
    const c = values.parseColor(&toks, false, 0) orelse return null;
    if (toks.next() != null) return null;
    return if (c == .rgba) c.rgba else values.Color.hex(0);
}

/// "Rules for parsing floating-point number values", as strict as a valid number.
pub fn floatOf(s: []const u8) ?f64 {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    const whole = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i - whole;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const from = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == from) return null;
        digits += i - from;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        const from = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == from) return null;
    }
    if (i != s.len) return null;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

/// Set the value as a script or a user does. The text cursor goes to the end.
pub fn setValue(w: *World, id: NodeId, s: []const u8) Error!void {
    const d = w.doc;
    if (d.isHtml(id, .input)) {
        const t = InputType.of(d, id);
        if (t == .file) {
            if (s.len > 0) return exception.throw(w, .InvalidStateError, "This input element accepts a filename, which may only be programmatically set to the empty string", .{});
            if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| x.extra.set(.files, null);
            return;
        }
        if (!t.hasOwnValue()) return element.setAttr(w, id, .none, "value", s);
        const v = try clean(w, id, t, s);
        defer w.a.free(v);
        return store(w, id, v);
    }
    // Line breaks are one character in the value of a text area.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    try oneBreak(w, &out, s);
    return store(w, id, out.items);
}

/// Every line break as one "\n".
/// Every kind of line break as one `\n`.
pub fn oneBreak(w: *World, out: *std.ArrayList(u8), s: []const u8) Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) if (s[i] == '\r') {
        try out.append(w.a, '\n');
        if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
    } else try out.append(w.a, s[i]);
}

fn store(w: *World, id: NodeId, v: []const u8) Error!void {
    const d = w.doc;
    const was = try typedOf(w, id);
    defer w.a.free(was);
    const same = std.mem.eql(u8, was, v);
    if (same and d.liveValue(id) != null) return;
    try node.grow(w, d.setControlValue(id, v));
    const c = try node.grow(w, d.control(id));
    c.typed = false;
    w.version += 1;
    if (same) return;
    const end = units(v);
    c.selection = .{ end, end };
    c.direction = .none;
}

/// An input was of another type until now (HTML §4.10.5, "when an input element's type attribute
/// changes state").
pub fn retyped(w: *World, id: NodeId, was: InputType) Error!void {
    const d = w.doc;
    const now = InputType.of(d, id);
    if (now == was) return;
    if (was.hasOwnValue()) {
        const v = try clean(w, id, was, d.liveValue(id) orelse d.attr(id, "value") orelse "");
        defer w.a.free(v);
        if (now.hasOwnValue()) {
            if (d.liveValue(id) != null) {
                const own = try clean(w, id, now, v);
                defer w.a.free(own);
                try node.grow(w, d.setControlValue(id, own));
            }
        } else {
            if (d.controls.get(id) != null) try node.grow(w, d.setControlValue(id, null));
            if (now != .file and v.len > 0) try element.setAttr(w, id, .none, "value", v);
        }
    }
    if (hasRange(was) or !hasRange(now)) return;
    const c = try node.grow(w, d.control(id));
    c.selection = .{ 0, 0 };
    c.direction = .none;
}

/// "Cloning steps": what was typed and ticked goes along.
pub fn cloned(w: *World, from: NodeId, to: NodeId) Error!void {
    const d = w.doc;
    if (!d.isHtml(from, .input) and !d.isHtml(from, .textarea)) return;
    const c = d.controls.get(from) orelse return;
    if (c.value) |v| try node.grow(w, d.setControlValue(to, v));
    const x = try node.grow(w, d.control(to));
    x.checked = c.checked;
    x.dirty = c.dirty;
    x.indeterminate = c.indeterminate;
    x.typed = c.typed;
    x.secret = c.secret;
}

// ---- options ----------------------------------------------------------------------------------------------

fn isOption(d: *const Document, top: NodeId, id: NodeId) bool {
    return d.isHtml(id, .option) and selectOf(d, id) == top;
}

fn isSelectedOption(w: *World, top: NodeId, id: NodeId) Error!bool {
    const d = w.doc;
    if (!isOption(d, top, id)) return false;
    return if (d.attr(top, "multiple") != null) d.isChecked(id) else try selectedOption(w, top) == id;
}

/// The options a select shows or sends.
pub fn chosenOptions(w: *World, select: NodeId, out: *std.ArrayList(NodeId)) Error!void {
    const d = w.doc;
    const many = d.attr(select, "multiple") != null;
    const only = if (many) none else try selectedOption(w, select);
    if (!many and only == none) return w.worked();
    var o = if (many) try nextOption(w, select, select) else only;
    while (o != none) : (o = if (many) try nextOption(w, select, o) else none) {
        try w.worked();
        if (!many or d.isChecked(o)) try out.append(w.a, o);
    }
}

fn nextOption(w: *World, select: NodeId, after: NodeId) Error!NodeId {
    const d = w.doc;
    var c = d.nextInTree(after, select);
    while (c != none) : (c = d.nextInTree(c, select)) {
        // Each option climbs to its list, so the way there counts as it is gone.
        try w.worked();
        if (isOption(d, select, c)) return c;
    }
    return none;
}

/// The option a select shows: the last one selected, else the first that is not disabled in a list
/// that shows one.
pub fn selectedOption(w: *World, select: NodeId) Error!NodeId {
    const d = w.doc;
    const many = d.attr(select, "multiple") != null;
    var pick: NodeId = none;
    var first: NodeId = none;
    var cleared = false;
    var c = try nextOption(w, select, select);
    while (c != none) : (c = try nextOption(w, select, c)) {
        if (d.isChecked(c)) {
            if (many) return c;
            pick = c;
        }
        // A script chose nothing: `selectedIndex = -1`.
        if (d.controls.get(c)) |x| if (x.checked == false and x.indeterminate) {
            cleared = true;
        };
        if (first == none and !isDisabled(d, c)) first = c;
    }
    if (pick != none) return pick;
    if (many or cleared) return none;
    const size = reflect.integer(d.attr(select, "size") orelse "1") orelse 1;
    return if (size > 1) none else first;
}

/// Its number, or -1.
pub fn selectedIndex(w: *World, select: NodeId) Error!i32 {
    const o = try selectedOption(w, select);
    return if (o == none) -1 else @intCast(try indexOf(w, select, o));
}

pub fn optionAt(w: *World, select: NodeId, n: i32) Error!NodeId {
    if (n < 0) return none;
    var o = try nextOption(w, select, select);
    var left = n;
    while (o != none and left > 0) : (left -= 1) o = try nextOption(w, select, o);
    return o;
}

/// The members of a radio button's group in tree order, itself among them. Owned by the caller.
fn group(w: *World, id: NodeId) Error![]NodeId {
    const d = w.doc;
    var out: std.ArrayList(NodeId) = .empty;
    errdefer out.deinit(w.a);
    const name = d.attr(id, "name") orelse "";
    const form = formOf(d, id);
    var top = id;
    while (d.get(top).parent != none) : (d.walked()) top = d.get(top).parent;
    var c = if (name.len == 0) none else d.nextInTree(top, top);
    while (c != none) : (c = d.nextInTree(c, top)) {
        try w.worked();
        if (isInput(d, c, .radio) and std.mem.eql(u8, d.attr(c, "name") orelse "", name) and formOf(d, c) == form) try out.append(w.a, c);
    }
    if (out.items.len == 0) try out.append(w.a, id);
    return out.toOwnedSlice(w.a);
}

/// The one of a group that is on.
pub fn chosen(w: *World, id: NodeId) Error!NodeId {
    const all = try group(w, id);
    defer w.a.free(all);
    for (all) |x| if (w.doc.isChecked(x)) return x;
    return none;
}

/// The next or previous one of a group that is not disabled, round the ends; `none` when alone.
pub fn neighbour(w: *World, id: NodeId, back: bool) Error!NodeId {
    const all = try group(w, id);
    defer w.a.free(all);
    const at = std.mem.indexOfScalar(NodeId, all, id) orelse return none;
    for (1..all.len) |k| {
        const x = all[(if (back) at + all.len - k else at + k) % all.len];
        if (!isDisabled(w.doc, x)) return x;
        try w.worked();
    }
    return none;
}

/// The list an option belongs to. Other elements may stand between them.
pub fn selectOf(d: *const Document, option: NodeId) NodeId {
    var in_group = false;
    var at = d.get(option).parent;
    while (at != none) : (at = d.get(at).parent) {
        d.walked();
        if (d.get(at).ns != .html) continue;
        switch (d.get(at).tag) {
            .select => return at,
            .option, .hr => return none,
            .optgroup => if (in_group) return none else {
                in_group = true;
            },
            else => if (isDatalist(d, at)) return none,
        }
    }
    return none;
}

fn optionText(w: *World, id: NodeId) Error![]u8 {
    const d = w.doc;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(w.a);
    var c = d.nextInTree(id, id);
    while (c != none) {
        try w.rt.tick(1);
        const n = d.get(c);
        // Scripts and what stands in for a picture are not part of the label.
        if (n.kind == .element and (n.ns != .math and n.tag == .script or n.ns == .html and n.tag == .img)) {
            c = d.nextSkippingChildren(c, id);
            continue;
        }
        if (n.kind == .text) try all.appendSlice(w.a, n.data);
        c = d.nextInTree(c, id);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(w.a);
    var it = std.mem.tokenizeAny(u8, all.items, blank);
    while (it.next()) |x| {
        if (out.items.len > 0) try out.append(w.a, ' ');
        try out.appendSlice(w.a, x);
    }
    return out.toOwnedSlice(w.a);
}

fn optionValue(w: *World, id: NodeId) Error![]u8 {
    return if (w.doc.attr(id, "value")) |v| w.a.dupe(u8, v) else optionText(w, id);
}

/// Choose `option`, or with `none` nothing, in a list that has one choice.
pub fn choose(w: *World, select: NodeId, option: NodeId) Error!void {
    const d = w.doc;
    var c = try nextOption(w, select, select);
    while (c != none) : (c = try nextOption(w, select, c)) {
        try w.rt.tick(1);
        const x = try node.grow(w, d.control(c));
        x.checked = c == option;
        if (c == option) x.dirty = true;
        x.indeterminate = option == none;
    }
    if (option == none) w.cleared_select = true;
    w.version += 1;
}

pub fn setChecked(w: *World, id: NodeId, on: bool) Error!void {
    const d = w.doc;
    const x = try node.grow(w, d.control(id));
    x.checked = on;
    x.dirty = true;
    w.version += 1;
    if (on and isInput(d, id, .radio)) try onlyRadio(w, id);
}

// ---- the text cursor -------------------------------------------------------------------------------------------

pub fn units(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |c| n += if (c & 0xC0 == 0x80) 0 else if (c >= 0xF0) 2 else 1;
    return n;
}

/// The byte at which UTF-16 unit `at` begins; within a pair, the byte before it.
pub fn byteAt(s: []const u8, at: u32) usize {
    var n: u32 = 0;
    var i: usize = 0;
    while (i < s.len and n < at) {
        const k = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (k == 4) 2 else 1;
        if (n > at) break;
        i += k;
    }
    return @min(i, s.len);
}

/// Until something sets it, the cursor stands at the start.
pub fn selection(w: *World, id: NodeId) Error![2]u32 {
    const v = try typedOf(w, id);
    defer w.a.free(v);
    const end = units(v);
    const s = (if (w.doc.controls.get(id)) |c| c.selection else null) orelse return .{ 0, 0 };
    return .{ @min(s[0], end), @min(s[1], end) };
}

pub fn setSelection(w: *World, id: NodeId, from: u32, to: u32) Error!void {
    const c = try node.grow(w, w.doc.control(id));
    c.selection = .{ @min(from, to), to };
    c.direction = .none;
}

/// Put the cursor behind the text, where a click on a field leaves it, or select all of it, as the
/// Tab key does.
pub fn enter(w: *World, id: NodeId, all: bool) Error!void {
    const v = try typedOf(w, id);
    defer w.a.free(v);
    const end = units(v);
    try setSelection(w, id, if (all) 0 else end, end);
}

/// "Set the selection range", which tells the page.
fn selectRange(w: *World, id: NodeId, from: u32, to: u32, direction: dom.Direction) Error!void {
    const v = try typedOf(w, id);
    defer w.a.free(v);
    const end = units(v);
    const was = try selection(w, id);
    const c = try node.grow(w, w.doc.control(id));
    const last = @min(to, end);
    const new = [2]u32{ @min(from, last), last };
    const same = std.meta.eql(was, new) and c.direction == direction;
    c.selection = new;
    c.direction = direction;
    if (!same) try w.loop.post(w, .{ .run = selected, .a = try w.value(id) });
}

fn selected(w: *World, target: Value, _: Value) Error!void {
    const e = try events.create(w, .Event, "select", .{ .bubbles = true });
    _ = try events.dispatch(w, e, target.object);
}

/// Replace the selected text, as typing does.
pub fn replaceSelection(w: *World, id: NodeId, with: []const u8) Error!void {
    const v = try typedOf(w, id);
    defer w.a.free(v);
    const s = try selection(w, id);
    const a = byteAt(v, s[0]);
    const b = byteAt(v, s[1]);
    const new = try std.mem.concat(w.a, u8, &.{ v[0..a], with, v[b..] });
    defer w.a.free(new);
    // Typing half a number is no error, so what is typed is kept as it is.
    try store(w, id, new);
    const at = s[0] + units(with);
    try setSelection(w, id, at, at);
    (try node.grow(w, w.doc.control(id))).typed = true;
}

// ---- constraints --------------------------------------------------------------------------------------------------

pub const Fault = enum { valueMissing, typeMismatch, patternMismatch, tooLong, tooShort, rangeUnderflow, rangeOverflow, stepMismatch, badInput, customError };

fn isDatalist(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    return n.kind == .element and n.ns == .html and std.mem.eql(u8, n.data, "datalist");
}

pub fn barred(d: *const Document, id: NodeId) bool {
    if (isDisabled(d, id)) return true;
    var at = d.get(id).parent;
    while (at != none) : (at = d.get(at).parent) {
        d.walked();
        if (isDatalist(d, at)) return true;
    }
    return switch (d.get(id).tag) {
        .input => switch (InputType.of(d, id)) {
            .hidden, .reset, .button => true,
            else => d.attr(id, "readonly") != null,
        },
        .button => !isSubmit(d, id),
        .textarea => d.attr(id, "readonly") != null,
        .select => false,
        else => !d.isAssociated(id) or d.attr(id, "readonly") != null,
    };
}

fn faults(w: *World, id: NodeId) Error!std.EnumSet(Fault) {
    var f: std.EnumSet(Fault) = .empty;
    const d = w.doc;
    if (d.isAssociated(id)) return if (internals.of(w, id)) |i| i.faults else f;
    if (d.controls.get(id)) |c| if (c.complaint) |x| if (x.len > 0) f.insert(.customError);
    const v = try valueOf(w, id);
    defer w.a.free(v);
    const tag = d.get(id).tag;
    const t = if (tag == .input) InputType.of(d, id) else .text;
    // Text the user cannot change is never missing.
    const fixed = isDisabled(d, id) or d.attr(id, "readonly") != null;
    if (t == .radio) {
        const all = try group(w, id);
        defer w.a.free(all);
        const on = for (all) |x| {
            if (d.isChecked(x)) break true;
        } else false;
        const named: []const u8 = d.attr(id, "name") orelse "";
        if (!on and named.len > 0) for (all) |x| if (d.attr(x, "required") != null) f.insert(.valueMissing);
    } else if (d.attr(id, "required") != null) switch (tag) {
        .input => switch (t) {
            .checkbox => if (!d.isChecked(id)) f.insert(.valueMissing),
            .file => if (v.len == 0) f.insert(.valueMissing),
            else => if (t.isText() and v.len == 0 and !fixed) f.insert(.valueMissing),
        },
        .textarea => if (v.len == 0 and !fixed) f.insert(.valueMissing),
        .select => {
            const o = try selectedOption(w, id);
            const one = d.attr(id, "multiple") == null and (reflect.integer(d.attr(id, "size") orelse "") orelse 1) <= 1;
            // An empty first option is the label of a list in which nothing is chosen.
            if (o == none or one and v.len == 0 and d.get(o).parent == id and o == try nextOption(w, id, id)) f.insert(.valueMissing);
        },
        else => {},
    };
    if (t == .number and v.len == 0) if (d.liveValue(id)) |typed| if (typed.len > 0) f.insert(.badInput);
    if (v.len == 0) return f;
    if ((tag == .textarea or tag == .input and t.isFree()) and (if (d.controls.get(id)) |c| c.typed else false)) {
        const n = units(v);
        if (reflect.integer(d.attr(id, "maxlength") orelse "")) |max| if (max >= 0 and n > max) f.insert(.tooLong);
        if (reflect.integer(d.attr(id, "minlength") orelse "")) |min| if (min >= 0 and n < min) f.insert(.tooShort);
    }
    if (tag != .input) return f;
    switch (t) {
        .email => if (d.attr(id, "multiple") == null) {
            if (!isEmail(v)) f.insert(.typeMismatch);
        } else {
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |x| if (!isEmail(x)) f.insert(.typeMismatch);
        },
        .url => {
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            _ = @import("../url.zig").parse(arena.allocator(), v, null) catch |e| switch (e) {
                error.InvalidUrl => f.insert(.typeMismatch),
                error.OutOfMemory => return error.OutOfMemory,
            };
        },
        .number, .range, .date, .month, .week, .time, .@"datetime-local" => if (numberOf(t, v)) |x| {
            const l: Limits = .of(d, id, t);
            const under = if (l.min) |m| x < m else false;
            const over = if (l.max) |m| x > m else false;
            if (t == .time and l.min != null and l.max != null and l.max.? < l.min.?) {
                // The allowed times go past midnight.
                if (under and over) for ([_]Fault{ .rangeUnderflow, .rangeOverflow }) |x_| f.insert(x_);
            } else {
                if (under) f.insert(.rangeUnderflow);
                if (over) f.insert(.rangeOverflow);
            }
            if (!l.fits(x)) f.insert(.stepMismatch);
        } else f.insert(.badInput),
        else => {},
    }
    if (d.attr(id, "pattern")) |p| if (t.isFree() and p.len > 0 and !wrongInV(p)) {
        if (t == .email and d.attr(id, "multiple") != null) {
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |x| if (!try matchesPattern(w, p, x)) f.insert(.patternMismatch);
        } else if (!try matchesPattern(w, p, v)) f.insert(.patternMismatch);
    };
    return f;
}

/// The pattern of the standard: letters, digits and a few marks, then labels between dots.
fn isEmail(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (at == 0) return false;
    for (s[0..at]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return false;
    var it = std.mem.splitScalar(u8, s[at + 1 ..], '.');
    while (it.next()) |l| {
        if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

/// `p` is compiled by itself first, so that `a)(b` is no pattern. The standard asks for the `v` flag,
/// which the engine does not have; `u` takes the same patterns but for its set notation.
/// Whether the flag `v`, which patterns are read with, would refuse this one. The engine knows only
/// `u`, which takes more inside brackets; a set inside a set it does not know either.
fn wrongInV(p: []const u8) bool {
    var in = false;
    var start = false;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        const c = p[i];
        if (c == '\\') {
            i += 1;
            start = false;
            continue;
        }
        if (!in) {
            in = c == '[';
            start = in;
            if (in and i + 1 < p.len and p[i + 1] == '^') i += 1;
            continue;
        }
        const next = if (i + 1 < p.len) p[i + 1] else 0;
        switch (c) {
            ']' => in = false,
            '(', ')', '[', '{', '}', '/', '|' => return true,
            '-' => if (start or next == ']') return true,
            '&', '!', '#', '$', '%', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '^', '`', '~' => if (next == c) return true,
            else => {},
        }
        start = false;
    }
    return false;
}

fn patternFound(rt: *Runtime, p: []const u8, source: []const u8, v: []const u8) Error!bool {
    const empty = (try bind.string(rt, "")).string;
    try rt.heap.root(&empty.cell);
    _ = try js_regexp.matches(rt, (try bind.string(rt, p)).string, .{ .unicode = true, .sets = true }, empty);
    const s = (try bind.string(rt, source)).string;
    try rt.heap.root(&s.cell);
    return js_regexp.matches(rt, s, .{ .unicode = true, .sets = true }, (try bind.string(rt, v)).string);
}

fn matchesPattern(w: *World, p: []const u8, v: []const u8) Error!bool {
    const rt = w.rt;
    const source = try std.mem.concat(w.a, u8, &.{ "^(?:", p, ")$" });
    defer w.a.free(source);
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    return patternFound(rt, p, source, v) catch |e| {
        // A pattern that is none is ignored.
        if (e != error.Throw) return e;
        _ = try rt.catchValue();
        return true;
    };
}

/// For style rules. They cannot fail, so a check that broke a limit counts as passed, and the
/// script that asked ends at its next step.
pub fn hasState(ctx: *anyopaque, id: NodeId, s: dom.State) bool {
    const w: *World = @ptrCast(@alignCast(ctx));
    const d = w.doc;
    const n = d.get(id);
    if (s == .defined) return n.ns != .html or std.mem.indexOfScalar(u8, n.data, '-') == null or
        id < w.wraps.items.len and w.wraps.items[id] != null and w.wraps.items[id].?.custom != null;
    if (n.kind != .element or n.ns != .html and s != .target) return false;
    const text = n.tag == .textarea or n.tag == .input and InputType.of(d, id).isText();
    // A page's own patterns run in the engine.
    w.enter();
    defer w.rt.leave();
    switch (s) {
        .defined => unreachable,
        .target => return if (w.page_url.fragment) |f| f.len > 0 and std.mem.eql(u8, d.attr(id, "id") orelse "", f) else false,
        .modal => return n.tag == .dialog and d.attr(id, "open") != null and (if (d.controls.get(id)) |c| c.modal else false),
        .@"read-write", .@"read-only" => {
            const editable = if (text) !isDisabled(d, id) and d.attr(id, "readonly") == null else if (d.attr(id, "contenteditable")) |v| !std.ascii.eqlIgnoreCase(v, "false") else false;
            return editable == (s == .@"read-write");
        },
        .@"placeholder-shown" => {
            if (!text or d.attr(id, "placeholder") == null) return false;
            const v = typedOf(w, id) catch return false;
            defer w.a.free(v);
            return v.len == 0;
        },
        .valid, .invalid => {
            if (n.tag == .form or n.tag == .fieldset) {
                var bad = false;
                const top = if (n.tag == .form) dom.Document.root else id;
                var x = d.nextInTree(top, top);
                while (x != none and !bad) : (x = d.nextInTree(x, top)) {
                    w.worked() catch return false;
                    if (isListed(d, x) and d.get(x).tag != .fieldset and (n.tag == .fieldset or formOf(d, x) == id)) bad = isBad(w, x) orelse false;
                }
                return bad == (s == .invalid);
            }
            return (isBad(w, id) orelse return false) == (s == .invalid);
        },
        .@"in-range", .@"out-of-range" => {
            if (n.tag != .input or d.attr(id, "min") == null and d.attr(id, "max") == null or barred(d, id)) return false;
            const t = InputType.of(d, id);
            if (t != .number and t != .range and t.dated() == null) return false;
            const f = faults(w, id) catch return false;
            return (f.contains(.rangeOverflow) or f.contains(.rangeUnderflow)) == (s == .@"out-of-range");
        },
    }
}

/// Null for what is never checked.
fn isBad(w: *World, id: NodeId) ?bool {
    switch (w.doc.get(id).tag) {
        .input, .button, .select, .textarea => {},
        else => if (!w.doc.isAssociated(id)) return null,
    }
    if (barred(w.doc, id)) return null;
    const f = faults(w, id) catch return null;
    return f.count() > 0;
}

/// Whether the control may be sent. When not, it gets an `invalid` event.
pub fn check(w: *World, id: NodeId) Error!bool {
    if (barred(w.doc, id) or (try faults(w, id)).count() == 0) return true;
    const e = try events.create(w, .Event, "invalid", .{ .cancelable = true });
    _ = try events.dispatch(w, e, (try w.wrap(id)).base.object);
    return false;
}

fn checkForm(w: *World, form: NodeId) Error!bool {
    const list = try elementsOf(w, form);
    defer w.a.free(list);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try w.pins.appendSlice(w.a, list);
    var ok = true;
    for (list) |id| {
        try w.worked();
        if (w.doc.get(id).tag != .fieldset and !try check(w, id)) ok = false;
    }
    return ok;
}

/// The controls of a form in tree order. Owned by the caller, from `w.a`.
pub fn elementsOf(w: *World, form: NodeId) Error![]NodeId {
    return controlsOf(w, form, false);
}

/// The same, with pictures that are buttons if `all`: they are not among a form's `elements`.
fn controlsOf(w: *World, form: NodeId, all: bool) Error![]NodeId {
    const d = w.doc;
    var out: std.ArrayList(NodeId) = .empty;
    errdefer out.deinit(w.a);
    var top = form;
    while (d.get(top).parent != none) : (d.walked()) top = d.get(top).parent;
    var c = d.nextInTree(top, top);
    while (c != none) : (c = d.nextInTree(c, top)) {
        try w.worked();
        if ((isListed(d, c) or all and isInput(d, c, .image)) and formOf(d, c) == form) try out.append(w.a, c);
    }
    return out.toOwnedSlice(w.a);
}

// ---- submitting ------------------------------------------------------------------------------------------------------

const ButtonType = enum { submit, reset, button };

/// One without a type sends its form, unless it has something else to do.
fn buttonType(d: *const Document, id: NodeId) ButtonType {
    const t = d.attr(id, "type") orelse "";
    for (std.enums.values(ButtonType)) |x| if (std.ascii.eqlIgnoreCase(t, @tagName(x))) return x;
    const other = d.attr(id, "command") != null or d.attr(id, "commandfor") != null or d.isHtml(d.get(id).parent, .select);
    return if (other) .button else .submit;
}

pub fn isSubmit(d: *const Document, id: NodeId) bool {
    if (d.isHtml(id, .button)) {
        return buttonType(d, id) == .submit;
    }
    return d.isHtml(id, .input) and switch (InputType.of(d, id)) {
        .submit, .image => true,
        else => false,
    };
}

pub const Entry = struct {
    name: []const u8,
    value: []const u8 = "",
    /// In place of a value.
    file: ?*js.Object = null,
};

/// What a form sends, "constructing the entry list". From `a`.
pub fn entries(w: *World, a: std.mem.Allocator, form: NodeId, submitter: NodeId) Error![]Entry {
    const d = w.doc;
    var out: std.ArrayList(Entry) = .empty;
    const list = try controlsOf(w, form, true);
    defer w.a.free(list);
    for (list) |id| {
        try w.worked();
        if (isDisabled(d, id) or d.get(id).tag == .fieldset or d.get(id).tag == .object or d.get(id).tag == .output) continue;
        const button = isSubmit(d, id) or d.isHtml(id, .button) or isInput(d, id, .reset) or isInput(d, id, .button);
        if (button and id != submitter) continue;
        if ((isInput(d, id, .checkbox) or isInput(d, id, .radio)) and !d.isChecked(id)) continue;
        if (isInput(d, id, .image)) {
            const before = d.attr(id, "name") orelse "";
            const hit = d.deref(w.spot.button) == id;
            for ([_][]const u8{ "x", "y" }, [_]i32{ w.spot.x, w.spot.y }) |axis, v| try out.append(a, .{
                .name = try std.mem.concat(a, u8, &.{ before, if (before.len > 0) "." else "", axis }),
                .value = try std.fmt.allocPrint(a, "{d}", .{if (hit) v else 0}),
            });
            continue;
        }
        const given = if (d.isAssociated(id)) (if (internals.of(w, id)) |i| i.value else .null) else null;
        if (given) |v| if (bind.cast(blob.FormData, v)) |f| {
            // It names what it sends itself.
            for (f.list.items) |x| {
                const n = try bind.text(w.rt, x[0]);
                defer n.deinit();
                try out.append(a, if (x[1] == .object) .{ .name = try a.dupe(u8, n.s), .file = x[1].object } else .{ .name = try a.dupe(u8, n.s), .value = try copyOf(w, a, x[1]) });
            }
            continue;
        };
        const name = d.attr(id, "name") orelse continue;
        if (name.len == 0) continue;
        const own = try a.dupe(u8, name);
        if (given) |v| {
            if (v == .object) try out.append(a, .{ .name = own, .file = v.object });
            if (v == .string) try out.append(a, .{ .name = own, .value = try copyOf(w, a, v) });
            continue;
        }
        if (d.get(id).tag == .select) {
            var all: std.ArrayList(NodeId) = .empty;
            defer all.deinit(w.a);
            try chosenOptions(w, id, &all);
            for (all.items) |o| {
                try w.worked();
                if (isDisabled(d, o)) continue;
                const v = try optionValue(w, o);
                defer w.a.free(v);
                try out.append(a, .{ .name = own, .value = try a.dupe(u8, v) });
            }
            continue;
        }
        if (isInput(d, id, .file)) {
            const list_ = filesOf(w, id);
            for (list_) |o| try out.append(a, .{ .name = own, .file = o });
            if (list_.len == 0) try out.append(a, .{ .name = own, .file = (try blob.create(w, null, "", "application/octet-stream", "")).object });
            continue;
        }
        const v = try valueOf(w, id);
        defer w.a.free(v);
        const hard = d.isHtml(id, .textarea) and std.ascii.eqlIgnoreCase(d.attr(id, "wrap") orelse "", "hard");
        try out.append(a, .{ .name = own, .value = if (hard) try wrapped(a, v, if (reflect.integer(d.attr(id, "cols") orelse "")) |n| if (n > 0) @intCast(n) else 20 else 20) else try a.dupe(u8, v) });
    }
    return out.items;
}

/// Lines of at most `cols` characters, broken at a space where there is one.
fn copyOf(w: *World, a: std.mem.Allocator, v: Value) Error![]u8 {
    const t = try bind.text(w.rt, v);
    defer t.deinit();
    return a.dupe(u8, t.s);
}

fn wrapped(a: std.mem.Allocator, s: []const u8, cols: usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Where the line starts in `out`, how many characters it has, and where it could be broken.
    var n: usize = 0;
    var gap: ?usize = null;
    var after_gap: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == cols and s[i] != '\n') {
            if (gap) |g| {
                try out.insert(a, g, '\n');
                n = after_gap;
            } else {
                try out.append(a, '\n');
                n = 0;
            }
            gap = null;
        }
        try out.appendSlice(a, s[i..@min(i + len, s.len)]);
        n += 1;
        after_gap += 1;
        if (s[i] == '\n') {
            n = 0;
            gap = null;
        } else if (s[i] == ' ') {
            gap = out.items.len;
            after_gap = 0;
        }
        i += len;
    }
    return out.items;
}

/// `application/x-www-form-urlencoded`.
pub fn encode(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) error{OutOfMemory}!void {
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '*', '-', '.', '_' => try out.append(a, c),
        ' ' => try out.append(a, '+'),
        else => try out.print(a, "%{X:0>2}", .{c}),
    };
}

/// Submit a form as a click on `submitter` does, or with `none` as `requestSubmit()`.
pub fn submit(w: *World, form: NodeId, submitter: NodeId) Error!void {
    const d = w.doc;
    if (!d.isConnected(form)) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    for ([_]NodeId{ form, submitter }) |x| if (x != none) {
        _ = try w.pin(x);
    };
    const lax = d.attr(form, "novalidate") != null or submitter != none and d.attr(submitter, "formnovalidate") != null;
    if (!lax and !try checkForm(w, form) or !d.isConnected(form)) return;
    const e = try events.create(w, .SubmitEvent, "submit", .{ .bubbles = true, .cancelable = true });
    e.set(.SubmitEvent, "submitter", if (submitter == none) .null else try w.value(submitter));
    if (!try events.dispatch(w, e, (try w.wrap(form)).base.object)) return;
    try send(w, form, submitter);
}

/// Load what the form leads to. Only `get` is sent: the host's table has no way to load a page with
/// a body.
fn send(w: *World, form: NodeId, submitter: NodeId) Error!void {
    const d = w.doc;
    if (!d.isConnected(form)) return;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const pick = struct {
        fn of(doc: *const Document, s: NodeId, f: NodeId, own: []const u8, form_: []const u8) ?[]const u8 {
            if (s != none) if (doc.attr(s, own)) |x| return x;
            return doc.attr(f, form_);
        }
    }.of;
    const method = pick(d, submitter, form, "formmethod", "method") orelse "get";
    if (std.ascii.eqlIgnoreCase(method, "dialog")) return @import("html.zig").closeDialogOf(w, form, submitter);
    if (std.ascii.eqlIgnoreCase(method, "post")) {
        return @import("console.zig").line(w, .warn, "Form not sent: only forms with method=get load a page here", 0);
    }
    const action = pick(d, submitter, form, "formaction", "action") orelse "";
    var u = (if (action.len == 0) w.page_url.* else try reflect.resolve(w, a, action)) orelse return;
    if (!u.isHttp()) return;
    var q: std.ArrayList(u8) = .empty;
    const sent = try blob.ofForm(w, form, submitter) orelse return;
    if (!d.isConnected(form)) return;
    for (sent.list.items) |x| {
        const name = try bind.text(w.rt, x[0]);
        defer name.deinit();
        const held = try bind.text(w.rt, if (bind.cast(blob.Blob, x[1])) |b| try bind.string(w.rt, b.name orelse "") else x[1]);
        defer held.deinit();
        if (q.items.len > 0) try q.append(a, '&');
        try encode(&q, a, name.s);
        try q.append(a, '=');
        try encode(&q, a, held.s);
    }
    u.query = q.items;
    try w.host.post(w.host.ctx, .{ .navigate = .{ .url = try u.toString(a), .replace = false } });
}

pub fn reset(w: *World, form: NodeId) Error!void {
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(form);
    const e = try events.create(w, .Event, "reset", .{ .bubbles = true, .cancelable = true });
    if (!try events.dispatch(w, e, (try w.wrap(form)).base.object)) return;
    const d = w.doc;
    const list = try elementsOf(w, form);
    defer w.a.free(list);
    try w.pins.appendSlice(w.a, list);
    for (list) |id| {
        if (d.isAssociated(id)) {
            try custom.formReset(w, id);
            continue;
        }
        var o = if (d.get(id).tag == .select) try nextOption(w, id, id) else none;
        while (o != none) : (o = try nextOption(w, id, o)) (try node.grow(w, d.control(o))).* = .{};
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| x.extra.set(.files, null);
        if (d.controls.get(id) == null) continue;
        if (d.get(id).tag == .output) if (d.liveValue(id)) |v| try fill(w, id, v);
        try node.grow(w, d.setControlValue(id, null));
        const c = try node.grow(w, d.control(id));
        c.checked = null;
        c.dirty = false;
        if (c.selection) |*s| {
            const text = try typedOf(w, id);
            defer w.a.free(text);
            const n = units(text);
            s.* = .{ @min(s[0], n), @min(s[1], n) };
        }
        c.typed = false;
    }
    w.version += 1;
}

// ---- properties ----------------------------------------------------------------------------------------------------------

fn getValue(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try valueOf(w, try element.this(rt, c));
    defer w.a.free(s);
    return bind.string(rt, s);
}

/// Put a text, or for "" nothing, in the place of all children.
fn fill(w: *World, id: NodeId, s: []const u8) Error!void {
    if (s.len == 0) return node.replaceAll(w, id, none);
    const text = try w.pin(try node.grow(w, w.doc.createData(.text, s)));
    defer w.pins.items.len -= 1;
    try node.replaceAll(w, id, text);
}

fn putValue(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    switch (d.get(id).tag) {
        .select => {
            var o = try nextOption(w, id, id);
            while (o != none) : (o = try nextOption(w, id, o)) {
                const v = try optionValue(w, o);
                defer w.a.free(v);
                if (std.mem.eql(u8, v, t.s)) break;
            }
            try choose(w, id, o);
        },
        .option => try element.setAttr(w, id, .none, "value", t.s),
        .output => {
            // The text it had is what `reset` brings back.
            if (d.liveValue(id) == null) {
                const was = try d.textContent(id, w.a);
                defer w.a.free(was);
                try node.grow(w, d.setControlValue(id, was));
            }
            try fill(w, id, t.s);
        },
        else => try setValue(w, id, t.s),
    }
    return .undefined;
}

const Get = enum { checked, indeterminate, selected, index, text, label, form, selectedIndex, length, options, selectedOptions, elements, type, valueAsNumber, valueAsDate, files, list, selectionStart, selectionEnd, selectionDirection, willValidate, validationMessage, validity, labels, defaultValue, textLength, action, htmlForm, control };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .checked => return bind.boolean(d.isChecked(id)),
        .indeterminate => return bind.boolean(if (d.controls.get(id)) |x| x.indeterminate else false),
        .selected => {
            const s = selectOf(d, id);
            return bind.boolean(if (s == none) d.isChecked(id) else try isSelectedOption(w, s, id));
        },
        .index => {
            const s = selectOf(d, id);
            return bind.number(if (s == none) 0 else try indexOf(w, s, id));
        },
        .text => {
            const s = try optionText(w, id);
            defer w.a.free(s);
            return bind.string(rt, s);
        },
        .label => {
            if (d.attr(id, "label")) |l| return bind.string(rt, l);
            const s = try optionText(w, id);
            defer w.a.free(s);
            return bind.string(rt, s);
        },
        .form => switch (d.get(id).tag) {
            .option => {
                const s = selectOf(d, id);
                return if (s == none) .null else w.value(formOf(d, s));
            },
            .legend => return if (d.isHtml(d.get(id).parent, .fieldset)) w.value(formOf(d, d.get(id).parent)) else .null,
            else => return w.value(formOf(d, id)),
        },
        .htmlForm => {
            const x = controlOf(d, id);
            return w.value(if (x == none) none else formOf(d, x));
        },
        .control => return w.value(controlOf(d, id)),
        .selectedIndex => {
            const o = try selectedOption(w, id);
            return if (o == none) bind.number(-1) else bind.number(try indexOf(w, id, o));
        },
        .length => {
            if (d.get(id).tag == .form) {
                const list = try elementsOf(w, id);
                defer w.a.free(list);
                return bind.number(list.len);
            }
            return bind.number(try countOptions(w, id));
        },
        .options => return collection.kept(w, id, .options, .options),
        .selectedOptions => return collection.kept(w, id, .selected_options, .selected),
        .elements => return collection.kept(w, id, .elements, .controls),
        .type => return bind.name_(rt, switch (d.get(id).tag) {
            .select => if (d.attr(id, "multiple") != null) "select-multiple" else "select-one",
            .textarea => "textarea",
            .output => "output",
            .button => @tagName(buttonType(d, id)),
            else => "fieldset",
        }),
        .valueAsNumber => {
            const s = try valueOf(w, id);
            defer w.a.free(s);
            return bind.number(numberOf(InputType.of(d, id), s) orelse std.math.nan(f64));
        },
        .valueAsDate => {
            const t = InputType.of(d, id);
            if (t.dated() == null or t == .@"datetime-local") return .null;
            const s = try valueOf(w, id);
            defer w.a.free(s);
            const x = numberOf(t, s) orelse return .null;
            const ms = if (t == .month) dates.startOf(x) else x;
            const o = try js.Object.create(rt, rt.realm.get(.date_prototype), .{ .date = ms });
            try rt.heap.root(&o.cell);
            return .{ .object = o };
        },
        .files => {
            if (InputType.of(d, id) != .file) return .null;
            const x = try w.wrap(id);
            if (x.extra.get(.files) == null) x.extra.set(.files, (try transfer.newFiles(w)).object);
            return .{ .object = x.extra.get(.files).? };
        },
        .list => {
            const want = d.attr(id, "list") orelse return .null;
            switch (InputType.of(d, id)) {
                .hidden, .checkbox, .radio, .file, .submit, .image, .reset, .button, .password => return .null,
                else => {},
            }
            var top = id;
            while (d.get(top).parent != none) : (d.walked()) top = d.get(top).parent;
            var x = d.nextInTree(top, top);
            while (x != none) : (x = d.nextInTree(x, top)) {
                try rt.tick(1);
                if (d.get(x).kind != .element or !std.mem.eql(u8, d.attr(x, "id") orelse continue, want)) continue;
                return if (isDatalist(d, x)) w.value(x) else .null;
            }
            return .null;
        },
        .selectionStart, .selectionEnd => |which| {
            if (!hasSelection(d, id)) return .null;
            return bind.number((try selection(w, id))[@intFromBool(which == .selectionEnd)]);
        },
        .selectionDirection => {
            if (!hasSelection(d, id)) return .null;
            return bind.name_(rt, @tagName(if (d.controls.get(id)) |x| x.direction else .none));
        },
        .willValidate => return bind.boolean(!barred(d, id)),
        .validationMessage => return bind.string(rt, try messageOf(w, id)),
        .validity => return validityOf(w, id),
        .labels => {
            if (!isLabelable(d, id)) return .null;
            return labelsOf(w, id);
        },
        .defaultValue => {
            if (d.get(id).tag == .output) if (d.liveValue(id)) |v| return bind.string(rt, v);
            const s = if (d.get(id).tag == .output) try d.textContent(id, w.a) else try @import("loader.zig").ownText(w, id);
            defer w.a.free(s);
            return bind.string(rt, s);
        },
        .textLength => {
            const s = try valueOf(w, id);
            defer w.a.free(s);
            return bind.number(units(s));
        },
        .action => {
            const a = d.attr(id, "action") orelse "";
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            if (a.len == 0) return bind.string(rt, try w.page_url.toString(arena.allocator()));
            const u = try reflect.resolve(w, arena.allocator(), a) orelse return bind.string(rt, a);
            return bind.string(rt, try u.toString(arena.allocator()));
        },
    }
}

fn hasSelection(d: *const Document, id: NodeId) bool {
    return d.isHtml(id, .textarea) or hasRange(InputType.of(d, id));
}

fn hasRange(t: InputType) bool {
    return t.isFree() and t != .email;
}

fn needRange(w: *World, id: NodeId) Error!void {
    if (!hasSelection(w.doc, id)) return exception.throw(w, .InvalidStateError, "This input's type does not support selection", .{});
}

fn indexOf(w: *World, select: NodeId, option: NodeId) Error!usize {
    var n: usize = 0;
    var o = try nextOption(w, select, select);
    while (o != none and o != option) : (o = try nextOption(w, select, o)) n += 1;
    return n;
}

pub fn validityOf(w: *World, id: NodeId) Error!Value {
    return .{ .object = (try bind.makeAs(Validity, w, .ValidityState, .{ .world = w, .id = id })).object };
}

pub fn labelsOf(w: *World, id: NodeId) Error!Value {
    const x = try w.wrap(id);
    if (x.extra.get(.labels)) |o| return .{ .object = o };
    const o = try collection.live(w, dom.Document.root, .{ .label_of = id });
    x.extra.set(.labels, o);
    return .{ .object = o };
}

fn messageOf(w: *World, id: NodeId) Error![]const u8 {
    if (barred(w.doc, id)) return "";
    if (w.doc.controls.get(id)) |c| if (c.complaint) |x| if (x.len > 0) return x;
    var it = (try faults(w, id)).iterator();
    return switch (it.next() orelse return "") {
        .valueMissing => "Please fill out this field.",
        .typeMismatch => "Please enter a valid value of this kind.",
        .patternMismatch => "Please match the requested format.",
        .tooLong => "Please shorten this text.",
        .tooShort => "Please lengthen this text.",
        .rangeUnderflow => "Please enter a larger value.",
        .rangeOverflow => "Please enter a smaller value.",
        .stepMismatch => "Please enter a value of the right step.",
        .badInput => "Please enter a number.",
        .customError => unreachable,
    };
}

fn put(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    const v = c.arg(0);
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .checked => try setChecked(w, id, rt.toBoolean(v)),
        .indeterminate => {
            (try node.grow(w, d.control(id))).indeterminate = rt.toBoolean(v);
            w.version += 1;
        },
        .selected => {
            const on = rt.toBoolean(v);
            const s = selectOf(d, id);
            if (on and s != none and d.attr(s, "multiple") == null) try choose(w, s, id) else try setChecked(w, id, on);
        },
        .text => {
            const t = try bind.text(rt, v);
            defer t.deinit();
            try fill(w, id, t.s);
        },
        .label => {
            const t = try bind.text(rt, v);
            defer t.deinit();
            try element.setAttr(w, id, .none, "label", t.s);
        },
        .selectedIndex => {
            var n = try bind.long(rt, v);
            var o = if (n < 0) none else try nextOption(w, id, id);
            while (o != none and n > 0) : (n -= 1) o = try nextOption(w, id, o);
            try choose(w, id, o);
        },
        .length => try setLength(w, id, try rt.toUint32(v)),
        .valueAsNumber, .valueAsDate => |which| {
            const t = InputType.of(d, id);
            const is_date = t.dated() != null;
            if (which == .valueAsNumber and std.math.isInf(try rt.toNumber(v))) return rt.throwType("The provided value is infinite", .{});
            if (if (which == .valueAsNumber) !is_date and t != .number and t != .range else !is_date or t == .@"datetime-local")
                return exception.throw(w, .InvalidStateError, "This input's type has no such value", .{});
            var x: f64 = undefined;
            if (which == .valueAsNumber) {
                x = try rt.toNumber(v);
            } else if (v == .null) {
                x = std.math.nan(f64);
            } else {
                if (v != .object or v.object.data != .date) return rt.throwType("The provided value is not a Date", .{});
                x = v.object.data.date;
                if (t == .month and !std.math.isNan(x)) x = dates.monthOf(x);
            }
            if (t == .time and std.math.isFinite(x)) x = @mod(x, 86_400_000);
            const s = if (std.math.isNan(x)) try w.a.dupe(u8, "") else try written(w, t, x);
            defer w.a.free(s);
            try setValue(w, id, s);
        },
        .files => {
            if (v.isNullish()) return .undefined;
            if (bind.cast(transfer.Files, v) == null) return rt.throwType("The value is not of type 'FileList'", .{});
            if (InputType.of(d, id) != .file) return .undefined;
            (try w.wrap(id)).extra.set(.files, v.object);
            w.version += 1;
        },
        .selectionStart, .selectionEnd => |which| {
            try needRange(w, id);
            const n = try rt.toUint32(v);
            const s = try selection(w, id);
            const way = if (d.controls.get(id)) |x| x.direction else .none;
            if (which == .selectionStart) try selectRange(w, id, n, @max(n, s[1]), way) else try selectRange(w, id, @min(s[0], n), n, way);
        },
        .selectionDirection => {
            try needRange(w, id);
            const s = try selection(w, id);
            try selectRange(w, id, s[0], s[1], try directionOf(rt, v));
        },
        .defaultValue => {
            const t = try bind.text(rt, v);
            defer t.deinit();
            const apart = d.get(id).tag == .output and d.liveValue(id) != null;
            if (apart) try node.grow(w, d.setControlValue(id, t.s)) else try fill(w, id, t.s);
        },
        .action => {
            const t = try bind.text(rt, v);
            defer t.deinit();
            try element.setAttr(w, id, .none, "action", t.s);
        },
        else => unreachable,
    }
    return .undefined;
}

fn directionOf(rt: *Runtime, v: Value) Error!dom.Direction {
    const t = try bind.text(rt, v);
    defer t.deinit();
    return std.meta.stringToEnum(dom.Direction, t.s) orelse .none;
}

/// `stepUp` and `stepDown` (HTML §4.10.5.4).
fn step(w: *World, id: NodeId, up: bool, n: i32) Error!void {
    const t = InputType.of(w.doc, id);
    if (t != .number and t != .range and t.dated() == null) return exception.throw(w, .InvalidStateError, "This input's type has no steps", .{});
    const l: Limits = .of(w.doc, id, t);
    const size = l.step orelse return exception.throw(w, .InvalidStateError, "This input takes any value", .{});
    if (l.min) |min| if (l.max) |max| if (l.at(min, .up) > max) return;
    const s = try valueOf(w, id);
    defer w.a.free(s);
    const was = numberOf(t, s) orelse 0;
    var x = if (l.fits(was)) l.at(was + size * @as(f64, @floatFromInt(if (up) @as(i64, n) else -@as(i64, n))), .near) else if (up) l.at(was, .up) else l.at(was, .down);
    if (l.min) |min| if (x < min) {
        x = l.at(min, .up);
    };
    if (l.max) |max| if (x > max) {
        x = l.at(max, .down);
    };
    if (s.len > 0 and (if (up) x < was else x > was)) return;
    const new = try written(w, t, x);
    defer w.a.free(new);
    try setValue(w, id, new);
}

/// The control a label is for.
pub fn controlOf(d: *const Document, label: NodeId) NodeId {
    var top = label;
    if (d.attr(label, "for")) |want| {
        while (d.get(top).parent != none) : (d.walked()) top = d.get(top).parent;
        var c = d.nextInTree(top, top);
        while (c != none) : (c = d.nextInTree(c, top)) if (d.get(c).kind == .element) if (d.attr(c, "id")) |x| if (std.mem.eql(u8, x, want))
            return if (isLabelable(d, c)) c else none;
        return none;
    }
    var c = d.nextInTree(label, label);
    while (c != none) : (c = d.nextInTree(c, label)) if (isLabelable(d, c)) return c;
    return none;
}

fn isLabelable(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    if (n.kind != .element or n.ns != .html) return false;
    return switch (n.tag) {
        .button, .meter, .output, .progress, .select, .textarea => true,
        .input => InputType.of(d, id) != .hidden,
        else => d.isAssociated(id),
    };
}

fn countOptions(w: *World, select: NodeId) Error!u32 {
    var n: u32 = 0;
    var o = try nextOption(w, select, select);
    while (o != none) : (o = try nextOption(w, select, o)) {
        try w.rt.tick(1);
        n += 1;
    }
    return n;
}

/// The most options a script may ask for by number.
const max_options = 100_000;

fn setLength(w: *World, select: NodeId, n: u32) Error!void {
    const have = try countOptions(w, select);
    if (n > have) return if (n <= max_options) pad(w, select, n - have);
    var o = try optionAt(w, select, @intCast(n));
    while (o != none) {
        const next = try nextOption(w, select, o);
        try node.remove(w, o);
        o = next;
    }
}

fn pad(w: *World, select: NodeId, count: u32) Error!void {
    if (count == 0) return;
    const d = w.doc;
    const f = try w.pin(try node.grow(w, d.create(.{ .kind = .fragment })));
    defer w.pins.items.len -= 1;
    for (0..count) |_| {
        try w.rt.tick(4);
        d.insert(f, try node.grow(w, d.createElement(.html, "option")), none);
    }
    try node.insert(w, select, f, none);
}

/// `select.options[i] = v`: put an option there, or with null take it away.
pub fn setOption(w: *World, select: NodeId, i: u32, v: Value) Error!void {
    const d = w.doc;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(select);
    if (v.isNullish()) {
        const o = if (i < max_options) try optionAt(w, select, @intCast(i)) else none;
        return if (o != none) node.remove(w, o);
    }
    const x = if (bind.cast(world.Wrap, v)) |x| x.id else none;
    if (x == none or !d.isHtml(x, .option)) return w.rt.throwType("The value is not of type 'HTMLOptionElement'", .{});
    _ = try w.pin(x);
    const have = try countOptions(w, select);
    if (i < have) {
        const old = try optionAt(w, select, @intCast(i));
        if (old == x) return;
        const parent = d.get(old).parent;
        try node.validate(w, parent, x, old, old);
        return node.replace(w, parent, old, x);
    }
    if (i >= max_options) return;
    try pad(w, select, i - have);
    try node.insert(w, select, x, none);
}

fn addOption(w: *World, select: NodeId, c: *const Call) Error!void {
    const rt = w.rt;
    const d = w.doc;
    try bind.need(rt, c, 1);
    const o = try node.argument(rt, c.args[0]);
    if (!d.isHtml(o, .option) and !d.isHtml(o, .optgroup)) return rt.throwType("The first argument is not an option or a group of options", .{});
    const before: NodeId = switch (c.arg(1)) {
        .object => try node.argument(rt, c.arg(1)),
        .undefined, .null => none,
        else => try optionAt(w, select, try bind.long(rt, c.arg(1))),
    };
    if (d.contains(o, select)) return exception.throw(w, .HierarchyRequestError, "The element contains the list", .{});
    if (before != none and (before == select or !d.contains(select, before))) return exception.throw(w, .NotFoundError, "The element to insert before is not in the list", .{});
    if (before == o) return;
    try node.insert(w, if (before == none) select else d.get(before).parent, o, before);
}

const OptionsAct = enum { length, selectedIndex, add, remove };

fn optionsAct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const l = try bind.self(collection.List, rt, c);
    if (l.what != .options) return rt.throwType("Illegal invocation", .{});
    const id = l.top;
    const magic = c.native().magic;
    const writes = magic >= 8;
    switch (@as(OptionsAct, @enumFromInt(magic & 7))) {
        .length => if (writes) try setLength(w, id, try rt.toUint32(c.arg(0))) else return bind.number(try countOptions(w, id)),
        .selectedIndex => if (writes) try choose(w, id, try optionAt(w, id, try bind.long(rt, c.arg(0)))) else return bind.number(try selectedIndex(w, id)),
        .add => try addOption(w, id, c),
        .remove => {
            try bind.need(rt, c, 1);
            const o = try optionAt(w, id, try bind.long(rt, c.args[0]));
            if (o != none) try node.remove(w, o);
        },
    }
    return .undefined;
}

pub const options_attributes = [_]bind.Attribute{
    .{ .name = "length", .get = optionsAct, .set = optionsAct, .magic = 0, .set_magic = 8 },
    .{ .name = "selectedIndex", .get = optionsAct, .set = optionsAct, .magic = 1, .set_magic = 9 },
};
pub const options_methods = [_]bind.Method{
    .{ .name = "add", .f = optionsAct, .len = 1, .magic = 2 },
    .{ .name = "remove", .f = optionsAct, .len = 1, .magic = 3 },
};

fn setType(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try element.setAttr(bind.ofRuntime(rt), try element.this(rt, c), .none, "type", t.s);
    return .undefined;
}

const Act = enum { stepUp, stepDown, checkValidity, reportValidity, setCustomValidity, select, setSelectionRange, setRangeText, submit, requestSubmit, reset, add, item, namedItem, remove };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try element.this(rt, c);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(id);
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .stepUp, .stepDown => |which| try step(w, id, which == .stepUp, if (c.arg(0) == .undefined) 1 else try bind.long(rt, c.arg(0))),
        .checkValidity, .reportValidity => return bind.boolean(if (d.get(id).tag == .form) try checkForm(w, id) else try check(w, id)),
        .setCustomValidity => {
            try bind.need(rt, c, 1);
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            try oneBreak(w, &out, t.s);
            const own = try w.a.dupe(u8, out.items);
            errdefer w.a.free(own);
            const x = try node.grow(w, d.control(id));
            if (x.complaint) |old| w.a.free(old);
            x.complaint = own;
        },
        .select => {
            if (hasSelection(d, id)) try selectRange(w, id, 0, std.math.maxInt(u32), .none);
        },
        .setSelectionRange => {
            try bind.need(rt, c, 2);
            const from = try rt.toUint32(c.args[0]);
            const to = try rt.toUint32(c.args[1]);
            const way = if (c.arg(2) == .undefined) .none else try directionOf(rt, c.arg(2));
            try needRange(w, id);
            try selectRange(w, id, from, to, way);
        },
        .setRangeText => {
            try bind.need(rt, c, 1);
            if (c.args.len == 2) return rt.throwType("setRangeText takes one, three or four arguments", .{});
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            var from: u32 = 0;
            var to: u32 = 0;
            if (c.args.len > 2) {
                from = try rt.toUint32(c.args[1]);
                to = try rt.toUint32(c.args[2]);
            }
            const Mode = enum { select, start, end, preserve };
            const mode: Mode = if (c.arg(3) == .undefined) .preserve else blk: {
                const s = try bind.text(rt, c.arg(3));
                defer s.deinit();
                break :blk std.meta.stringToEnum(Mode, s.s) orelse return rt.throwType("'{s}' is not a selection mode", .{s.s[0..@min(s.s.len, 60)]});
            };
            try needRange(w, id);
            const was = try selection(w, id);
            if (c.args.len < 3) from, to = was;
            if (from > to) return exception.throw(w, .IndexSizeError, "The start is after the end", .{});
            const v = try typedOf(w, id);
            defer w.a.free(v);
            const end = units(v);
            from = @min(from, end);
            to = @min(to, end);
            const new = try std.mem.concat(w.a, u8, &.{ v[0..byteAt(v, from)], t.s, v[byteAt(v, to)..] });
            defer w.a.free(new);
            try store(w, id, new);
            const after = from + units(t.s);
            const moved = struct {
                /// Where a place in the old text is now.
                fn of(x: u32, a: u32, b: u32, z: u32, inside: u32) u32 {
                    return if (x > b) x - b + z else if (x > a) inside else x;
                }
            }.of;
            switch (mode) {
                .select => try selectRange(w, id, from, after, .none),
                .start => try selectRange(w, id, from, from, .none),
                .end => try selectRange(w, id, after, after, .none),
                .preserve => try selectRange(w, id, moved(was[0], from, to, after, from), moved(was[1], from, to, after, after), .none),
            }
        },
        .submit => try send(w, id, none),
        .requestSubmit => {
            const by = if (c.arg(0).isNullish()) none else try node.argument(rt, c.arg(0));
            if (by != none and (!isSubmit(d, by) or formOf(d, by) != id)) return rt.throwType("The specified element is not a submit button of this form", .{});
            try submit(w, id, by);
        },
        .reset => try reset(w, id),
        .add => try addOption(w, id, c),
        .item => {
            var n = try rt.toUint32(c.arg(0));
            var o = try nextOption(w, id, id);
            while (o != none and n > 0) : (n -= 1) o = try nextOption(w, id, o);
            return w.value(o);
        },
        .namedItem => {
            const t = try bind.text(rt, c.arg(0));
            defer t.deinit();
            if (t.s.len == 0) return .null;
            var o = try nextOption(w, id, id);
            while (o != none) : (o = try nextOption(w, id, o)) for ([_][]const u8{ "id", "name" }) |k| if (d.attr(o, k)) |x| if (std.mem.eql(u8, x, t.s)) return w.value(o);
            return .null;
        },
        .remove => {
            // Without an index it is the `remove` every element has.
            if (c.args.len == 0) {
                if (d.get(id).parent != none) try node.remove(w, id);
                return .undefined;
            }
            const o = try optionAt(w, id, try bind.long(rt, c.args[0]));
            if (o != none) try node.remove(w, o);
        },
    }
    return .undefined;
}

const Validity = struct {
    world: *World,
    object: *js.Object = undefined,
    id: NodeId,

    pub fn trace(v: *Validity, h: *js.Heap) void {
        v.world.keepTree(h, v.id);
    }
};

fn fault(rt: *Runtime, c: *const Call) Error!Value {
    const v = try bind.self(Validity, rt, c);
    const f = try faults(v.world, v.id);
    const i = c.native().magic;
    return bind.boolean(if (i == 0) f.count() == 0 else f.contains(@enumFromInt(i - 1)));
}

// ---- tables --------------------------------------------------------------------------------------------------------------------

fn a_(comptime g: Get, comptime writable: bool) bind.Attribute {
    return .{ .name = if (g == .htmlForm) "form" else @tagName(g), .get = get, .set = if (writable) put else null, .magic = @intFromEnum(g) };
}

fn m_(comptime x: Act, comptime len: u32) bind.Method {
    return .{ .name = @tagName(x), .f = act, .len = len, .magic = @intFromEnum(x) };
}

const value: bind.Attribute = .{ .name = "value", .get = getValue, .set = putValue };
const checks = [_]bind.Attribute{ a_(.form, false), a_(.willValidate, false), a_(.validationMessage, false), a_(.validity, false) };
const texts = [_]bind.Attribute{ a_(.selectionStart, true), a_(.selectionEnd, true), a_(.selectionDirection, true) };
const check_methods = [_]bind.Method{ m_(.checkValidity, 0), m_(.reportValidity, 0), m_(.setCustomValidity, 1) };
const text_methods = [_]bind.Method{ m_(.select, 0), m_(.setSelectionRange, 2), m_(.setRangeText, 1) };

pub fn attributesOf(comptime id: bind.Id) []const bind.Attribute {
    return switch (id) {
        .HTMLInputElement => &(checks ++ texts ++ [_]bind.Attribute{ value, a_(.checked, true), a_(.indeterminate, true), a_(.valueAsNumber, true), a_(.valueAsDate, true), a_(.files, true), a_(.list, false), a_(.labels, false) }),
        .HTMLTextAreaElement => &(checks ++ texts ++ [_]bind.Attribute{ value, a_(.type, false), a_(.defaultValue, true), a_(.textLength, false), a_(.labels, false) }),
        .HTMLSelectElement => &(checks ++ [_]bind.Attribute{ value, a_(.type, false), a_(.selectedIndex, true), a_(.length, true), a_(.options, false), a_(.selectedOptions, false), a_(.labels, false) }),
        .HTMLObjectElement => &checks,
        .HTMLButtonElement => &(checks ++ [_]bind.Attribute{ a_(.labels, false), .{ .name = "type", .get = get, .set = setType, .magic = @intFromEnum(Get.type) } }),
        .HTMLMeterElement, .HTMLProgressElement => &.{a_(.labels, false)},
        .HTMLLegendElement => &.{a_(.form, false)},
        .HTMLOptionElement => &.{ value, a_(.selected, true), a_(.index, false), a_(.text, true), a_(.label, true), a_(.form, false) },
        .HTMLOutputElement => &(checks ++ [_]bind.Attribute{ value, a_(.type, false), a_(.defaultValue, true), a_(.labels, false) }),
        .HTMLFieldSetElement => &(checks ++ [_]bind.Attribute{ a_(.type, false), .{ .name = "elements", .get = fieldsetElements } }),
        .HTMLFormElement => &.{ a_(.elements, false), a_(.length, false), a_(.action, true) },
        .HTMLDataListElement => &.{.{ .name = "options", .get = datalistOptions }},
        .HTMLLabelElement => &.{ a_(.htmlForm, false), a_(.control, false) },
        else => &.{},
    };
}

fn inFieldset(d: *const Document, _: NodeId, id: NodeId) bool {
    return isListed(d, id);
}

fn isAnyOption(d: *const Document, _: NodeId, id: NodeId) bool {
    return d.isHtml(id, .option);
}

fn datalistOptions(rt: *Runtime, c: *const Call) Error!Value {
    return collection.kept(bind.ofRuntime(rt), try element.this(rt, c), .options, .{ .where = isAnyOption });
}

fn fieldsetElements(rt: *Runtime, c: *const Call) Error!Value {
    return collection.kept(bind.ofRuntime(rt), try element.this(rt, c), .elements, .{ .where = inFieldset });
}

pub fn methodsOf(comptime id: bind.Id) []const bind.Method {
    return switch (id) {
        .HTMLInputElement => &(check_methods ++ text_methods ++ [_]bind.Method{ m_(.stepUp, 0), m_(.stepDown, 0) }),
        .HTMLTextAreaElement => &(check_methods ++ text_methods),
        .HTMLSelectElement => &(check_methods ++ [_]bind.Method{ m_(.add, 1), m_(.item, 1), m_(.namedItem, 1), m_(.remove, 0) }),
        .HTMLButtonElement, .HTMLOutputElement, .HTMLFieldSetElement, .HTMLObjectElement => &check_methods,
        .HTMLFormElement => &.{ m_(.checkValidity, 0), m_(.reportValidity, 0), m_(.submit, 0), m_(.requestSubmit, 0), m_(.reset, 0) },
        else => &.{},
    };
}

pub const interfaces = [_]bind.Interface{ .{
    .id = .ValidityState,
    .attributes = &blk: {
        const names = std.enums.values(Fault);
        var out: [names.len + 1]bind.Attribute = undefined;
        out[0] = .{ .name = "valid", .get = fault, .magic = 0 };
        for (names, 1..) |n, i| out[i] = .{ .name = @tagName(n), .get = fault, .magic = i };
        const all = out;
        break :blk all;
    },
} };
