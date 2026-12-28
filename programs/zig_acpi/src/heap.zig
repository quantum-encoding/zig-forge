//! Everything that has a life of its own: bytes, packages, a method's locals, names.
//! Each is counted, and lies on one list, so that the end frees all of it, circles of
//! references included. Nothing here recurses.
const std = @import("std");
const names = @import("namespace.zig");
const Name = @import("code.zig").Name;
const Node = names.Node;
const Allocator = std.mem.Allocator;

pub const Head = struct {
    prev: ?*Head = null,
    next: ?*Head = null,
    users: usize = 1,
    kind: enum { bytes, package, locals, node },
};
pub const Bytes = struct { head: Head = .{ .kind = .bytes }, data: []u8 };
pub const Package = struct { head: Head = .{ .kind = .package }, items: []Value };
/// Eight locals, then seven arguments.
pub const Locals = struct { head: Head = .{ .kind = .locals }, items: [15]Value = @splat(.none) };

/// Where a value lies.
pub const Ref = union(enum) {
    node: *Node,
    item: struct { in: *Package, at: usize },
    byte: struct { in: *Bytes, at: usize },
    /// `referred`: by RefOf, not by its own name.
    local: struct { in: *Locals, at: u8, referred: bool = false },

    pub fn isArgument(r: Ref) bool {
        return r == .local and r.local.at >= 8;
    }
};

pub const Value = union(enum) {
    /// Nothing has been put there.
    none,
    integer: u64,
    string: *Bytes,
    buffer: *Bytes,
    package: *Package,
    ref: Ref,
    /// A name in a package: what it stands for may come later.
    name: struct { from: *Node, name: Name },

    pub fn head(v: Value) ?*Head {
        return switch (v) {
            .none, .integer => null,
            .string, .buffer => |b| &b.head,
            .package => |p| &p.head,
            .name => |n| &n.from.head,
            .ref => |r| switch (r) {
                .node => |n| &n.head,
                .item => |x| &x.in.head,
                .byte => |x| &x.in.head,
                .local => |x| &x.in.head,
            },
        };
    }
    pub fn share(v: Value) Value {
        if (v.head()) |h| h.users += 1;
        return v;
    }
    pub fn bytes(v: Value) ?[]u8 {
        return switch (v) {
            .string, .buffer => |b| b.data,
            else => null,
        };
    }
};

pub const Heap = struct {
    gpa: Allocator,
    first: ?*Head = null,

    pub fn deinit(h: *Heap) void {
        while (h.first) |x| {
            h.first = x.next;
            h.free(x);
        }
    }
    pub fn link(h: *Heap, x: *Head) void {
        x.next = h.first;
        if (h.first) |f| f.prev = x;
        h.first = x;
    }
    fn unlink(h: *Heap, x: *Head) void {
        if (x.prev) |p| p.next = x.next else h.first = x.next;
        if (x.next) |n| n.prev = x.prev;
        x.prev = null;
        x.next = null;
    }
    fn free(h: *Heap, x: *Head) void {
        switch (x.kind) {
            .bytes => {
                const b: *Bytes = @fieldParentPtr("head", x);
                h.gpa.free(b.data);
                h.gpa.destroy(b);
            },
            .package => {
                const p: *Package = @fieldParentPtr("head", x);
                h.gpa.free(p.items);
                h.gpa.destroy(p);
            },
            .locals => h.gpa.destroy(@as(*Locals, @fieldParentPtr("head", x))),
            .node => h.gpa.destroy(@as(*Node, @fieldParentPtr("head", x))),
        }
    }
    pub fn drop(h: *Heap, v: Value) void {
        if (v.head()) |x| h.release(x);
    }
    pub fn dropObject(h: *Heap, o: names.Object) void {
        for (o.heads()) |x| if (x) |y| h.release(y);
    }
    pub fn release(h: *Heap, one: *Head) void {
        var todo: ?*Head = null;
        h.less(one, &todo);
        while (todo) |x| {
            todo = x.next;
            switch (x.kind) {
                .bytes => {},
                .package => for (@as(*Package, @fieldParentPtr("head", x)).items) |v| if (v.head()) |y| h.less(y, &todo),
                .locals => for (@as(*Locals, @fieldParentPtr("head", x)).items) |v| if (v.head()) |y| h.less(y, &todo),
                .node => for (@as(*Node, @fieldParentPtr("head", x)).object.heads()) |y| if (y) |z| h.less(z, &todo),
            }
            h.free(x);
        }
    }
    fn less(h: *Heap, x: *Head, todo: *?*Head) void {
        x.users -= 1;
        if (x.users != 0) return;
        h.unlink(x);
        x.next = todo.*;
        todo.* = x;
    }

    /// Zeros.
    pub fn bytes(h: *Heap, len: usize) error{OutOfMemory}!*Bytes {
        const b = try h.gpa.create(Bytes);
        errdefer h.gpa.destroy(b);
        b.* = .{ .data = try h.gpa.alloc(u8, len) };
        @memset(b.data, 0);
        h.link(&b.head);
        return b;
    }
    pub fn copyBytes(h: *Heap, from: []const u8) error{OutOfMemory}!*Bytes {
        const b = try h.bytes(from.len);
        @memcpy(b.data, from);
        return b;
    }
    pub fn package(h: *Heap, len: usize) error{OutOfMemory}!*Package {
        const p = try h.gpa.create(Package);
        errdefer h.gpa.destroy(p);
        p.* = .{ .items = try h.gpa.alloc(Value, len) };
        @memset(p.items, .none);
        h.link(&p.head);
        return p;
    }
    pub fn locals(h: *Heap) error{OutOfMemory}!*Locals {
        const l = try h.gpa.create(Locals);
        l.* = .{};
        h.link(&l.head);
        return l;
    }
    /// Bytes and packages anew, with the packages in them; references stay what they are.
    /// `cost` grows with what is copied, and ends the copy at `most`.
    pub fn copy(h: *Heap, v: Value, cost: *u64, most: u64) error{ OutOfMemory, TooLong }!Value {
        switch (v) {
            .string => |b| {
                cost.* += b.data.len / 64;
                return .{ .string = try h.copyBytes(b.data) };
            },
            .buffer => |b| {
                cost.* += b.data.len / 64;
                return .{ .buffer = try h.copyBytes(b.data) };
            },
            .package => |p| {
                const top = try h.package(p.items.len);
                errdefer h.release(&top.head);
                for (top.items, p.items) |*to, from| to.* = from.share();
                // Packages whose elements are still those of the first one.
                var todo: std.ArrayList(*Package) = .empty;
                defer todo.deinit(h.gpa);
                try todo.append(h.gpa, top);
                while (todo.pop()) |x| for (x.items) |*item| {
                    cost.* += 1;
                    if (cost.* > most) return error.TooLong;
                    const old = item.*;
                    switch (old) {
                        .string => |b| item.* = .{ .string = try h.copyBytes(b.data) },
                        .buffer => |b| item.* = .{ .buffer = try h.copyBytes(b.data) },
                        .package => |q| {
                            try todo.ensureUnusedCapacity(h.gpa, 1);
                            const n = try h.package(q.items.len);
                            for (n.items, q.items) |*to, from| to.* = from.share();
                            item.* = .{ .package = n };
                            todo.appendAssumeCapacity(n);
                        },
                        else => continue,
                    }
                    if (old.bytes()) |b| cost.* += b.len / 64;
                    h.drop(old);
                };
                return .{ .package = top };
            },
            else => return v.share(),
        }
    }
};
