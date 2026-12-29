//! A host that lets methods write as they like and keeps it from the machine: what they write stays here, and
//! what they read of it later comes from here. For learning what a table says on a machine that must not be
//! changed. Evaluate with `Touch.all`; the interpreter has no other way to the machine than its host.
//!
//! Only what is memory, or PCI configuration, is read. A read of a port or of a device's register can change
//! something, and its answer may depend on a write that never got there, so it is refused, also after a write
//! to the same place, and the evaluation ends.
const std = @import("std");
const host = @import("host.zig");
const Node = @import("namespace.zig").Node;

pub const Shadow = struct {
    gpa: std.mem.Allocator,
    /// `read` is asked for what is `plain` and was not written. The rest of its functions but `now`,
    /// `debug` and `systems` are not used.
    machine: host.Host,
    /// Whether a place in memory is memory, by the firmware's map, and may be read.
    plain: *const fn (ctx: ?*anyopaque, address: u64, bytes: u8) bool,
    /// Told of each write that was kept, and of each access that was refused.
    said: ?*const fn (ctx: ?*anyopaque, what: What, at: host.Place, value: u64) void = null,
    kept: std.AutoHashMapUnmanaged(Key, u8) = .empty,
    /// No more bytes than this are kept.
    most: u32 = 64 * 1024,

    pub const What = enum { kept, refused_read, refused_write };
    /// A PCI region's addresses are its device's, so the region belongs to the key.
    const Key = struct { region: ?*Node, address: u64 };

    pub fn deinit(s: *Shadow) void {
        s.kept.deinit(s.gpa);
    }
    /// `s` must stay where it is.
    pub fn of(s: *Shadow) host.Host {
        return .{ .ctx = s, .read = read, .write = write, .now = if (s.machine.now != null) now else null, .debug = if (s.machine.debug != null) debug else null, .version = s.machine.version, .systems = s.machine.systems };
    }

    fn known(s: *Shadow, at: host.Place) bool {
        const end = std.math.add(u64, at.address, at.bytes) catch return false;
        return switch (at.space) {
            0 => s.plain(s.machine.ctx, at.address, at.bytes),
            2 => end <= 4096,
            else => false,
        };
    }
    fn key(at: host.Place, k: usize) Key {
        return .{ .region = if (at.space == 2) at.region else null, .address = at.address + k };
    }
    fn tell(s: *Shadow, what: What, at: host.Place, value: u64) void {
        if (s.said) |f| f(s.machine.ctx, what, at, value);
    }

    fn read(ctx: ?*anyopaque, at: host.Place) error{Refused}!u64 {
        const s: *Shadow = @ptrCast(@alignCast(ctx.?));
        errdefer s.tell(.refused_read, at, 0);
        if (!s.known(at)) return error.Refused;
        var mine: usize = 0;
        for (0..at.bytes) |k| mine += @intFromBool(s.kept.contains(key(at, k)));
        var x: u64 = if (mine == at.bytes) 0 else try (s.machine.read orelse return error.Refused)(s.machine.ctx, at);
        for (0..at.bytes) |k| if (s.kept.get(key(at, k))) |b| {
            const shift: u6 = @intCast(8 * k);
            x = x & ~(@as(u64, 0xFF) << shift) | @as(u64, b) << shift;
        };
        return x;
    }
    fn write(ctx: ?*anyopaque, at: host.Place, value: u64) error{Refused}!void {
        const s: *Shadow = @ptrCast(@alignCast(ctx.?));
        // What is never read back need not be remembered.
        if (s.known(at)) {
            errdefer s.tell(.refused_write, at, value);
            if (s.kept.count() + at.bytes > s.most) return error.Refused;
            s.kept.ensureUnusedCapacity(s.gpa, at.bytes) catch return error.Refused;
            for (0..at.bytes) |k| s.kept.putAssumeCapacity(key(at, k), @truncate(value >> @intCast(8 * k)));
        }
        s.tell(.kept, at, value);
    }
    fn now(ctx: ?*anyopaque) u64 {
        const s: *Shadow = @ptrCast(@alignCast(ctx.?));
        return s.machine.now.?(s.machine.ctx);
    }
    fn debug(ctx: ?*anyopaque, v: @import("heap.zig").Value) void {
        const s: *Shadow = @ptrCast(@alignCast(ctx.?));
        s.machine.debug.?(s.machine.ctx, v);
    }
};
