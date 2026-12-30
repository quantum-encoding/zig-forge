//! Properties that stand for attributes (HTML §2.6), for all interfaces in one table.

const std = @import("std");
const dom = @import("../html/dom.zig");
const url_mod = @import("../url.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const Kind = union(enum) {
    text,
    /// Null where the attribute is missing.
    nullable,
    /// Null where the attribute is missing, and any text where it is not.
    maybe,
    flag,
    /// With what a missing or malformed attribute counts as.
    long: i32,
    /// Below 1 counts as malformed.
    positive: i32,
    double: f64,
    url,
    /// Only these; the first is for a missing attribute, `bad` for another value.
    one_of: struct { of: []const []const u8, bad: ?[]const u8 = null },
};

const Row = struct { on: bind.Id, name: []const u8, kind: Kind = .text, attr: ?[]const u8 = null };

/// WAI-ARIA's `ARIAMixin`, of all elements: `ariaColCount` stands for `aria-colcount`.
const aria = blk: {
    const names = [_][]const u8{ "Atomic", "AutoComplete", "BrailleLabel", "BrailleRoleDescription", "Busy", "Checked", "ColCount", "ColIndex", "ColIndexText", "ColSpan", "Current", "Description", "Disabled", "Expanded", "HasPopup", "Hidden", "Invalid", "KeyShortcuts", "Label", "Level", "Live", "Modal", "MultiLine", "MultiSelectable", "Orientation", "Placeholder", "PosInSet", "Pressed", "ReadOnly", "Relevant", "Required", "RoleDescription", "RowCount", "RowIndex", "RowIndexText", "RowSpan", "Selected", "SetSize", "Sort", "ValueMax", "ValueMin", "ValueNow", "ValueText" };
    @setEvalBranchQuota(20_000);
    var out: [names.len + 1]Row = undefined;
    out[0] = .{ .on = .Element, .name = "role", .kind = .maybe };
    for (names, out[1..]) |n, *x| {
        var small: [n.len]u8 = undefined;
        for (n, &small) |c, *to| to.* = std.ascii.toLower(c);
        x.* = .{ .on = .Element, .name = "aria" ++ n, .kind = .maybe, .attr = "aria-" ++ small };
    }
    const found = out;
    break :blk found;
};

const cross_origin: Kind = .nullable;
const input_types: Kind = .{ .one_of = .{ .of = &.{ "text", "hidden", "search", "tel", "url", "email", "password", "date", "month", "week", "time", "datetime-local", "number", "range", "color", "checkbox", "radio", "file", "submit", "image", "reset", "button" } } };
const button_types: Kind = .{ .one_of = .{ .of = &.{ "submit", "reset", "button" } } };
const methods_: Kind = .{ .one_of = .{ .of = &.{ "get", "post", "dialog" } } };
const enctypes: Kind = .{ .one_of = .{ .of = &.{ "application/x-www-form-urlencoded", "multipart/form-data", "text/plain" } } };
const lazy: Kind = .{ .one_of = .{ .of = &.{ "eager", "lazy" } } };

const rows = aria ++ [_]Row{
    .{ .on = .HTMLElement, .name = "title" },
    .{ .on = .HTMLElement, .name = "lang" },
    .{ .on = .HTMLElement, .name = "dir", .kind = .{ .one_of = .{ .of = &.{ "", "ltr", "rtl", "auto" } } } },
    .{ .on = .HTMLElement, .name = "hidden", .kind = .flag },
    .{ .on = .HTMLElement, .name = "inert", .kind = .flag },
    .{ .on = .HTMLElement, .name = "autofocus", .kind = .flag },
    .{ .on = .HTMLElement, .name = "accessKey" },
    .{ .on = .HTMLElement, .name = "nonce" },
    .{ .on = .HTMLElement, .name = "inputMode", .kind = .{ .one_of = .{ .of = &.{ "", "none", "text", "tel", "url", "email", "numeric", "decimal", "search" } } } },
    .{ .on = .HTMLElement, .name = "enterKeyHint", .kind = .{ .one_of = .{ .of = &.{ "", "enter", "done", "go", "next", "previous", "search", "send" } } } },
    .{ .on = .HTMLElement, .name = "contentEditable", .kind = .{ .one_of = .{ .of = &.{ "inherit", "true", "false", "plaintext-only" } } } },

    .{ .on = .HTMLAnchorElement, .name = "href", .kind = .url },
    .{ .on = .HTMLAnchorElement, .name = "target" },
    .{ .on = .HTMLAnchorElement, .name = "rel" },
    .{ .on = .HTMLAnchorElement, .name = "download" },
    .{ .on = .HTMLAnchorElement, .name = "hreflang" },
    .{ .on = .HTMLAnchorElement, .name = "type" },
    .{ .on = .HTMLAnchorElement, .name = "ping" },
    .{ .on = .HTMLAnchorElement, .name = "referrerPolicy" },
    .{ .on = .HTMLAreaElement, .name = "href", .kind = .url },
    .{ .on = .HTMLAreaElement, .name = "alt" },
    .{ .on = .HTMLAreaElement, .name = "coords" },
    .{ .on = .HTMLAreaElement, .name = "shape" },
    .{ .on = .HTMLAreaElement, .name = "target" },
    .{ .on = .HTMLAreaElement, .name = "rel" },
    .{ .on = .HTMLBaseElement, .name = "href", .kind = .url },
    .{ .on = .HTMLBaseElement, .name = "target" },
    .{ .on = .HTMLQuoteElement, .name = "cite", .kind = .url },
    .{ .on = .HTMLModElement, .name = "cite", .kind = .url },
    .{ .on = .HTMLModElement, .name = "dateTime" },
    .{ .on = .HTMLTimeElement, .name = "dateTime" },
    .{ .on = .HTMLDataElement, .name = "value" },
    .{ .on = .HTMLSlotElement, .name = "name" },
    .{ .on = .HTMLMapElement, .name = "name" },
    .{ .on = .HTMLParagraphElement, .name = "align" },
    .{ .on = .HTMLDivElement, .name = "align" },

    .{ .on = .HTMLImageElement, .name = "src", .kind = .url },
    .{ .on = .HTMLImageElement, .name = "alt" },
    .{ .on = .HTMLImageElement, .name = "srcset" },
    .{ .on = .HTMLImageElement, .name = "sizes" },
    .{ .on = .HTMLImageElement, .name = "crossOrigin", .kind = cross_origin },
    .{ .on = .HTMLImageElement, .name = "useMap" },
    .{ .on = .HTMLImageElement, .name = "isMap", .kind = .flag },
    .{ .on = .HTMLImageElement, .name = "loading", .kind = lazy },
    .{ .on = .HTMLImageElement, .name = "decoding", .kind = .{ .one_of = .{ .of = &.{ "auto", "sync", "async" } } } },
    .{ .on = .HTMLImageElement, .name = "fetchPriority", .kind = .{ .one_of = .{ .of = &.{ "auto", "high", "low" } } } },
    .{ .on = .HTMLImageElement, .name = "referrerPolicy" },
    .{ .on = .HTMLSourceElement, .name = "src", .kind = .url },
    .{ .on = .HTMLSourceElement, .name = "srcset" },
    .{ .on = .HTMLSourceElement, .name = "sizes" },
    .{ .on = .HTMLSourceElement, .name = "media" },
    .{ .on = .HTMLSourceElement, .name = "type" },
    .{ .on = .HTMLMediaElement, .name = "src", .kind = .url },
    .{ .on = .HTMLMediaElement, .name = "crossOrigin", .kind = cross_origin },
    .{ .on = .HTMLMediaElement, .name = "preload" },
    .{ .on = .HTMLMediaElement, .name = "autoplay", .kind = .flag },
    .{ .on = .HTMLMediaElement, .name = "loop", .kind = .flag },
    .{ .on = .HTMLMediaElement, .name = "controls", .kind = .flag },
    .{ .on = .HTMLMediaElement, .name = "defaultMuted", .kind = .flag, .attr = "muted" },
    .{ .on = .HTMLVideoElement, .name = "poster", .kind = .url },
    .{ .on = .HTMLVideoElement, .name = "playsInline", .kind = .flag },
    .{ .on = .HTMLVideoElement, .name = "width", .kind = .{ .long = 0 } },
    .{ .on = .HTMLVideoElement, .name = "height", .kind = .{ .long = 0 } },
    .{ .on = .HTMLTrackElement, .name = "src", .kind = .url },
    .{ .on = .HTMLTrackElement, .name = "kind" },
    .{ .on = .HTMLTrackElement, .name = "label" },
    .{ .on = .HTMLTrackElement, .name = "srclang" },
    .{ .on = .HTMLTrackElement, .name = "default", .kind = .flag },
    .{ .on = .HTMLCanvasElement, .name = "width", .kind = .{ .long = 300 } },
    .{ .on = .HTMLCanvasElement, .name = "height", .kind = .{ .long = 150 } },
    .{ .on = .HTMLIFrameElement, .name = "src", .kind = .url },
    .{ .on = .HTMLIFrameElement, .name = "srcdoc" },
    .{ .on = .HTMLIFrameElement, .name = "name" },
    .{ .on = .HTMLIFrameElement, .name = "allow" },
    .{ .on = .HTMLIFrameElement, .name = "allowFullscreen", .kind = .flag },
    .{ .on = .HTMLIFrameElement, .name = "width" },
    .{ .on = .HTMLIFrameElement, .name = "height" },
    .{ .on = .HTMLIFrameElement, .name = "loading", .kind = lazy },
    .{ .on = .HTMLIFrameElement, .name = "referrerPolicy" },
    .{ .on = .HTMLEmbedElement, .name = "src", .kind = .url },
    .{ .on = .HTMLEmbedElement, .name = "type" },
    .{ .on = .HTMLEmbedElement, .name = "width" },
    .{ .on = .HTMLEmbedElement, .name = "height" },
    .{ .on = .HTMLObjectElement, .name = "data", .kind = .url },
    .{ .on = .HTMLObjectElement, .name = "type" },
    .{ .on = .HTMLObjectElement, .name = "name" },

    .{ .on = .HTMLScriptElement, .name = "src", .kind = .url },
    .{ .on = .HTMLScriptElement, .name = "type" },
    .{ .on = .HTMLScriptElement, .name = "noModule", .kind = .flag },
    .{ .on = .HTMLScriptElement, .name = "defer", .kind = .flag },
    .{ .on = .HTMLScriptElement, .name = "crossOrigin", .kind = cross_origin },
    .{ .on = .HTMLScriptElement, .name = "integrity" },
    .{ .on = .HTMLScriptElement, .name = "referrerPolicy" },
    .{ .on = .HTMLScriptElement, .name = "fetchPriority", .kind = .{ .one_of = .{ .of = &.{ "auto", "high", "low" } } } },
    .{ .on = .HTMLLinkElement, .name = "href", .kind = .url },
    .{ .on = .HTMLLinkElement, .name = "rel" },
    .{ .on = .HTMLLinkElement, .name = "as" },
    .{ .on = .HTMLLinkElement, .name = "media" },
    .{ .on = .HTMLLinkElement, .name = "type" },
    .{ .on = .HTMLLinkElement, .name = "hreflang" },
    .{ .on = .HTMLLinkElement, .name = "integrity" },
    .{ .on = .HTMLLinkElement, .name = "crossOrigin", .kind = cross_origin },
    .{ .on = .HTMLLinkElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLLinkElement, .name = "referrerPolicy" },
    .{ .on = .HTMLLinkElement, .name = "fetchPriority", .kind = .{ .one_of = .{ .of = &.{ "auto", "high", "low" } } } },
    .{ .on = .HTMLStyleElement, .name = "media" },
    .{ .on = .HTMLStyleElement, .name = "type" },
    .{ .on = .HTMLMetaElement, .name = "name" },
    .{ .on = .HTMLMetaElement, .name = "content" },
    .{ .on = .HTMLMetaElement, .name = "httpEquiv", .attr = "http-equiv" },
    .{ .on = .HTMLMetaElement, .name = "media" },

    .{ .on = .HTMLInputElement, .name = "type", .kind = input_types },
    .{ .on = .HTMLInputElement, .name = "name" },
    .{ .on = .HTMLInputElement, .name = "placeholder" },
    .{ .on = .HTMLInputElement, .name = "pattern" },
    .{ .on = .HTMLInputElement, .name = "min" },
    .{ .on = .HTMLInputElement, .name = "max" },
    .{ .on = .HTMLInputElement, .name = "step" },
    .{ .on = .HTMLInputElement, .name = "accept" },
    .{ .on = .HTMLInputElement, .name = "autocomplete" },
    .{ .on = .HTMLInputElement, .name = "alt" },
    .{ .on = .HTMLInputElement, .name = "src", .kind = .url },
    .{ .on = .HTMLInputElement, .name = "formMethod", .kind = methods_ },
    .{ .on = .HTMLInputElement, .name = "defaultValue", .attr = "value" },
    .{ .on = .HTMLInputElement, .name = "defaultChecked", .kind = .flag, .attr = "checked" },
    .{ .on = .HTMLInputElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLInputElement, .name = "required", .kind = .flag },
    .{ .on = .HTMLInputElement, .name = "readOnly", .kind = .flag },
    .{ .on = .HTMLInputElement, .name = "multiple", .kind = .flag },
    .{ .on = .HTMLInputElement, .name = "formNoValidate", .kind = .flag },
    .{ .on = .HTMLInputElement, .name = "size", .kind = .{ .positive = 20 } },
    .{ .on = .HTMLInputElement, .name = "maxLength", .kind = .{ .long = -1 } },
    .{ .on = .HTMLInputElement, .name = "minLength", .kind = .{ .long = -1 } },
    .{ .on = .HTMLButtonElement, .name = "type", .kind = button_types },
    .{ .on = .HTMLButtonElement, .name = "name" },
    .{ .on = .HTMLButtonElement, .name = "value" },
    .{ .on = .HTMLButtonElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLButtonElement, .name = "formMethod", .kind = methods_ },
    .{ .on = .HTMLButtonElement, .name = "formNoValidate", .kind = .flag },
    .{ .on = .HTMLSelectElement, .name = "name" },
    .{ .on = .HTMLSelectElement, .name = "autocomplete" },
    .{ .on = .HTMLSelectElement, .name = "multiple", .kind = .flag },
    .{ .on = .HTMLSelectElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLSelectElement, .name = "required", .kind = .flag },
    .{ .on = .HTMLSelectElement, .name = "size", .kind = .{ .long = 0 } },
    .{ .on = .HTMLOptionElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLOptionElement, .name = "defaultSelected", .kind = .flag, .attr = "selected" },
    .{ .on = .HTMLOptGroupElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLOptGroupElement, .name = "label" },
    .{ .on = .HTMLTextAreaElement, .name = "name" },
    .{ .on = .HTMLTextAreaElement, .name = "placeholder" },
    .{ .on = .HTMLTextAreaElement, .name = "autocomplete" },
    .{ .on = .HTMLTextAreaElement, .name = "wrap" },
    .{ .on = .HTMLTextAreaElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLTextAreaElement, .name = "required", .kind = .flag },
    .{ .on = .HTMLTextAreaElement, .name = "readOnly", .kind = .flag },
    .{ .on = .HTMLTextAreaElement, .name = "rows", .kind = .{ .positive = 2 } },
    .{ .on = .HTMLTextAreaElement, .name = "cols", .kind = .{ .positive = 20 } },
    .{ .on = .HTMLTextAreaElement, .name = "maxLength", .kind = .{ .long = -1 } },
    .{ .on = .HTMLTextAreaElement, .name = "minLength", .kind = .{ .long = -1 } },
    .{ .on = .HTMLLabelElement, .name = "htmlFor", .attr = "for" },
    .{ .on = .HTMLOutputElement, .name = "name" },
    .{ .on = .HTMLFieldSetElement, .name = "name" },
    .{ .on = .HTMLFieldSetElement, .name = "disabled", .kind = .flag },
    .{ .on = .HTMLFormElement, .name = "name" },
    .{ .on = .HTMLFormElement, .name = "target" },
    .{ .on = .HTMLFormElement, .name = "rel" },
    .{ .on = .HTMLFormElement, .name = "autocomplete", .kind = .{ .one_of = .{ .of = &.{ "on", "off" } } } },
    .{ .on = .HTMLFormElement, .name = "acceptCharset", .attr = "accept-charset" },
    .{ .on = .HTMLFormElement, .name = "method", .kind = methods_ },
    .{ .on = .HTMLFormElement, .name = "enctype", .kind = enctypes },
    .{ .on = .HTMLFormElement, .name = "noValidate", .kind = .flag },

    .{ .on = .HTMLDetailsElement, .name = "open", .kind = .flag },
    .{ .on = .HTMLDetailsElement, .name = "name" },
    .{ .on = .HTMLDialogElement, .name = "open", .kind = .flag },
    .{ .on = .HTMLOListElement, .name = "start", .kind = .{ .long = 1 } },
    .{ .on = .HTMLOListElement, .name = "reversed", .kind = .flag },
    .{ .on = .HTMLOListElement, .name = "type" },
    .{ .on = .HTMLLIElement, .name = "value", .kind = .{ .long = 0 } },
    .{ .on = .HTMLTableCellElement, .name = "colSpan", .kind = .{ .positive = 1 } },
    .{ .on = .HTMLTableCellElement, .name = "rowSpan", .kind = .{ .long = 1 } },
    .{ .on = .HTMLTableCellElement, .name = "headers" },
    .{ .on = .HTMLTableCellElement, .name = "scope" },
    .{ .on = .HTMLTableCellElement, .name = "abbr" },
    .{ .on = .HTMLTableColElement, .name = "span", .kind = .{ .positive = 1 } },
    .{ .on = .HTMLProgressElement, .name = "max", .kind = .{ .double = 1 } },
    .{ .on = .HTMLMeterElement, .name = "value", .kind = .{ .double = 0 } },
    .{ .on = .HTMLMeterElement, .name = "min", .kind = .{ .double = 0 } },
    .{ .on = .HTMLMeterElement, .name = "max", .kind = .{ .double = 1 } },
    .{ .on = .HTMLMeterElement, .name = "low", .kind = .{ .double = 0 } },
    .{ .on = .HTMLMeterElement, .name = "high", .kind = .{ .double = 1 } },
    .{ .on = .HTMLMeterElement, .name = "optimum", .kind = .{ .double = 0.5 } },

    .{ .on = .SVGElement, .name = "nonce" },
};

/// The attribute of each row: the property's name in small letters, unless it says otherwise.
const attrs = blk: {
    @setEvalBranchQuota(40_000);
    var out: [rows.len][]const u8 = undefined;
    for (rows, 0..) |r, i| {
        if (r.attr) |a| {
            out[i] = a;
            continue;
        }
        var buf: [r.name.len]u8 = undefined;
        for (r.name, 0..) |c, k| buf[k] = std.ascii.toLower(c);
        const final = buf;
        out[i] = &final;
    }
    const all = out;
    break :blk all;
};

/// The rows of one interface, as its attributes.
pub fn of(comptime id: bind.Id) []const bind.Attribute {
    comptime {
        @setEvalBranchQuota(40_000);
        var out: []const bind.Attribute = &.{};
        for (rows, 0..) |r, i| if (r.on == id) {
            out = out ++ [_]bind.Attribute{.{ .name = r.name, .get = get, .set = set, .magic = i }};
        };
        return out;
    }
}

/// An address in the page, resolved. Null when it is none. Owned by `a`.
pub fn resolve(w: *World, a: std.mem.Allocator, s: []const u8) error{OutOfMemory}!?url_mod.Url {
    const base = try w.base();
    return url_mod.parse(a, s, base) catch |e| switch (e) {
        error.InvalidUrl => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn urlValue(w: *World, s: []const u8) Error!Value {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try resolve(w, arena.allocator(), s) orelse return bind.string(w.rt, s);
    return bind.string(w.rt, try u.toString(arena.allocator()));
}

/// "Rules for parsing integers": leading space, a sign, digits, then anything.
pub fn integer(s_in: []const u8) ?i32 {
    const s = std.mem.trimStart(u8, s_in, " \t\n\x0c\r");
    var i: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
    const from = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == from) return null;
    return std.fmt.parseInt(i32, if (s[0] == '+') s[1..i] else s[0..i], 10) catch null;
}

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const i = c.native().magic;
    const v = w.doc.attr(id, attrs[i]);
    switch (rows[i].kind) {
        .text => return bind.string(rt, v orelse ""),
        .nullable => return if (v) |s| bind.string(rt, if (std.ascii.eqlIgnoreCase(s, "use-credentials")) s else "anonymous") else .null,
        .maybe => return if (v) |s| bind.string(rt, s) else .null,
        .flag => return bind.boolean(v != null),
        .url => return if (v) |s| urlValue(w, s) else bind.string(rt, ""),
        .long => |d| return bind.number(if (v) |s| integer(s) orelse d else d),
        .positive => |d| {
            const n = if (v) |s| integer(s) orelse d else d;
            return bind.number(if (n < 1) d else n);
        },
        .double => |d| {
            const x = std.fmt.parseFloat(f64, std.mem.trim(u8, v orelse return bind.number(d), " \t\n")) catch d;
            return bind.number(if (std.math.isFinite(x)) x else d);
        },
        .one_of => |o| {
            const s = v orelse return bind.name_(rt, o.of[0]);
            for (o.of) |x| if (std.ascii.eqlIgnoreCase(x, s)) return bind.name_(rt, x);
            return bind.name_(rt, o.bad orelse o.of[0]);
        },
    }
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const i = c.native().magic;
    const name = attrs[i];
    const v = c.arg(0);
    var buf: [64]u8 = undefined;
    switch (rows[i].kind) {
        .flag => return done(if (rt.toBoolean(v)) element.setAttr(w, id, .none, name, "") else element.removeAttr(w, id, .none, name)),
        .nullable, .maybe => if (v.isNullish()) return done(element.removeAttr(w, id, .none, name)),
        .long, .positive => {
            const n = try rt.toInt32(v);
            return done(element.setAttr(w, id, .none, name, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable)); // zig-lens-ignore: CATCH-UNREACHABLE an i32 has at most 11 characters
        },
        .double => _ = try bind.finite(rt, v),
        else => {},
    }
    const t = try bind.text(rt, v);
    defer t.deinit();
    return done(element.setAttr(w, id, .none, name, t.s));
}

fn done(r: Error!void) Error!Value {
    try r;
    return .undefined;
}
