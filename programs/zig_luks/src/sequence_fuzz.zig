//! Random sequences of key slot updates on a disk that fails, loses power and has one header copy
//! damaged from time to time, held against a model of which passphrase must open which slot.
//!
//!     luks-sequence-fuzz <seed> <seconds>
const std = @import("std");
const luks = @import("zig_luks");

const start = @embedFile("testdata/pbkdf2-aes128-512.luks2.gz");
const data_offset = 524288;
const cheap: luks.SlotOptions = .{ .kdf = .{ .argon2 = .{ .time = 4, .memory_kib = 32, .lanes = 1 } } };
const sector = 512;
const forever = std.math.maxInt(usize);

/// `now` is what reads see; `platter` is what a power cut leaves, plus any of the sectors
/// written since the last sync.
const Disk = struct {
    now: []u8,
    platter: []u8,
    dirty: []bool,
    steps_left: usize = forever,

    fn storage(d: *Disk) luks.Storage {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size } };
    }
    fn step(d: *Disk) luks.Storage.Error!void {
        if (d.steps_left == 0) return error.InputOutput;
        d.steps_left -= 1;
    }
    fn read(p: *anyopaque, offset: u64, buf: []u8) luks.Storage.Error!void {
        const d: *Disk = @ptrCast(@alignCast(p));
        if (offset > d.now.len or buf.len > d.now.len - offset) return error.EndOfStorage;
        @memcpy(buf, d.now[@intCast(offset)..][0..buf.len]);
    }
    fn write(p: *anyopaque, offset: u64, bytes: []const u8) luks.Storage.Error!void {
        const d: *Disk = @ptrCast(@alignCast(p));
        if (offset > d.now.len or bytes.len > d.now.len - offset) return error.EndOfStorage;
        std.debug.assert(offset % sector == 0 and bytes.len % sector == 0); // `Storage` promises it
        const at: usize = @intCast(offset);
        try d.step();
        @memcpy(d.now[at..][0..bytes.len], bytes);
        @memset(d.dirty[at / sector ..][0 .. bytes.len / sector], true);
    }
    fn sync(p: *anyopaque) luks.Storage.Error!void {
        const d: *Disk = @ptrCast(@alignCast(p));
        try d.step();
        d.settle(null);
    }
    fn size(p: *anyopaque) luks.Storage.Error!u64 {
        const d: *Disk = @ptrCast(@alignCast(p));
        return d.now.len;
    }
    /// Null: everything arrives. Else the power fails and each sector arrives by chance.
    fn settle(d: *Disk, cut: ?std.Random) void {
        const odds = if (cut) |r| r.uintAtMost(u8, 4) else 4;
        for (d.dirty, 0..) |*dirty, i| {
            if (!dirty.*) continue;
            dirty.* = false;
            const arrives = if (cut) |r| r.uintLessThan(u8, 4) < odds else true;
            if (arrives) @memcpy(d.platter[i * sector ..][0..sector], d.now[i * sector ..][0..sector]);
        }
        if (cut != null) @memcpy(d.now, d.platter);
    }
};

const Rng = struct {
    csprng: std.Random.DefaultCsprng,
    fn entropy(r: *Rng) luks.Entropy {
        return .{ .ptr = r, .fillFn = fill };
    }
    fn fill(p: *anyopaque, buf: []u8) luks.Entropy.Error!void {
        const r: *Rng = @ptrCast(@alignCast(p));
        r.csprng.fill(buf);
    }
};

/// A slot's passphrase is a number: 0 when there is no slot, `dead` when nothing opens it.
const dead = std.math.maxInt(u32);

fn phrase(buf: *[16]u8, n: u32) []const u8 {
    return if (n == 1) "correct horse" else std.fmt.bufPrint(buf, "pass {d}", .{n}) catch @panic("a u32 has ten digits");
}

const Volume = struct {
    ctx: luks.Context,
    disk: Disk,
    r: std.Random,
    rng: Rng,
    key: luks.SecretKey = .{},
    slots: [4]u32 = .{ 1, 0, 0, 0 }, // the area has room for three
    next: u32 = 2,

    fn is(w: *Volume, v: *const luks.Volume, id: u5, n: u32) !bool {
        if (n == 0) return v.doc.keyslot(id) == null;
        if (v.doc.keyslot(id) == null) return false;
        if (n == dead) return true;
        var buf: [16]u8 = undefined;
        var key: luks.SecretKey = .{};
        _ = v.unlock(phrase(&buf, n), id, &key) catch |err| return if (err == error.WrongPassphrase) false else err;
        return if (std.mem.eql(u8, key.slice(), w.key.slice())) true else error.WrongKeyReturned;
    }

    /// Flip a bit in one header copy, never in the only good one.
    fn rot(w: *Volume) !void {
        var v = try luks.Volume.open(w.ctx, w.disk.storage());
        const copy: usize = switch (v.redundancy) {
            .both => w.r.int(u1),
            .primary_only => 1,
            .secondary_only => 0,
        };
        v.deinit();
        const at = copy * 0x4000 + w.r.uintLessThan(usize, 0x4000);
        w.disk.now[at] ^= @as(u8, 1) << w.r.int(u3);
        w.disk.platter[at] = w.disk.now[at];
    }

    /// Try one update; `after` is what the slot holds if it succeeds.
    fn update(w: *Volume, id: u5, after: *u32) !void {
        var v = try luks.Volume.open(w.ctx, w.disk.storage());
        defer v.deinit();
        const e = w.rng.entropy();
        const old = w.slots[id];
        var old_buf: [16]u8 = undefined;
        var new_buf: [16]u8 = undefined;
        w.next += 1;
        switch (w.r.uintLessThan(u8, 4)) {
            0 => {
                after.* = w.next;
                _ = try v.addKey(e, &w.key, phrase(&new_buf, w.next), id, cheap);
            },
            1 => {
                after.* = w.next;
                _ = try v.changeKey(e, phrase(&old_buf, old), id, phrase(&new_buf, w.next), cheap);
            },
            2 => {
                after.* = 0;
                try v.removeKey(e, id, .{});
            },
            else => try v.repair(e),
        }
        if (v.redundancy != .both) return error.NotRepaired;
    }
};

const Counts = struct { updates: usize = 0, refused: usize = 0, failures: usize = 0, cuts: usize = 0, damaged: usize = 0 };

fn volume(gpa: std.mem.Allocator, seed: u64, pristine: []const u8, counts: *Counts) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var w: Volume = .{
        .ctx = .{ .gpa = gpa },
        .r = r,
        .rng = .{ .csprng = .init(@splat(@truncate(seed))) },
        .disk = .{ .now = try gpa.dupe(u8, pristine), .platter = try gpa.dupe(u8, pristine), .dirty = try gpa.alloc(bool, pristine.len / sector) },
    };
    defer gpa.free(w.disk.now);
    defer gpa.free(w.disk.platter);
    defer gpa.free(w.disk.dirty);
    @memset(w.disk.dirty, false);
    {
        var v = try luks.Volume.open(w.ctx, w.disk.storage());
        defer v.deinit();
        _ = try v.unlock("correct horse", null, &w.key);
    }

    for (0..24) |_| {
        if (r.uintLessThan(u8, 6) == 0) {
            try w.rot();
            counts.damaged += 1;
        }
        const id = r.uintLessThan(u5, w.slots.len);
        const before = w.slots[id];
        var after = before;
        const trouble = r.enumValue(enum { none, failure, cut });
        w.disk.steps_left = if (trouble == .none) forever else r.uintLessThan(usize, if (r.boolean()) 8 else 60);
        var done = true;
        w.update(id, &after) catch |err| switch (err) {
            error.InputOutput => {
                done = false;
                counts.failures += 1;
            },
            // Refusals change nothing.
            error.KeyslotInUse, error.NoSuchKeyslot, error.LastKeyslot, error.NoSpaceForKeyslot => {
                after = before;
                counts.refused += 1;
            },
            else => return err,
        };
        w.disk.steps_left = forever;
        w.disk.settle(if (trouble == .cut) r else null);
        counts.updates += 1;
        counts.cuts += @intFromBool(trouble == .cut);

        var v = try luks.Volume.open(w.ctx, w.disk.storage());
        defer v.deinit();
        for (w.slots, 0..) |n, i| if (i != id and !try w.is(&v, @intCast(i), n)) return error.OtherSlotChanged;
        // A finished update was synced, so a power cut after it changes nothing.
        w.slots[id] = if (try w.is(&v, id, after)) after else if (done) return error.UpdateLost else if (try w.is(&v, id, before)) before else if (after == 0) dead else return error.SlotLost;
        if (!std.mem.eql(u8, w.disk.now[data_offset..], pristine[data_offset..])) return error.DataChanged;
        if (w.slots[id] == dead) {
            // Wiped but still listed. Removing it again finishes the job.
            v.removeKey(w.rng.entropy(), id, .{}) catch |err| return if (err == error.LastKeyslot) {} else err;
            w.slots[id] = 0;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) std.process.fatal("usage: luks-sequence-fuzz <seed> <seconds>", .{});
    const first = try std.fmt.parseInt(u32, args[1], 10);
    const seconds = try std.fmt.parseInt(i64, args[2], 10);
    const gpa = init.gpa;
    var in: std.Io.Reader = .fixed(start);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    const pristine = try d.reader.allocRemaining(gpa, .limited(4 << 20));
    defer gpa.free(pristine);

    var counts: Counts = .{};
    var volumes: u64 = 0;
    const begin = std.Io.Clock.awake.now(init.io);
    while (begin.untilNow(init.io, .awake).toSeconds() < seconds) : (volumes += 1) {
        const seed = @as(u64, first) << 32 | volumes;
        volume(gpa, seed, pristine, &counts) catch |err| std.process.fatal("volume {d}: {t}", .{ seed, err });
    }
    std.debug.print("{d} volumes: {d} updates, {d} refused, {d} disk failures, {d} power cuts, {d} damaged copies, no violation\n", .{
        volumes, counts.updates, counts.refused, counts.failures, counts.cuts, counts.damaged,
    });
}
