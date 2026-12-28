//! What an expression gives: numbers, strings, buffers, packages. Bytes and
//! packages are shared and counted.
const std = @import("std");
const Name = @import("code.zig").Name;
const Node = @import("namespace.zig").Node;
const Allocator = std.mem.Allocator;

pub const Bytes = struct {
    users: u32 = 1,
    data: []u8,
};
pub const Package = struct {
    users: u32 = 1,
    items: []Value,
    /// While it is being freed: the next to free.
    later: ?*Package = null,
};

pub const Value = union(enum) {
    /// An element of a package that nobody has filled.
    none,
    integer: u64,
    string: *Bytes,
    buffer: *Bytes,
    package: *Package,
    /// A name in a package: what it stands for may come later.
    name: struct { from: *Node, name: Name },

    pub fn bytes(gpa: Allocator, comptime kind: enum { string, buffer }, from: []const u8, len: usize) error{OutOfMemory}!Value {
        const b = try gpa.create(Bytes);
        errdefer gpa.destroy(b);
        b.* = .{ .data = try gpa.alloc(u8, len) };
        @memcpy(b.data[0..from.len], from);
        @memset(b.data[from.len..], 0);
        return @unionInit(Value, @tagName(kind), b);
    }
    pub fn emptyPackage(gpa: Allocator, len: usize) error{OutOfMemory}!Value {
        const p = try gpa.create(Package);
        errdefer gpa.destroy(p);
        p.* = .{ .items = try gpa.alloc(Value, len) };
        @memset(p.items, .none);
        return .{ .package = p };
    }
    pub fn share(v: Value) Value {
        switch (v) {
            .string, .buffer => |b| b.users += 1,
            .package => |p| p.users += 1,
            else => {},
        }
        return v;
    }
    pub fn dropBytes(b: *Bytes, gpa: Allocator) void {
        drop(.{ .buffer = b }, gpa);
    }
    pub fn drop(v: Value, gpa: Allocator) void {
        var todo: ?*Package = null;
        dropOne(v, gpa, &todo);
        while (todo) |p| {
            todo = p.later;
            for (p.items) |x| dropOne(x, gpa, &todo);
            gpa.free(p.items);
            gpa.destroy(p);
        }
    }
    fn dropOne(v: Value, gpa: Allocator, todo: *?*Package) void {
        switch (v) {
            .string, .buffer => |b| {
                b.users -= 1;
                if (b.users != 0) return;
                gpa.free(b.data);
                gpa.destroy(b);
            },
            .package => |p| {
                p.users -= 1;
                if (p.users != 0) return;
                p.later = todo.*;
                todo.* = p;
            },
            else => {},
        }
    }
};
