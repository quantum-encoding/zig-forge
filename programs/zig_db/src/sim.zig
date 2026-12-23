//! SimBlockDevice: a deterministic in-memory `Storage` that loses power, tears and
//! reorders unsynced writes, and flips bits, all driven by one seed (SPEC §8).
//!
//! Model: `durable` is what the medium holds; `view` is what reads see (durable plus every
//! write since the last sync, the OS page cache). `pending` is the ordered log of those
//! unsynced writes. A power loss freezes the device; `crashImage` then decides, per pending
//! write and per page, whether it landed whole, landed torn, or never landed.

const std = @import("std");
const storage_mod = @import("storage.zig");
const Storage = storage_mod.Storage;
const Error = storage_mod.Error;

pub const page_size = 4096;

const Op = struct {
    kind: enum { write, truncate },
    offset: u64,
    /// For writes: an owned copy of the bytes. For truncates: empty, `offset` is the length.
    data: []u8,
};

pub const CrashStyle = enum {
    /// Every pending write is lost.
    drop_all,
    /// Every pending write lands whole (power lost just after the medium caught up).
    keep_all,
    /// Each pending page independently: lost, landed, or torn; order shuffled.
    random,
};

pub const SimBlockDevice = struct {
    allocator: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    durable: std.ArrayList(u8) = .empty,
    view: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(Op) = .empty,
    /// write + sync + truncate calls since init.
    ops: u64 = 0,
    /// Power is lost on the call that brings `ops` to this value.
    power_loss_at: ?u64 = null,
    dead: bool = false,
    /// `sync` succeeds without making anything durable: how the medium looks when a
    /// process was killed before its sync, though the cache holds everything it wrote.
    lose_syncs: bool = false,
    writes: u64 = 0,
    syncs: u64 = 0,
    bytes_written: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, seed: u64) SimBlockDevice {
        return .{ .allocator = allocator, .prng = std.Random.DefaultPrng.init(seed) };
    }

    /// A device whose medium (and view) already holds `image`.
    pub fn initFromImage(allocator: std.mem.Allocator, seed: u64, image: []const u8) !SimBlockDevice {
        var self = init(allocator, seed);
        errdefer self.deinit();
        try self.durable.appendSlice(allocator, image);
        try self.view.appendSlice(allocator, image);
        return self;
    }

    pub fn deinit(self: *SimBlockDevice) void {
        self.clearPending();
        self.pending.deinit(self.allocator);
        self.durable.deinit(self.allocator);
        self.view.deinit(self.allocator);
    }

    pub fn storage(self: *SimBlockDevice) Storage {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Lose power on the `n`-th write/sync/truncate call from now (1 = the very next one).
    pub fn armPowerLoss(self: *SimBlockDevice, n: u64) void {
        self.power_loss_at = self.ops + @max(n, 1);
    }

    pub fn disarm(self: *SimBlockDevice) void {
        self.power_loss_at = null;
    }

    pub fn pendingCount(self: *const SimBlockDevice) usize {
        return self.pending.items.len;
    }

    fn clearPending(self: *SimBlockDevice) void {
        for (self.pending.items) |op| self.allocator.free(op.data);
        self.pending.clearRetainingCapacity();
    }

    /// Counts the call; returns true if power is lost on it.
    fn tick(self: *SimBlockDevice) bool {
        self.ops += 1;
        if (self.power_loss_at) |at| {
            if (self.ops >= at) {
                self.dead = true;
                return true;
            }
        }
        return false;
    }

    const vtable: Storage.VTable = .{ .read = vRead, .write = vWrite, .sync = vSync, .size = vSize, .truncate = vTruncate };

    fn cast(ctx: *anyopaque) *SimBlockDevice {
        return @ptrCast(@alignCast(ctx));
    }

    fn vRead(ctx: *anyopaque, buf: []u8, offset: u64) Error!void {
        const self = cast(ctx);
        if (self.dead) return error.Io;
        storage_mod.copyOut(self.view.items, buf, offset);
    }

    fn vWrite(ctx: *anyopaque, buf: []const u8, offset: u64) Error!void {
        const self = cast(ctx);
        if (self.dead) return error.Io;
        const lost = self.tick();
        // The write that power is lost on is in flight: it may still partly land.
        const copy = self.allocator.dupe(u8, buf) catch return error.NoSpace;
        self.pending.append(self.allocator, .{ .kind = .write, .offset = offset, .data = copy }) catch {
            self.allocator.free(copy);
            return error.NoSpace;
        };
        if (lost) return error.Io;
        applyWrite(self.allocator, &self.view, buf, offset) catch return error.NoSpace;
        self.writes += 1;
        self.bytes_written += buf.len;
    }

    fn vSync(ctx: *anyopaque) Error!void {
        const self = cast(ctx);
        if (self.dead) return error.Io;
        if (self.tick()) return error.Io;
        if (self.lose_syncs) return;
        for (self.pending.items) |op| switch (op.kind) {
            .write => applyWrite(self.allocator, &self.durable, op.data, op.offset) catch return error.NoSpace,
            .truncate => applyTruncate(self.allocator, &self.durable, op.offset) catch return error.NoSpace,
        };
        self.clearPending();
        self.syncs += 1;
    }

    fn vSize(ctx: *anyopaque) Error!u64 {
        const self = cast(ctx);
        if (self.dead) return error.Io;
        return self.view.items.len;
    }

    fn vTruncate(ctx: *anyopaque, len: u64) Error!void {
        const self = cast(ctx);
        if (self.dead) return error.Io;
        const lost = self.tick();
        self.pending.append(self.allocator, .{ .kind = .truncate, .offset = len, .data = &.{} }) catch return error.NoSpace;
        if (lost) return error.Io;
        applyTruncate(self.allocator, &self.view, len) catch return error.NoSpace;
    }

    /// The image the medium holds after power is lost now. Caller owns it.
    pub fn crashImage(self: *SimBlockDevice, style: CrashStyle) ![]u8 {
        var img: std.ArrayList(u8) = .empty;
        errdefer img.deinit(self.allocator);
        try img.appendSlice(self.allocator, self.durable.items);
        const rnd = self.prng.random();

        const order = try self.allocator.alloc(usize, self.pending.items.len);
        defer self.allocator.free(order);
        for (order, 0..) |*o, i| o.* = i;
        if (style == .random and rnd.boolean()) rnd.shuffle(usize, order);

        for (order) |i| {
            const op = self.pending.items[i];
            switch (style) {
                .drop_all => {},
                .keep_all => try applyOp(self.allocator, &img, op),
                .random => switch (op.kind) {
                    .truncate => if (rnd.boolean()) try applyOp(self.allocator, &img, op),
                    .write => try self.landTorn(&img, op, rnd),
                },
            }
        }
        return img.toOwnedSlice(self.allocator);
    }

    /// Each page of the write independently: lost, landed whole, or a byte prefix landed.
    fn landTorn(self: *SimBlockDevice, img: *std.ArrayList(u8), op: Op, rnd: std.Random) !void {
        var off: usize = 0;
        while (off < op.data.len) {
            const n = @min(page_size, op.data.len - off);
            const chunk = op.data[off..][0..n];
            const at = op.offset + off;
            switch (rnd.uintLessThan(u8, 8)) {
                0, 1, 2 => {}, // lost
                3, 4, 5 => try applyWrite(self.allocator, img, chunk, at),
                else => {
                    // Torn: a prefix landed; half the time on a 512-byte sector boundary.
                    var keep = rnd.uintLessThan(usize, n);
                    if (rnd.boolean()) keep = keep / 512 * 512;
                    if (at + n > img.items.len) try growZero(self.allocator, img, at + n);
                    try applyWrite(self.allocator, img, chunk[0..keep], at);
                },
            }
            off += n;
        }
    }

    /// Flip one bit of `image`. `page`/`bit` null = chosen by the PRNG among existing pages.
    /// Returns the page that was hit.
    pub fn flipBit(self: *SimBlockDevice, image: []u8, page: ?u64, bit: ?u32) u64 {
        const pages = image.len / page_size;
        if (pages == 0) return 0;
        const rnd = self.prng.random();
        const p = page orelse rnd.uintLessThan(u64, pages);
        const b = bit orelse rnd.uintLessThan(u32, page_size * 8);
        const byte: usize = @intCast(p * page_size + b / 8);
        if (byte < image.len) image[byte] ^= @as(u8, 1) << @intCast(b % 8);
        return p;
    }
};

fn growZero(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), len: u64) !void {
    const old = buf.items.len;
    if (len <= old) return;
    try buf.resize(allocator, @intCast(len));
    @memset(buf.items[old..], 0);
}

fn applyWrite(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), data: []const u8, offset: u64) !void {
    try growZero(allocator, buf, offset + data.len);
    const start: usize = @intCast(offset);
    @memcpy(buf.items[start..][0..data.len], data);
}

fn applyTruncate(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), len: u64) !void {
    if (len > buf.items.len) return growZero(allocator, buf, len);
    buf.shrinkRetainingCapacity(@intCast(len));
}

fn applyOp(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), op: Op) !void {
    switch (op.kind) {
        .write => try applyWrite(allocator, buf, op.data, op.offset),
        .truncate => try applyTruncate(allocator, buf, op.offset),
    }
}

test "sim: synced writes survive, unsynced writes follow the crash style" {
    const a = std.testing.allocator;
    var dev = SimBlockDevice.init(a, 1);
    defer dev.deinit();
    const s = dev.storage();
    try s.write("durable!", 0);
    try s.sync();
    try s.write("volatile", 0);

    var buf: [8]u8 = undefined;
    try s.read(&buf, 0);
    try std.testing.expectEqualStrings("volatile", &buf);

    const dropped = try dev.crashImage(.drop_all);
    defer a.free(dropped);
    try std.testing.expectEqualStrings("durable!", dropped);

    const kept = try dev.crashImage(.keep_all);
    defer a.free(kept);
    try std.testing.expectEqualStrings("volatile", kept);
}

test "sim: power loss stops the device on the armed call" {
    const a = std.testing.allocator;
    var dev = SimBlockDevice.init(a, 2);
    defer dev.deinit();
    const s = dev.storage();
    dev.armPowerLoss(2);
    try s.write("a", 0);
    try std.testing.expectError(error.Io, s.write("b", 1));
    try std.testing.expect(dev.dead);
    try std.testing.expectError(error.Io, s.sync());
    var buf: [1]u8 = undefined;
    try std.testing.expectError(error.Io, s.read(&buf, 0));
}

test "sim: random crashes tear pages at a prefix and never invent bytes" {
    const a = std.testing.allocator;
    var seed: u64 = 0;
    var saw_torn = false;
    while (seed < 64) : (seed += 1) {
        var dev = SimBlockDevice.init(a, seed);
        defer dev.deinit();
        const s = dev.storage();
        const old: [page_size]u8 = @splat(0xAA);
        const new: [page_size]u8 = @splat(0x55);
        try s.write(&old, 0);
        try s.sync();
        try s.write(&new, 0);
        const img = try dev.crashImage(.random);
        defer a.free(img);
        // Every byte is old or new, and the new bytes form a prefix.
        var i: usize = 0;
        while (i < page_size and img[i] == 0x55) i += 1;
        for (img[i..]) |c| try std.testing.expectEqual(@as(u8, 0xAA), c);
        if (i > 0 and i < page_size) saw_torn = true;
    }
    try std.testing.expect(saw_torn);
}

test "sim: bit flip changes exactly one bit" {
    const a = std.testing.allocator;
    var dev = SimBlockDevice.init(a, 3);
    defer dev.deinit();
    const img = try a.alloc(u8, page_size * 3);
    defer a.free(img);
    @memset(img, 0);
    const p = dev.flipBit(img, null, null);
    try std.testing.expect(p < 3);
    var ones: usize = 0;
    for (img) |c| ones += @popCount(c);
    try std.testing.expectEqual(@as(usize, 1), ones);
}
