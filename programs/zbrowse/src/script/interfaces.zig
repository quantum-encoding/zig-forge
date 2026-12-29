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
const exception = @import("exception.zig");
const handlers = @import("handlers.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const html_elements = @import("html.zig");
const loop = @import("loop.zig");
const message = @import("message.zig");
const node = @import("node.zig");
const reflect = @import("reflect.zig");
const World = @import("world.zig").World;

const styled = [_]bind.Attribute{
    .{ .name = "dataset", .get = element.dataset },
    .{ .name = "style", .get = css_decl.style, .set = css_decl.setStyle },
} ++ handlers.for_elements;
const html = styled ++ geometry.html_attributes ++ reflect.of(.HTMLElement)[0..].*;

const plain = [_]bind.Interface{
    .{ .id = .Window, .parent = .EventTarget, .attributes = &(handlers.for_window ++ geometry.window_attributes), .methods = &(geometry.window_methods ++ loop.window_methods ++ message.window_methods) },
    .{ .id = .HTMLElement, .parent = .Element, .attributes = &html },
    .{ .id = .SVGElement, .parent = .Element, .attributes = &styled },
    .{ .id = .SVGGraphicsElement, .parent = .SVGElement },
    .{ .id = .SVGSVGElement, .parent = .SVGGraphicsElement },
    .{ .id = .MathMLElement, .parent = .Element },
    .{ .id = .HTMLMediaElement, .parent = .HTMLElement, .attributes = reflect.of(.HTMLMediaElement) },
};

fn isLink(id: bind.Id) bool {
    return id == .HTMLAnchorElement or id == .HTMLAreaElement;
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
        const own = reflect.of(id) ++ forms.attributesOf(id) ++ html_elements.attributesOf(id) ++ links(id);
        list[n] = .{
            .id = id,
            .attributes = if (id == .HTMLBodyElement) own ++ handlers.for_body else own,
            .methods = forms.methodsOf(id) ++ html_elements.methodsOf(id) ++ (if (isLink(id)) address.link_methods else [_]bind.Method{}),
            .parent = if (id == .HTMLAudioElement or id == .HTMLVideoElement) .HTMLMediaElement else .HTMLElement,
        };
        n += 1;
    }
    const found = list[0..n].*;
    break :blk found;
};

const all = events.interfaces ++ exception.interfaces ++ abort.interfaces ++ node.interfaces ++ collection.interfaces ++ element.interfaces ++ css_decl.interfaces ++ geometry.interfaces ++ message.interfaces ++ forms.interfaces ++ address.interfaces ++ plain ++ elements;

/// Give the page its interfaces, and make the global object its window.
pub fn install(w: *World) bind.Error!void {
    try bind.install(w, &all);
    if (!try w.rt.realm.global.setProto(w.rt, w.protos.get(.Window).?)) unreachable;
    try console.install(w);
    const rt = w.rt;
    const g = rt.realm.global;
    try g.put(rt, try bind.keyOf(rt, "document"), .{ .object = (try w.wrap(0)).base.object }, .{ .enumerable = true });
    for ([_][]const u8{ "window", "self" }) |n| try g.put(rt, try bind.keyOf(rt, n), .{ .object = rt.realm.global_this }, .{ .enumerable = true });
}
