//! Disks whose power fails, for tests. The model is the pessimistic one: of the sectors written
//! since the last flush, any subset may have reached the disk, in any order.

const std = @import("std");
const zfsck = @import("zfsck");
const gpa = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
const sector = 512;

/// Two devices that share one power supply.
pub const Power = struct {
    /// Sector writes until the power fails.
    left: u64 = std.math.maxInt(u64),
    random: std.Random,
    writes: u64 = 0,
    disks: [2]*Disk = undefined,

    fn fail(p: *Power) void {
        for (p.disks) |d| d.lose();
    }
};

pub const Disk = struct {
    power: *Power,
    /// What survives a crash.
    durable: []u8,
    /// What a read returns.
    seen: []u8,
    pending: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,

    pub fn init(power: *Power, contents: []const u8) !Disk {
        const durable = try gpa.dupe(u8, contents);
        errdefer gpa.free(durable);
        return .{ .power = power, .durable = durable, .seen = try gpa.dupe(u8, contents) };
    }
    pub fn deinit(d: *Disk) void {
        gpa.free(d.durable);
        gpa.free(d.seen);
        d.pending.deinit(gpa);
    }
    pub fn device(d: *Disk) zfsck.Device {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = d.seen.len };
    }
    fn keep(d: *Disk, s: u64) void {
        const a: usize = @intCast(s * sector);
        const b = @min(a + sector, d.seen.len);
        @memcpy(d.durable[a..b], d.seen[a..b]);
    }
    fn lose(d: *Disk) void {
        for (d.pending.keys()) |s| if (d.power.random.boolean()) d.keep(s);
        d.pending.clearRetainingCapacity();
    }
    fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        @memcpy(buf, d.seen[@intCast(off)..][0..buf.len]);
    }
    fn write(ptr: *anyopaque, off: u64, buf: []const u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        var s = off / sector;
        while (s * sector < off + buf.len) : (s += 1) {
            if (d.power.left == 0) {
                d.power.fail();
                return error.InputOutput;
            }
            d.power.left -= 1;
            d.power.writes += 1;
            const a = @max(s * sector, off);
            const b = @min((s + 1) * sector, off + buf.len);
            @memcpy(d.seen[@intCast(a)..@intCast(b)], buf[@intCast(a - off)..@intCast(b - off)]);
            try d.pending.put(gpa, s, {});
        }
    }
    fn flush(ptr: *anyopaque) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        for (d.pending.keys()) |s| d.keep(s);
        d.pending.clearRetainingCapacity();
    }
};
