//! Hidden classes. A shape lists property keys and attributes; slot `i` of an object holds
//! the property at entry `i`. Shapes form a tree of transitions that share one append-only
//! entry list; deletes, attribute changes and large objects move to a `unique` shape that one
//! object owns and edits in place.
const std = @import("std");
const churn = @import("churn.zig");
const heap = @import("heap.zig");
const v = @import("value.zig");
const Runtime = @import("runtime.zig").Runtime;
const Key = v.Key;
const Attr = v.Attr;
const Error = v.Error;

pub const Entry = struct {
    key: Key,
    attr: Attr,
    /// Tombstone, unique shapes only.
    deleted: bool = false,
};

pub const PropList = struct {
    refs: u32 = 1,
    entries: std.ArrayList(Entry) = .empty,
    /// Built once there are more than `linear_max` entries.
    map: std.HashMapUnmanaged(Key, u32, Key.Context, 75) = .empty,
    gone: u32 = 0,

    const linear_max = 8;

    fn append(p: *PropList, gpa: std.mem.Allocator, e: Entry) error{OutOfMemory}!void {
        try p.entries.ensureUnusedCapacity(gpa, 1);
        const n = p.entries.items.len;
        if (n >= linear_max) {
            try p.map.ensureTotalCapacityContext(gpa, @intCast(n + 1), .{});
            if (n == linear_max) for (p.entries.items, 0..) |x, i| {
                if (!x.deleted) p.map.putAssumeCapacityContext(x.key, @intCast(i), .{});
            };
            p.map.putAssumeCapacityContext(e.key, @intCast(n), .{});
        }
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        p.entries.appendAssumeCapacity(e);
    }

    fn unref(p: *PropList, gpa: std.mem.Allocator) void {
        p.refs -= 1;
        if (p.refs != 0) return;
        p.entries.deinit(gpa);
        p.map.deinit(gpa);
        gpa.destroy(p);
    }
};

const TransKey = struct { key: Key, attr: Attr };
const TransContext = struct {
    pub fn hash(_: TransContext, k: TransKey) u64 {
        return (Key.Context{}).hash(k.key) ^ @as(u8, @bitCast(k.attr));
    }
    pub fn eql(_: TransContext, a: TransKey, b: TransKey) bool {
        return a.attr == b.attr and a.key.eql(b.key);
    }
};

/// Beyond this many properties an object gets its own shape: big objects are dictionaries.
const max_shared = 128;

pub const Shape = struct {
    cell: heap.Cell,
    /// Never reused, and new after every edit in place: equal ids mean equal properties in
    /// equal slots, which is all an inline cache checks (cache.zig).
    id: u64,
    parent: ?*Shape,
    props: *PropList,
    count: u32,
    unique: bool = false,
    deleted: u32 = 0,
    transitions: std.HashMapUnmanaged(TransKey, *Shape, TransContext, 75) = .empty,
    gone: u32 = 0,

    pub fn create(rt: *Runtime, parent: ?*Shape, props: *PropList, count: u32, unique: bool) Error!*Shape {
        rt.next_shape_id += 1;
        return rt.heap.create(Shape, .shape, .{
            .cell = undefined,
            .id = rt.next_shape_id,
            .parent = parent,
            .props = props,
            .count = count,
            .unique = unique,
        });
    }

    pub fn createRoot(rt: *Runtime) Error!*Shape {
        const p = try rt.gpa.create(PropList);
        errdefer rt.gpa.destroy(p);
        p.* = .{};
        return create(rt, null, p, 0, false);
    }

    pub fn lookup(s: *const Shape, key: Key) ?u32 {
        if (s.count == 0) return null;
        if (s.props.map.size != 0) {
            const i = s.props.map.getContext(key, .{}) orelse return null;
            return if (i < s.count) i else null;
        }
        for (s.props.entries.items[0..s.count], 0..) |e, i| {
            if (e.key.eql(key) and !e.deleted) return @intCast(i);
        }
        return null;
    }

    pub fn entry(s: *const Shape, i: u32) *Entry {
        return &s.props.entries.items[i];
    }

    pub fn entries(s: *const Shape) []Entry {
        return s.props.entries.items[0..s.count];
    }

    /// The shape after appending a property. `s` must not have it.
    pub fn add(s: *Shape, rt: *Runtime, key: Key, attr: Attr) Error!*Shape {
        if (s.unique) {
            try s.props.append(rt.gpa, .{ .key = key, .attr = attr });
            s.count += 1;
            // An inline cache may rest on the property being absent.
            s.touch(rt);
            return s;
        }
        if (s.count >= max_shared) {
            const u = try s.toUnique(rt);
            return u.add(rt, key, attr);
        }
        const tk: TransKey = .{ .key = key, .attr = attr };
        if (s.transitions.getContext(tk, .{})) |t| return t;
        try s.transitions.ensureUnusedCapacityContext(rt.gpa, 1, .{});
        const share = s.props.entries.items.len == s.count;
        const props = if (share) s.props else try s.cloneProps(rt);
        if (share) props.refs += 1;
        errdefer props.unref(rt.gpa);
        try props.append(rt.gpa, .{ .key = key, .attr = attr });
        const child = try create(rt, s, props, s.count + 1, false);
        s.transitions.putAssumeCapacityContext(tk, child, .{});
        return child;
    }

    fn cloneProps(s: *Shape, rt: *Runtime) Error!*PropList {
        const p = try rt.gpa.create(PropList);
        p.* = .{};
        errdefer p.unref(rt.gpa);
        for (s.entries()) |e| try p.append(rt.gpa, e);
        return p;
    }

    /// A private copy the caller may edit in place.
    pub fn toUnique(s: *Shape, rt: *Runtime) Error!*Shape {
        if (s.unique) return s;
        const p = try s.cloneProps(rt);
        errdefer p.unref(rt.gpa);
        return create(rt, null, p, s.count, true);
    }

    /// Mark entry `i` of a unique shape deleted.
    pub fn remove(s: *Shape, rt: *Runtime, i: u32) void {
        const e = s.entry(i);
        if (s.props.map.removeContext(e.key, .{})) churn.removed(&s.props.map, &s.props.gone, 1, Key.Context{});
        e.deleted = true;
        s.deleted += 1;
        s.touch(rt);
    }

    /// Invalidate inline caches after an in-place edit.
    pub fn touch(s: *Shape, rt: *Runtime) void {
        rt.next_shape_id += 1;
        s.id = rt.next_shape_id;
    }

    /// Drop tombstones from a unique shape, moving `slots` with them.
    pub fn compact(s: *Shape, rt: *Runtime, slots: *std.ArrayList(v.Value)) void {
        var w: u32 = 0;
        for (0..s.count) |i| {
            const e = s.props.entries.items[i];
            if (e.deleted) continue;
            s.props.entries.items[w] = e;
            slots.items[w] = slots.items[i];
            w += 1;
        }
        s.props.entries.shrinkRetainingCapacity(w);
        slots.shrinkRetainingCapacity(w);
        s.count = w;
        s.deleted = 0;
        s.props.map.clearRetainingCapacity();
        if (w > PropList.linear_max) {
            // The map held more live keys than this before, so its capacity suffices.
            for (s.props.entries.items, 0..) |e, i| s.props.map.putAssumeCapacityContext(e.key, @intCast(i), .{});
        } else if (s.props.map.capacity() != 0) {
            s.props.map.clearAndFree(rt.gpa);
        }
        s.touch(rt);
    }

    pub fn trace(s: *Shape, h: *heap.Heap) void {
        if (s.parent) |p| h.visit(&p.cell);
        // Entries past `count` belong to other shapes sharing the list, but the shared map
        // still hashes their keys, so they must stay alive too.
        for (s.props.entries.items) |e| if (!e.deleted) switch (e.key) {
            .string => |x| h.visit(&x.cell),
            .symbol => |x| h.visit(&x.cell),
            .index => {},
        };
    }

    /// Called for a dying shape before anything is freed.
    pub fn detach(s: *Shape) void {
        const p = s.parent orelse return;
        if (!p.cell.marked) return;
        const e = s.props.entries.items[s.count - 1];
        if (p.transitions.removeContext(.{ .key = e.key, .attr = e.attr }, .{})) churn.removed(&p.transitions, &p.gone, 1, TransContext{});
    }

    pub fn deinit(s: *Shape, gpa: std.mem.Allocator) void {
        s.transitions.deinit(gpa);
        s.props.unref(gpa);
    }
};
