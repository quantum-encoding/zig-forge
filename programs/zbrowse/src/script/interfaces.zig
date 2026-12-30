//! All interfaces of a page, parents before children.

const std = @import("std");
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const console = @import("console.zig");
const css_decl = @import("css_decl.zig");
const address = @import("address.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const abort = @import("abort.zig");
const blob = @import("blob.zig");
const loader = @import("loader.zig");
const request = @import("request.zig");
const stream = @import("stream.zig");
const xhr = @import("xhr.zig");
const exception = @import("exception.zig");
const handlers = @import("handlers.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const html_elements = @import("html.zig");
const loop = @import("loop.zig");
const message = @import("message.zig");
const input = @import("input.zig");
const node = @import("node.zig");
const observer = @import("observer.zig");
const custom = @import("custom.zig");
const shadow = @import("shadow.zig");
const internals = @import("internals.zig");
const svg = @import("svg.zig");
const attr = @import("attr.zig");
const cssom = @import("cssom.zig");
const range = @import("range.zig");
const markup = @import("markup.zig");
const animation = @import("animation.zig");
const reflect = @import("reflect.zig");
const window = @import("window.zig");
const World = @import("world.zig").World;

const styled = [_]bind.Attribute{
    .{ .name = "dataset", .get = element.dataset },
    .{ .name = "style", .get = css_decl.style, .set = css_decl.setStyle },
} ++ handlers.for_elements ++ html_elements.for_all;
const html = styled ++ html_elements.for_elements ++ geometry.html_attributes ++ reflect.of(.HTMLElement)[0..].*;

const plain = [_]bind.Interface{
    .{ .id = .Window, .parent = .EventTarget, .attributes = &(handlers.for_window ++ geometry.window_attributes ++ window.window_attributes), .methods = &(geometry.window_methods ++ loop.window_methods ++ message.window_methods ++ blob.window_methods ++ request.window_methods ++ range.window_methods ++ window.window_methods) },
    .{ .id = .HTMLElement, .parent = .Element, .construct = custom.construct, .attributes = &html, .methods = &(html_elements.methods_for_all ++ html_elements.methods_for_elements ++ internals.element_methods) },
    .{ .id = .SVGElement, .parent = .Element, .attributes = &(styled ++ svg.attributes), .methods = &html_elements.methods_for_all },
    .{ .id = .SVGGraphicsElement, .parent = .SVGElement },
    .{ .id = .SVGSVGElement, .parent = .SVGGraphicsElement },
    .{ .id = .MathMLElement, .parent = .Element },
    .{ .id = .HTMLMediaElement, .parent = .HTMLElement, .attributes = reflect.of(.HTMLMediaElement) ++ html_elements.attributesOf(.HTMLMediaElement), .methods = html_elements.methodsOf(.HTMLMediaElement) },
};

fn isLink(id: bind.Id) bool {
    return id == .HTMLAnchorElement or id == .HTMLAreaElement;
}

fn words(comptime id: bind.Id) []const bind.Attribute {
    return switch (id) {
        .HTMLAnchorElement, .HTMLAreaElement, .HTMLFormElement => &.{element.wordList("relList")},
        .HTMLLinkElement => &.{ element.wordList("relList"), element.wordList("sizes") },
        .HTMLOutputElement => &.{element.wordList("htmlFor")},
        .HTMLIFrameElement => &.{element.wordList("sandbox")},
        else => &.{},
    };
}

fn links(comptime id: bind.Id) []const bind.Attribute {
    return if (isLink(id)) &address.link_attributes else &.{};
}

/// The interfaces of single HTML elements.
const elements = blk: {
    @setEvalBranchQuota(2_000_000);
    var list: [std.enums.values(bind.Id).len]bind.Interface = undefined;
    var n: usize = 0;
    for (std.enums.values(bind.Id)) |id| {
        const name = @tagName(id);
        if (!std.mem.startsWith(u8, name, "HTML") or !std.mem.endsWith(u8, name, "Element")) continue;
        if (id == .HTMLElement or id == .HTMLMediaElement) continue;
        const own = (if (id == .HTMLStyleElement or id == .HTMLLinkElement) cssom.style_attributes else [_]bind.Attribute{}) ++ reflect.of(id) ++ forms.attributesOf(id) ++ html_elements.attributesOf(id) ++ links(id) ++ words(id) ++ (if (id == .HTMLScriptElement) loader.script_attributes else [_]bind.Attribute{});
        list[n] = .{
            .id = id,
            .attributes = if (id == .HTMLBodyElement) own ++ handlers.for_body else own,
            .methods = (if (id == .HTMLSlotElement) shadow.slot_methods else [_]bind.Method{}) ++ forms.methodsOf(id) ++ html_elements.methodsOf(id) ++ (if (isLink(id)) address.link_methods else [_]bind.Method{}),
            .statics = if (id == .HTMLScriptElement) &loader.script_statics else &.{},
            .parent = if (id == .HTMLAudioElement or id == .HTMLVideoElement) .HTMLMediaElement else .HTMLElement,
            .list = if (id == .HTMLFormElement or id == .HTMLSelectElement) .iterable else .no,
        };
        n += 1;
    }
    const found = list[0..n].*;
    break :blk found;
};

const all = custom.reactingAll(&(events.interfaces ++ exception.interfaces ++ abort.interfaces ++ node.interfaces ++ collection.interfaces ++ element.interfaces ++ css_decl.interfaces ++ geometry.interfaces ++ message.interfaces ++ forms.interfaces ++ @import("transfer.zig").interfaces ++ address.interfaces ++ window.interfaces ++ blob.interfaces ++ stream.interfaces ++ request.interfaces ++ observer.interfaces ++ animation.interfaces ++ xhr.interfaces ++ @import("reader.zig").interfaces ++ custom.interfaces ++ shadow.interfaces ++ internals.interfaces ++ loop.interfaces ++ attr.interfaces ++ cssom.interfaces ++ range.interfaces ++ markup.interfaces ++ plain ++ svg.interfaces ++ elements));

/// Methods whose names must not get in the way of a handler's variables.
fn unscopable(w: *World, id: bind.Id) bind.Error!void {
    const rt = w.rt;
    const p = w.protos.get(id).?;
    const o = try bind.js.Object.create(rt, null, .ordinary);
    try rt.heap.root(&o.cell);
    for ([_][]const u8{ "after", "append", "before", "prepend", "remove", "replaceChildren", "replaceWith", "slot" }) |n| {
        const k = try bind.keyOf(rt, n);
        if (try p.getOwn(rt, k) != null) try o.put(rt, k, .{ .bool = true }, .all);
    }
    try p.put(rt, rt.sym(.unscopables), .{ .object = o }, .config);
}

/// Give the page its interfaces, and make the global object its window.
pub fn install(w: *World) bind.Error!void {
    try bind.install(w, &all);
    const names = try bind.make(collection.Named, w, w.protos.get(.EventTarget).?, .{ .world = w });
    try names.object.put(w.rt, w.rt.sym(.toStringTag), .{ .string = try w.rt.intern(.{ .latin1 = "WindowProperties" }) }, .config);
    if (!try w.protos.get(.Window).?.setProto(w.rt, names.object)) unreachable;
    for ([_]bind.Id{ .Element, .CharacterData, .DocumentType, .Document, .DocumentFragment }) |id| try unscopable(w, id);
    if (!try w.rt.realm.global.setProto(w.rt, w.protos.get(.Window).?)) unreachable;
    try console.install(w);
    try @import("css_decl.zig").install(w);
    try html_elements.installNamed(w);
    try blob.install(w);
    try request.install(w);
    try custom.install(w);
    try internals.install(w);
    w.activation = &input.activation;
    const rt = w.rt;
    const g = rt.realm.global;
    try g.put(rt, try bind.keyOf(rt, "document"), .{ .object = (try w.wrap(0)).base.object }, .{ .enumerable = true });
    for ([_][]const u8{ "window", "self" }) |n| try g.put(rt, try bind.keyOf(rt, n), .{ .object = rt.realm.global_this }, .{ .enumerable = true });
}
