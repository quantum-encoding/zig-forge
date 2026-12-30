//! `DOMException`, and throwing one from native code.

const std = @import("std");
const bind = @import("bind.zig");
const js = bind.js;
const World = @import("world.zig").World;

/// The names of Web IDL with their old numbers.
pub const Name = enum(u8) {
    IndexSizeError = 1,
    HierarchyRequestError = 3,
    WrongDocumentError = 4,
    InvalidCharacterError = 5,
    NoModificationAllowedError = 7,
    NotFoundError = 8,
    NotSupportedError = 9,
    InUseAttributeError = 10,
    InvalidStateError = 11,
    SyntaxError = 12,
    InvalidModificationError = 13,
    NamespaceError = 14,
    SecurityError = 18,
    NetworkError = 19,
    AbortError = 20,
    URLMismatchError = 21,
    QuotaExceededError = 22,
    TypeMismatchError = 17,
    TimeoutError = 23,
    InvalidNodeTypeError = 24,
    DataCloneError = 25,
    NotAllowedError = 0,
};

pub const DOMException = struct {
    world: *World,
    object: *js.Object = undefined,
    name: *js.string.String,
    message: *js.string.String,

    pub fn trace(e: *DOMException, h: *js.Heap) void {
        h.visit(&e.name.cell);
        h.visit(&e.message.cell);
    }
};

pub fn create(w: *World, name: Name, message: []const u8) bind.Error!js.Value {
    const m = try bind.string(w.rt, message);
    const n = try bind.name_(w.rt, @tagName(name));
    const e = try bind.makeAs(DOMException, w, .DOMException, .{ .world = w, .name = n.string, .message = m.string });
    return .{ .object = e.object };
}

pub fn copy(w: *World, e: *const DOMException) bind.Error!*js.Object {
    return (try bind.makeAs(DOMException, w, .DOMException, .{ .world = w, .name = e.name, .message = e.message })).object;
}

pub fn throw(w: *World, name: Name, comptime fmt: []const u8, args: anytype) bind.Error {
    var buf: [400]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    // What does not fit is left off; the text is for people.
    out.print(fmt, args) catch {};
    const v = create(w, name, out.buffered()) catch |e| return e;
    return w.rt.throwValue(v);
}

fn construct(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .DOMException);
    const m = if (c.arg(0) == .undefined) rt.empty_string else try rt.toStr(c.arg(0));
    try rt.heap.root(&m.cell);
    const n = if (c.arg(1) == .undefined) (try bind.name_(rt, "Error")).string else try rt.toStr(c.arg(1));
    try rt.heap.root(&n.cell);
    const e = try bind.make(DOMException, w, proto, .{ .world = w, .name = n, .message = m });
    return .{ .object = e.object };
}

fn get(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
    const e = try bind.self(DOMException, rt, c);
    switch (c.native().magic) {
        0 => return .{ .string = e.name },
        1 => return .{ .string = e.message },
        else => {
            const t = try bind.text(rt, .{ .string = e.name });
            defer t.deinit();
            const n = std.meta.stringToEnum(Name, t.s) orelse return bind.number(0);
            return bind.number(@intFromEnum(n));
        },
    }
}

pub const interfaces = [_]bind.Interface{.{
    .id = .DOMException,
    .construct = construct,
    .attributes = &.{
        .{ .name = "name", .get = get, .magic = 0 },
        .{ .name = "message", .get = get, .magic = 1 },
        .{ .name = "code", .get = get, .magic = 2 },
    },
    .constants = &.{
        .{ "INDEX_SIZE_ERR", 1 },      .{ "HIERARCHY_REQUEST_ERR", 3 },  .{ "WRONG_DOCUMENT_ERR", 4 },
        .{ "INVALID_CHARACTER_ERR", 5 }, .{ "NO_MODIFICATION_ALLOWED_ERR", 7 }, .{ "NOT_FOUND_ERR", 8 },
        .{ "NOT_SUPPORTED_ERR", 9 },   .{ "INVALID_STATE_ERR", 11 },     .{ "SYNTAX_ERR", 12 },
        .{ "NAMESPACE_ERR", 14 },      .{ "SECURITY_ERR", 18 },          .{ "NETWORK_ERR", 19 },
        .{ "ABORT_ERR", 20 },          .{ "TIMEOUT_ERR", 23 },           .{ "DATA_CLONE_ERR", 25 },
    },
}};
