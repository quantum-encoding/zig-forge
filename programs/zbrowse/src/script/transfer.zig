//! `DataTransfer`, which carries what is dragged or pasted, and `FileList`. Nothing is dragged or
//! pasted into a page here; scripts make these to put files into a field and to test their handlers.

const std = @import("std");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Object = js.Object;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

/// The files of a field or of a `DataTransfer`, in order.
pub const Files = struct {
    world: *World,
    object: *Object = undefined,
    list: std.ArrayList(*Object) = .empty,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = refuse, .keys = keys };

    pub fn trace(f: *Files, h: *js.Heap) void {
        for (f.list.items) |o| h.visit(&o.cell);
    }

    pub fn deinit(f: *Files) void {
        f.list.deinit(f.world.a);
    }

    fn of(o: *Object) *Files {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    fn getOwn(_: *Runtime, o: *Object, k: js.Key) Error!?js.Prop {
        const list = of(o).list.items;
        if (k != .index or k.index >= list.len) return null;
        return .{ .value = .{ .object = list[k.index] }, .attr = .{ .enumerable = true, .configurable = true } };
    }

    fn refuse(_: *Runtime, _: *Object, k: js.Key, _: Value) Error!?bool {
        return if (k == .index) false else null;
    }

    fn keys(rt: *Runtime, o: *Object, out: *std.ArrayList(js.Key)) Error!void {
        for (0..of(o).list.items.len) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
    }
};

pub fn newFiles(w: *World) Error!*Files {
    return bind.makeAs(Files, w, .FileList, .{ .world = w });
}

fn count(rt: *Runtime, c: *const Call) Error!Value {
    return bind.number((try bind.self(Files, rt, c)).list.items.len);
}

fn item(rt: *Runtime, c: *const Call) Error!Value {
    const f = try bind.self(Files, rt, c);
    try bind.need(rt, c, 1);
    const i = try rt.toUint32(c.args[0]);
    return if (i < f.list.items.len) .{ .object = f.list.items[i] } else .null;
}

/// One thing carried: a file, or a text and its type. Owned by `Transfer`.
const Thing = struct { kind: ?*js.string.String, value: Value };

const Transfer = struct {
    world: *World,
    object: *Object = undefined,
    things: std.ArrayList(Thing) = .empty,
    files: ?*Object = null,
    items: ?*Object = null,
    /// `dropEffect` and `effectAllowed`.
    effects: [2][]const u8 = .{ "none", "none" },

    pub fn trace(t: *Transfer, h: *js.Heap) void {
        for (t.things.items) |x| {
            if (x.kind) |s| h.visit(&s.cell);
            h.visitValue(x.value);
        }
        for ([_]?*Object{ t.files, t.items }) |o| if (o) |x| h.visit(&x.cell);
    }

    pub fn deinit(t: *Transfer) void {
        t.things.deinit(t.world.a);
    }

    fn isFile(x: Thing) bool {
        return x.kind == null;
    }

    fn typeOf(t: *Transfer, x: Thing) Error!Value {
        const b = bind.cast(blob.Blob, x.value);
        return if (x.kind) |s| .{ .string = s } else bind.string(t.world.rt, b.?.kind);
    }

    /// The same object each time, as long as the files are the same.
    fn fileList(t: *Transfer) Error!*Object {
        if (t.files) |o| return o;
        const f = try newFiles(t.world);
        for (t.things.items) |x| if (isFile(x)) try f.list.append(t.world.a, x.value.object);
        t.files = f.object;
        return f.object;
    }

    fn changed(t: *Transfer, file: bool) void {
        if (file) t.files = null;
    }

    fn put(t: *Transfer, kind: ?*js.string.String, v: Value) Error!void {
        try t.things.append(t.world.a, .{ .kind = kind, .value = v });
        t.changed(kind == null);
    }

    fn textAt(t: *Transfer, kind: *js.string.String) Error!?usize {
        for (t.things.items, 0..) |x, i| if (x.kind) |s| if (try js.string.eql(t.world.rt, s, kind)) return i;
        return null;
    }
};

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return .{ .object = (try bind.make(Transfer, w, try bind.protoFor(w, c, .DataTransfer), .{ .world = w })).object };
}

pub fn isTransfer(v: Value) bool {
    return bind.cast(Transfer, v) != null;
}

/// A type in small letters, with the two short names there are written out.
fn format(rt: *Runtime, v: Value, urls: *bool) Error!*js.string.String {
    const t = try bind.text(rt, v);
    defer t.deinit();
    const a = bind.ofRuntime(rt).a;
    const low = try std.ascii.allocLowerString(a, t.s);
    defer a.free(low);
    urls.* = std.mem.eql(u8, low, "url");
    const s = try bind.string(rt, if (urls.*) "text/uri-list" else if (std.mem.eql(u8, low, "text")) "text/plain" else low);
    try rt.rootValue(s);
    return s.string;
}

const Act = enum { setData, getData, clearData, setDragImage };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Transfer, rt, c);
    const w = t.world;
    const what: Act = @enumFromInt(c.native().magic);
    var urls = false;
    switch (what) {
        .setDragImage => try bind.need(rt, c, 3),
        .clearData => {
            const kind = if (c.arg(0) == .undefined) null else try format(rt, c.args[0], &urls);
            var i: usize = 0;
            while (i < t.things.items.len) {
                const s = t.things.items[i].kind;
                if (s != null and (kind == null or try js.string.eql(rt, s.?, kind.?))) _ = t.things.orderedRemove(i) else i += 1;
            }
        },
        .setData => {
            try bind.need(rt, c, 2);
            const kind = try format(rt, c.args[0], &urls);
            const v: Value = .{ .string = try rt.toStr(c.args[1]) };
            if (try t.textAt(kind)) |i| _ = t.things.orderedRemove(i);
            try t.put(kind, v);
        },
        .getData => {
            try bind.need(rt, c, 1);
            const kind = try format(rt, c.args[0], &urls);
            const v = t.things.items[try t.textAt(kind) orelse return .{ .string = rt.empty_string }].value;
            if (!urls) return v;
            // The first address of the list; lines with # are remarks.
            const s = try bind.text(rt, v);
            defer s.deinit();
            var it = std.mem.tokenizeAny(u8, s.s, "\r\n");
            while (it.next()) |line| if (line[0] != '#') return bind.string(w.rt, std.mem.trim(u8, line, " \t"));
            return .{ .string = rt.empty_string };
        },
    }
    return .undefined;
}

const Get = enum { dropEffect, effectAllowed, items, types, files };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Transfer, rt, c);
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .dropEffect => return bind.name_(rt, t.effects[0]),
        .effectAllowed => return bind.name_(rt, t.effects[1]),
        .files => return .{ .object = try t.fileList() },
        .items => {
            if (t.items == null) t.items = (try bind.makeAs(Items, t.world, .DataTransferItemList, .{ .world = t.world, .of = t.object })).object;
            return .{ .object = t.items.? };
        },
        .types => {
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(t.world.a);
            var files = false;
            for (t.things.items) |x| if (x.kind) |s| try list.append(t.world.a, .{ .string = s }) else {
                files = true;
            };
            if (files) try list.append(t.world.a, try bind.name_(rt, "Files"));
            return bind.frozen(rt, list.items);
        },
    }
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Transfer, rt, c);
    const v = try bind.text(rt, c.arg(0));
    defer v.deinit();
    const drop = [_][]const u8{ "none", "copy", "link", "move" };
    const allowed = drop ++ [_][]const u8{ "copyLink", "copyMove", "linkMove", "all", "uninitialized" };
    const i: usize = @intFromEnum(@as(Get, @enumFromInt(c.native().magic)));
    for (if (i == 0) @as([]const []const u8, &drop) else &allowed) |n| if (std.mem.eql(u8, n, v.s)) {
        t.effects[i] = n;
    };
    return .undefined;
}

/// `DataTransfer.items`.
const Items = struct {
    world: *World,
    object: *Object = undefined,
    of: *Object,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = refuse, .keys = keys };

    pub fn trace(x: *Items, h: *js.Heap) void {
        h.visit(&x.of.cell);
    }

    fn transfer(x: *const Items) *Transfer {
        return bind.cast(Transfer, .{ .object = x.of }).?;
    }

    fn from(o: *Object) *Items {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    fn getOwn(_: *Runtime, o: *Object, k: js.Key) Error!?js.Prop {
        const x = from(o);
        const t = x.transfer();
        if (k != .index or k.index >= t.things.items.len) return null;
        const v = try bind.makeAs(Item, x.world, .DataTransferItem, .{ .world = x.world, .thing = t.things.items[k.index] });
        return .{ .value = .{ .object = v.object }, .attr = .{ .enumerable = true, .configurable = true } };
    }

    fn refuse(_: *Runtime, _: *Object, k: js.Key, _: Value) Error!?bool {
        return if (k == .index) false else null;
    }

    fn keys(rt: *Runtime, o: *Object, out: *std.ArrayList(js.Key)) Error!void {
        for (0..from(o).transfer().things.items.len) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
    }
};

fn itemCount(rt: *Runtime, c: *const Call) Error!Value {
    return bind.number((try bind.self(Items, rt, c)).transfer().things.items.len);
}

const Change = enum { add, remove, clear };

fn change(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Items, rt, c);
    const t = x.transfer();
    switch (@as(Change, @enumFromInt(c.native().magic))) {
        .clear => {
            t.things.clearRetainingCapacity();
            t.changed(true);
        },
        .remove => {
            try bind.need(rt, c, 1);
            const i = try rt.toUint32(c.args[0]);
            if (i < t.things.items.len) t.changed(Transfer.isFile(t.things.orderedRemove(i)));
        },
        .add => {
            try bind.need(rt, c, 1);
            if (c.args.len == 1) {
                if (!blob.isFile(c.args[0])) return rt.throwType("parameter 1 is not of type 'File'", .{});
                try t.put(null, c.args[0]);
            } else {
                const v: Value = .{ .string = try rt.toStr(c.args[0]) };
                try rt.rootValue(v);
                const s = try bind.text(rt, c.args[1]);
                defer s.deinit();
                const low = try std.ascii.allocLowerString(t.world.a, s.s);
                defer t.world.a.free(low);
                const kind = try bind.string(rt, low);
                try rt.rootValue(kind);
                if (try t.textAt(kind.string) != null) return exception.throw(t.world, .NotSupportedError, "An item with this type is already there", .{});
                try t.put(kind.string, v);
            }
            const last = try bind.makeAs(Item, t.world, .DataTransferItem, .{ .world = t.world, .thing = t.things.items[t.things.items.len - 1] });
            return .{ .object = last.object };
        },
    }
    return .undefined;
}

const Item = struct {
    world: *World,
    object: *Object = undefined,
    thing: Thing,

    pub fn trace(x: *Item, h: *js.Heap) void {
        if (x.thing.kind) |s| h.visit(&s.cell);
        h.visitValue(x.thing.value);
    }
};

const ItemGet = enum { kind, type };

fn itemGet(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Item, rt, c);
    const file = Transfer.isFile(x.thing);
    return switch (@as(ItemGet, @enumFromInt(c.native().magic))) {
        .kind => bind.name_(rt, if (file) "file" else "string"),
        .type => if (file) bind.string(rt, bind.cast(blob.Blob, x.thing.value).?.kind) else .{ .string = x.thing.kind.? },
    };
}

const ItemAct = enum { getAsFile, getAsString };

fn itemAct(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Item, rt, c);
    const file = Transfer.isFile(x.thing);
    switch (@as(ItemAct, @enumFromInt(c.native().magic))) {
        .getAsFile => return if (file) x.thing.value else .null,
        .getAsString => {
            try bind.need(rt, c, 1);
            if (c.args[0].isNullish()) return .undefined;
            if (!c.args[0].isCallable()) return rt.throwType("parameter 1 is not of type 'Function'", .{});
            if (!file) try x.world.loop.post(x.world, .{ .run = giveText, .a = c.args[0], .b = x.thing.value });
            return .undefined;
        },
    }
}

fn giveText(w: *World, f: Value, s: Value) Error!void {
    _ = try w.callback(f, .undefined, &.{s});
}

fn got(comptime g: Get, comptime writable: bool) bind.Attribute {
    return .{ .name = @tagName(g), .get = get, .set = if (writable) set else null, .magic = @intFromEnum(g), .set_magic = @intFromEnum(g) };
}

fn does(comptime a: Act, len: u32) bind.Method {
    return .{ .name = @tagName(a), .f = act, .len = len, .magic = @intFromEnum(a) };
}

pub const interfaces = [_]bind.Interface{
    .{ .id = .FileList, .attributes = &.{.{ .name = "length", .get = count }}, .methods = &.{.{ .name = "item", .f = item, .len = 1 }}, .list = .iterable },
    .{
        .id = .DataTransfer,
        .construct = construct,
        .attributes = &.{ got(.dropEffect, true), got(.effectAllowed, true), got(.items, false), got(.types, false), got(.files, false) },
        .methods = &.{ does(.setData, 2), does(.getData, 1), does(.clearData, 0), does(.setDragImage, 3) },
    },
    .{
        .id = .DataTransferItemList,
        .attributes = &.{.{ .name = "length", .get = itemCount }},
        .methods = &.{
            .{ .name = "add", .f = change, .len = 1, .magic = @intFromEnum(Change.add) },
            .{ .name = "remove", .f = change, .len = 1, .magic = @intFromEnum(Change.remove) },
            .{ .name = "clear", .f = change, .magic = @intFromEnum(Change.clear) },
        },
    },
    .{
        .id = .DataTransferItem,
        .attributes = &.{ .{ .name = "kind", .get = itemGet, .magic = @intFromEnum(ItemGet.kind) }, .{ .name = "type", .get = itemGet, .magic = @intFromEnum(ItemGet.type) } },
        .methods = &.{ .{ .name = "getAsFile", .f = itemAct, .magic = @intFromEnum(ItemAct.getAsFile) }, .{ .name = "getAsString", .f = itemAct, .len = 1, .magic = @intFromEnum(ItemAct.getAsString) } },
    },
};
