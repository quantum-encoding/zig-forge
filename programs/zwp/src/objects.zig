//! The objects one client owns. Id 0 is the connection; clients pick new ids in
//! 1..0x7FFF_FFFF (ids with the high bit set are reserved for the server).

const std = @import("std");
const p = @import("protocol.zig");
const ProtocolError = @import("errors.zig").ProtocolError;

pub const Limits = struct {
    max_windows: u32 = 64,
    max_buffers: u32 = 1024,
};

pub const first_server_id: u32 = 0x8000_0000;

/// A fixed-capacity table, sized from the limits at init, so a client cannot make it grow.
pub const ObjectTable = struct {
    entries: []Entry,
    len: usize = 0,
    windows: u32 = 0,
    buffers: u32 = 0,
    limits: Limits,

    pub const Entry = struct { id: u32, kind: p.ObjectKind };

    pub fn init(allocator: std.mem.Allocator, limits: Limits) error{ OutOfMemory, Overflow }!ObjectTable {
        const cap = try std.math.add(usize, limits.max_windows, limits.max_buffers);
        return .{ .entries = try allocator.alloc(Entry, cap), .limits = limits };
    }

    pub fn deinit(t: *ObjectTable, allocator: std.mem.Allocator) void {
        allocator.free(t.entries);
        t.* = undefined;
    }

    fn find(t: *const ObjectTable, id: u32) ?usize {
        for (t.entries[0..t.len], 0..) |e, i| if (e.id == id) return i;
        return null;
    }

    /// The kind of `id`, or null if this client does not own it. Id 0 is the connection.
    pub fn kindOf(t: *const ObjectTable, id: u32) ?p.ObjectKind {
        if (id == 0) return .connection;
        const i = t.find(id) orelse return null;
        return t.entries[i].kind;
    }

    pub fn add(t: *ObjectTable, id: u32, kind: p.ObjectKind) ProtocolError!void {
        if (id == 0 or id >= first_server_id) return error.IdOutOfRange;
        if (t.find(id) != null) return error.IdInUse;
        const count = switch (kind) {
            .window => &t.windows,
            .buffer => &t.buffers,
            .connection => return error.IdOutOfRange,
        };
        const limit = if (kind == .window) t.limits.max_windows else t.limits.max_buffers;
        if (count.* >= limit or t.len >= t.entries.len) return error.LimitExceeded;
        t.entries[t.len] = .{ .id = id, .kind = kind };
        t.len += 1;
        count.* += 1;
    }

    pub fn remove(t: *ObjectTable, id: u32) void {
        const i = t.find(id) orelse return;
        switch (t.entries[i].kind) {
            .window => t.windows -= 1,
            .buffer => t.buffers -= 1,
            .connection => unreachable,
        }
        t.len -= 1;
        t.entries[i] = t.entries[t.len];
    }
};
