//! A stand-in for the kernel's half of SPEC §12: byte-range locks with owners, the lock
//! file's bytes, and processes that can be killed at any chosen call. Each `Proc` is one
//! process's open file; its storage wraps a shared `SimBlockDevice`, so what a killed
//! process wrote stays visible to the others, exactly as in a page cache.

const std = @import("std");
const locks_mod = @import("locks.zig");
const Locks = locks_mod.Locks;
const Held = locks_mod.Held;
const Mode = locks_mod.Mode;
const storage_mod = @import("storage.zig");
const Storage = storage_mod.Storage;

const Lock = struct { owner: u32, start: u64, len: u64, mode: Mode };

pub const Kernel = struct {
    allocator: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    held: std.ArrayList(Lock) = .empty,
    state: [locks_mod.state_size]u8 = @splat(0),
    clock_ns: u64 = 0,
    next_owner: u32 = 1,
    /// Whether locks exclude anyone, as the probe at open sees it.
    enforced: bool = true,
    /// Called before each call a process makes, so another process can act in between.
    interleave: ?*const fn (ctx: *anyopaque, p: *Proc) void = null,
    interleave_ctx: *anyopaque = undefined,

    pub fn init(allocator: std.mem.Allocator, seed: u64) Kernel {
        return .{ .allocator = allocator, .prng = std.Random.DefaultPrng.init(seed) };
    }

    pub fn deinit(k: *Kernel) void {
        k.held.deinit(k.allocator);
    }

    fn dropOwner(k: *Kernel, owner: u32) void {
        var i: usize = 0;
        while (i < k.held.items.len) {
            if (k.held.items[i].owner == owner) _ = k.held.swapRemove(i) else i += 1;
        }
    }

    fn overlaps(l: Lock, start: u64, len: u64) bool {
        return l.start < start + len and start < l.start + l.len;
    }
};

pub const Proc = struct {
    kernel: *Kernel,
    disk: Storage,
    owner: u32,
    /// Calls left before the process is killed; null = not armed.
    kill_in: ?u64 = null,
    dead: bool = false,
    calls: u64 = 0,

    pub fn spawn(kernel: *Kernel, disk: Storage) Proc {
        defer kernel.next_owner += 1;
        return .{ .kernel = kernel, .disk = disk, .owner = kernel.next_owner };
    }

    /// SIGKILL: every later call fails, and the kernel drops the locks.
    pub fn kill(p: *Proc) void {
        p.dead = true;
        p.kernel.dropOwner(p.owner);
    }

    fn others(p: *Proc) void {
        if (p.dead) return;
        if (p.kernel.interleave) |f| f(p.kernel.interleave_ctx, p);
    }

    /// Counts a call that changes something others can see. Returns error.Io once dead.
    /// The armed call itself happens or not, by a coin toss; nothing after it does.
    fn enter(p: *Proc) error{Io}!enum { go, die_after } {
        p.others();
        if (p.dead) return error.Io;
        p.calls += 1;
        if (p.kill_in) |*n| {
            if (n.* <= 1) {
                if (p.kernel.prng.random().boolean()) return .die_after;
                p.kill();
                return error.Io;
            }
            n.* -= 1;
        }
        return .go;
    }

    fn leave(p: *Proc, how: anytype) error{Io}!void {
        if (how == .die_after) {
            p.kill();
            return error.Io;
        }
    }

    // ---- storage --------------------------------------------------------------------

    pub fn storage(p: *Proc) Storage {
        return .{ .ctx = p, .vtable = &.{ .read = sRead, .write = sWrite, .sync = sSync, .size = sSize, .truncate = sTruncate } };
    }

    fn cast(ctx: *anyopaque) *Proc {
        return @ptrCast(@alignCast(ctx));
    }

    fn sRead(ctx: *anyopaque, buf: []u8, off: u64) storage_mod.Error!void {
        const p = cast(ctx);
        if (p.dead) return error.Io;
        return p.disk.read(buf, off);
    }

    fn sWrite(ctx: *anyopaque, buf: []const u8, off: u64) storage_mod.Error!void {
        const p = cast(ctx);
        // A kill can land between the pages of one large write.
        const pages = buf.len / 4096;
        if (!p.dead and p.kill_in != null and p.kill_in.? <= 1 and pages > 1) {
            const n = p.kernel.prng.random().uintLessThan(usize, pages);
            if (n > 0) try p.disk.write(buf[0 .. n * 4096], off);
            p.kill();
            return error.Io;
        }
        const how = try p.enter();
        try p.disk.write(buf, off);
        try p.leave(how);
    }

    fn sSync(ctx: *anyopaque) storage_mod.Error!void {
        const p = cast(ctx);
        const how = try p.enter();
        try p.disk.sync();
        try p.leave(how);
    }

    fn sSize(ctx: *anyopaque) storage_mod.Error!u64 {
        const p = cast(ctx);
        if (p.dead) return error.Io;
        return p.disk.size();
    }

    fn sTruncate(ctx: *anyopaque, len: u64) storage_mod.Error!void {
        const p = cast(ctx);
        const how = try p.enter();
        try p.disk.truncate(len);
        try p.leave(how);
    }

    // ---- locks ------------------------------------------------------------------------

    pub fn locks(p: *Proc) Locks {
        return .{ .ctx = p, .vtable = &.{
            .lock = lLock,
            .unlock = lUnlock,
            .query = lQuery,
            .read = lRead,
            .write = lWrite,
            .owned = lOwned,
            .enforced = lEnforced,
            .random = lRandom,
            .pause = lPause,
            .now = lNow,
        } };
    }

    fn lLock(ctx: *anyopaque, start: u64, len: u64, mode: Mode) locks_mod.Error!bool {
        const p = cast(ctx);
        const how = try p.enter();
        for (p.kernel.held.items) |l| {
            if (l.owner == p.owner or !Kernel.overlaps(l, start, len)) continue;
            if (l.mode == .exclusive or mode == .exclusive) {
                try p.leave(how);
                return false;
            }
        }
        // The protocol never changes the mode of a range it holds, so no merging here.
        p.kernel.held.append(p.kernel.allocator, .{ .owner = p.owner, .start = start, .len = len, .mode = mode }) catch return error.Io;
        try p.leave(how);
        return true;
    }

    fn lUnlock(ctx: *anyopaque, start: u64, len: u64) locks_mod.Error!void {
        const p = cast(ctx);
        const how = try p.enter();
        const held = &p.kernel.held;
        var i: usize = 0;
        while (i < held.items.len) {
            const l = held.items[i];
            if (l.owner == p.owner and l.start >= start and l.start + l.len <= start + len) _ = held.swapRemove(i) else i += 1;
        }
        try p.leave(how);
    }

    fn lQuery(ctx: *anyopaque, start: u64, len: u64) locks_mod.Error!?Held {
        const p = cast(ctx);
        p.others();
        if (p.dead) return error.Io;
        // Any conflicting lock may be reported, so start looking at a random one.
        const held = p.kernel.held.items;
        if (held.len == 0) return null;
        const from = p.kernel.prng.random().uintLessThan(usize, held.len);
        for (0..held.len) |i| {
            const l = held[(from + i) % held.len];
            if (l.owner != p.owner and Kernel.overlaps(l, start, len)) return .{ .start = l.start, .len = l.len, .mode = l.mode };
        }
        return null;
    }

    fn lRead(ctx: *anyopaque, buf: *[locks_mod.state_size]u8) locks_mod.Error!void {
        const p = cast(ctx);
        p.others();
        if (p.dead) return error.Io;
        buf.* = p.kernel.state;
    }

    fn lWrite(ctx: *anyopaque, off: u64, bytes: []const u8) locks_mod.Error!void {
        const p = cast(ctx);
        const start: usize = @intCast(off);
        // Harsher than a real kernel: a kill may leave a prefix of the record.
        if (!p.dead and p.kill_in != null and p.kill_in.? <= 1) {
            const n = p.kernel.prng.random().uintAtMost(usize, bytes.len);
            @memcpy(p.kernel.state[start..][0..n], bytes[0..n]);
            p.kill();
            return error.Io;
        }
        const how = try p.enter();
        @memcpy(p.kernel.state[start..][0..bytes.len], bytes);
        try p.leave(how);
    }

    fn lOwned(_: *anyopaque) bool {
        return true;
    }

    fn lEnforced(ctx: *anyopaque, _: u64) locks_mod.Error!bool {
        return cast(ctx).kernel.enforced;
    }

    fn lRandom(ctx: *anyopaque) locks_mod.Error!u64 {
        return cast(ctx).kernel.prng.random().int(u64);
    }

    fn lPause(ctx: *anyopaque, ns: u64) void {
        cast(ctx).kernel.clock_ns += ns;
    }

    fn lNow(ctx: *anyopaque) u64 {
        return cast(ctx).kernel.clock_ns;
    }
};
