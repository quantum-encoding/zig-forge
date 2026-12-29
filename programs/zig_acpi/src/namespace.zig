//! The tree of names, and what each stands for.
const std = @import("std");
const heap = @import("heap.zig");
const Name = @import("code.zig").Name;
const Value = heap.Value;
const Bytes = heap.Bytes;
const Head = heap.Head;
const Allocator = std.mem.Allocator;

pub const Method = struct { code: []const u8, arguments: u3, serialized: bool, sync: u4 };
pub const Region = struct {
    space: u8,
    address: u64,
    length: u64,
    /// The bytes of a loaded table; it is read here, and nowhere else.
    table: ?[]const u8 = null,
};
pub const Access = struct {
    /// 0 any, 1 to 4: 8 to 64 bits, 5 a buffer.
    width: u4,
    lock: bool,
    /// The bits beside the field: 0 kept, 1 ones, 2 zeros.
    update: u2,
    attribute: u8 = 0,
    length: u8 = 0,
};
pub const Field = struct {
    in: union(enum) {
        region: *Node,
        /// Part of a buffer, which is shared.
        buffer: *Bytes,
        index: struct { index: *Node, data: *Node },
        bank: struct { region: *Node, bank: *Node, value: u64 },
    },
    /// In bits.
    at: u64,
    len: u64,
    access: Access,
    /// Read as a buffer however short it is.
    as_buffer: bool = false,
};
pub const Object = union(enum) {
    /// Of the specification's own making (\_SB), or named and not yet given.
    scope,
    device,
    processor: struct { id: u8, address: u32, length: u8 },
    power: struct { level: u8, order: u16 },
    thermal,
    method: Method,
    /// Answered by the interpreter: \_OSI.
    native,
    region: Region,
    field: Field,
    mutex: struct { level: u4, held: u32 = 0, before: u4 = 0 },
    /// How often it was signalled and not waited for.
    event: u32,
    alias: *Node,
    data: Value,

    /// What it holds on to.
    pub fn heads(o: Object) [3]?*Head {
        return switch (o) {
            .data => |v| .{ v.head(), null, null },
            .alias => |n| .{ &n.head, null, null },
            .field => |f| switch (f.in) {
                .region => |n| .{ &n.head, null, null },
                .buffer => |b| .{ &b.head, null, null },
                .index => |x| .{ &x.index.head, &x.data.head, null },
                .bank => |x| .{ &x.region.head, &x.bank.head, null },
            },
            else => @splat(null),
        };
    }
    pub fn share(o: Object) Object {
        for (o.heads()) |x| if (x) |h| {
            h.users += 1;
        };
        return o;
    }
    /// Whether names can lie in it.
    pub fn holds(o: Object) bool {
        return switch (o) {
            .scope, .device, .processor, .power, .thermal => true,
            else => false,
        };
    }
};

pub const Node = struct {
    head: Head = .{ .kind = .node },
    /// Taken out of the tree; somebody still refers to it.
    gone: bool = false,
    /// The next that the same call of a method has made.
    made: ?*Node = null,
    name: [4]u8,
    parent: ?*Node,
    first: ?*Node = null,
    last: ?*Node = null,
    next: ?*Node = null,
    object: Object,

    /// What an alias stands for. An alias is made only of what exists, so they make no circle.
    pub fn real(n: *Node) *Node {
        var x = n;
        while (x.object == .alias) x = x.object.alias;
        return x;
    }
};

pub const Error = error{ OutOfMemory, TooMany, NotFound, Exists, BadName, NotAScope };

pub const Namespace = struct {
    heap: *heap.Heap,
    limit: usize,
    count: usize = 0,
    /// Names compared so far: what the searches have cost.
    looked: u64 = 0,
    root: *Node = undefined,

    pub fn init(h: *heap.Heap, limit: usize) Error!Namespace {
        var s: Namespace = .{ .heap = h, .limit = limit };
        s.root = try s.make("\\___".*, null, .scope);
        return s;
    }
    /// Take a name and all in it out of the tree.
    pub fn remove(s: *Namespace, one: *Node) void {
        const up = one.parent.?;
        if (up.first == one) {
            up.first = one.next;
            if (one.next == null) up.last = null;
        } else {
            var before = up.first.?;
            while (before.next != one) before = before.next.?;
            before.next = one.next;
            if (one.next == null) up.last = before;
        }
        one.next = null;
        var todo: ?*Node = one;
        while (todo) |n| {
            todo = n.next;
            if (n.last) |l| {
                l.next = todo;
                todo = n.first;
            }
            n.first = null;
            n.last = null;
            n.next = null;
            n.parent = null;
            n.gone = true;
            s.count -= 1;
            s.heap.release(&n.head);
        }
    }
    fn make(s: *Namespace, name: [4]u8, parent: ?*Node, object: Object) Error!*Node {
        if (s.count >= s.limit) return error.TooMany;
        const n = try s.heap.gpa.create(Node);
        n.* = .{ .name = name, .parent = parent, .object = object };
        s.heap.link(&n.head);
        s.count += 1;
        return n;
    }
    /// The object is the tree's from here on, unless there is an error.
    pub fn add(s: *Namespace, parent: *Node, name: [4]u8, object: Object) Error!*Node {
        if (s.child(parent, name) != null) return error.Exists;
        const n = try s.make(name, parent, object);
        if (parent.last) |l| l.next = n else parent.first = n;
        parent.last = n;
        return n;
    }
    pub fn child(s: *Namespace, n: *const Node, name: [4]u8) ?*Node {
        var c = n.first;
        while (c) |x| : (c = x.next) {
            s.looked += 1;
            if (std.mem.eql(u8, &x.name, &name)) return x;
        }
        return null;
    }
    fn start(s: *const Namespace, from: *Node, name: Name) Error!*Node {
        if (name.from_root) return s.root;
        var n = from;
        for (0..name.up) |_| n = n.parent orelse return error.NotFound;
        return n;
    }
    pub fn find(s: *Namespace, from: *Node, name: Name) Error!*Node {
        if (name.isSimple()) {
            var n: ?*Node = from;
            while (n) |x| : (n = x.parent) if (s.child(x, name.segment(0))) |c| return c;
            return error.NotFound;
        }
        var n = try s.start(from, name);
        for (0..name.count()) |i| n = s.child(n.real(), name.segment(i)) orelse return error.NotFound;
        return n;
    }
    /// Give a thing its name. All parts of it but the last exist.
    pub fn put(s: *Namespace, from: *Node, name: Name, object: Object) Error!*Node {
        if (name.count() == 0) return error.BadName;
        var n = try s.start(from, name);
        const last = name.count() - 1;
        for (0..last) |i| n = s.child(n.real(), name.segment(i)) orelse return error.NotFound;
        n = n.real();
        // What a method names lies in the method.
        if (!n.object.holds() and n.object != .method and n != from) return error.NotAScope;
        return s.add(n, name.segment(last), object);
    }

    /// Every node after its parent, without recursion.
    pub const Walk = struct {
        at: ?*Node,
        depth: usize = 0,
        pub fn next(w: *Walk) ?*Node {
            const n = w.at orelse return null;
            if (n.first) |c| {
                w.at = c;
                w.depth += 1;
                return n;
            }
            var x = n;
            while (x.next == null) {
                x = x.parent orelse {
                    w.at = null;
                    return n;
                };
                w.depth -= 1;
            }
            w.at = x.next;
            return n;
        }
    };
    pub fn walk(s: *const Namespace) Walk {
        return .{ .at = s.root };
    }
};
