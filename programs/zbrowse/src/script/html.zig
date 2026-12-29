//! What single HTML elements can do beyond their attributes.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const forms = @import("forms.zig");
const node = @import("node.zig");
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
    switch (@as(Dialog, @enumFromInt(c.native().magic))) {
        .show, .showModal => |how| {
            if (open) return if (how == .show) .undefined else exception.throw(w, .InvalidStateError, "The dialog is already open", .{});
            if (how == .showModal and !w.doc.isConnected(id)) return exception.throw(w, .InvalidStateError, "The dialog is not in a document", .{});
            try element.setAttr(w, id, .none, "open", "");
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

pub fn attributesOf(comptime id: bind.Id) []const bind.Attribute {
    return switch (id) {
        .HTMLDialogElement => &.{.{ .name = "returnValue", .get = dialog, .set = setReturnValue, .magic = @intFromEnum(Dialog.returnValue) }},
        else => &.{},
    };
}

pub fn methodsOf(comptime id: bind.Id) []const bind.Method {
    return switch (id) {
        .HTMLDialogElement => &.{
            .{ .name = "show", .f = dialog, .magic = @intFromEnum(Dialog.show) },
            .{ .name = "showModal", .f = dialog, .magic = @intFromEnum(Dialog.showModal) },
            .{ .name = "close", .f = dialog, .magic = @intFromEnum(Dialog.close) },
        },
        else => &.{},
    };
}
