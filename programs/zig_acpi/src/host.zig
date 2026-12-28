//! What the embedder gives. Without a function, what needs it fails.
const heap = @import("heap.zig");
const Node = @import("namespace.zig").Node;

/// How far an evaluation may go.
pub const Touch = enum {
    /// No region at all.
    nothing,
    /// Regions are read. A field behind an index or a bank needs a write, and is refused.
    reads,
    all,
};
pub const Place = struct {
    /// The region's space: 0 memory, 1 ports, 2 PCI configuration, 3 embedded controller...
    space: u8,
    /// The region it is in, whose place in the tree says which PCI device is meant.
    region: *Node,
    address: u64,
    /// 1, 2, 4 or 8.
    bytes: u8,
};
pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Each may refuse any address.
    read: ?*const fn (ctx: ?*anyopaque, at: Place) error{Refused}!u64 = null,
    write: ?*const fn (ctx: ?*anyopaque, at: Place, value: u64) error{Refused}!void = null,
    /// Nanoseconds, never backwards.
    now: ?*const fn (ctx: ?*anyopaque) u64 = null,
    notify: ?*const fn (ctx: ?*anyopaque, node: *Node, value: u64) void = null,
    /// What is stored to Debug.
    debug: ?*const fn (ctx: ?*anyopaque, value: heap.Value) void = null,
    /// ACPI's global lock, taken and given back; false: somebody else has it.
    lock: ?*const fn (ctx: ?*anyopaque, take: bool) bool = null,
    /// What the operator Revision gives: the interpreter's version.
    version: u64 = 1,
    /// The systems that _OSI says yes to.
    systems: []const []const u8 = &.{
        "Windows 2000",       "Windows 2001",   "Windows 2001 SP1", "Windows 2001 SP2", "Windows 2001.1",
        "Windows 2001.1 SP1", "Windows 2006",   "Windows 2006.1",   "Windows 2006 SP1", "Windows 2006 SP2",
        "Windows 2009",       "Windows 2012",   "Windows 2013",     "Windows 2015",     "Windows 2016",
        "Windows 2017",       "Windows 2017.2", "Windows 2018",     "Windows 2018.2",   "Windows 2019",
        "Windows 2020",       "Windows 2021",   "Windows 2022",
    },
};
