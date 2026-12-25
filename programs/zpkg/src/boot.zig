//! What a boot loader does with zpkg's state: choose the generation, write the attempt down, load the
//! kernel and check it. DECISIONS.md section 8. No allocation and no firmware: the loader supplies both.

const std = @import("std");
const ext4 = @import("ext4.zig");
const slots = @import("slots.zig");
const state = @import("state.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Far above any kernel; what the state says is checked against it before memory is asked for.
pub const max_kernel = 256 << 20;

pub const Io = struct {
    disk: ext4.Disk,
    /// Write and flush: when this returns true the bytes survive a power cut.
    write: *const fn (ctx: *anyopaque, offset: u64, bytes: []const u8) bool,
    /// Memory that stays valid for the kernel image, or null.
    memory: *const fn (ctx: *anyopaque, len: usize) ?[]u8,
};

pub const Choice = union(enum) {
    /// There is no state here, or none that is readable: start what the loader starts without zpkg.
    unmanaged,
    /// The generation has no kernel of its own: start the loader's.
    loaders: u64,
    kernel: struct { generation: u64, image: []const u8, trial: bool },
};

const Slots = struct {
    volume: ext4.Volume,
    /// Where on the disk each file is.
    at: [2]u64,
    bytes: [2][state.file_size]u8 = undefined,
    newest: usize = 0,
    seq: u64 = 0,

    fn load(s: *Slots) ext4.Error!?state.State {
        var found: ?slots.Decoded = null;
        for (0..2) |i| {
            const inode = try s.volume.find(if (i == 0) state.path ++ ".0" else state.path ++ ".1");
            if (!inode.isFile() or inode.size != state.file_size) return error.Damaged;
            s.at[i] = try s.volume.whole(inode);
            try s.volume.read(inode, 0, &s.bytes[i]);
            const d = slots.decode(&s.bytes[i]) orelse continue;
            if (found == null or d.seq > found.?.seq) {
                found = d;
                s.newest = i;
            }
        }
        const d = found orelse return null;
        s.seq = d.seq;
        return state.State.decode(d.payload);
    }

    /// Over the older of the two, in place, as the client does it.
    fn save(s: *Slots, io: Io, next: state.State) bool {
        const encoded = next.encode();
        var out: [state.file_size]u8 = undefined;
        slots.encode(&out, s.seq + 1, &encoded);
        const i = 1 - s.newest;
        if (!io.write(io.disk.ctx, s.at[i], &out)) return false;
        s.newest = i;
        s.seq += 1;
        return true;
    }
};

pub fn choose(io: Io) Choice {
    const volume = ext4.Volume.open(io.disk) catch return .unmanaged;
    var s: Slots = .{ .volume = volume, .at = .{ 0, 0 } };
    const found = (s.load() catch return .unmanaged) orelse return .unmanaged;

    var b = found.boot();
    if (!s.save(io, b.next) and found.status == .trial) {
        // An attempt that cannot be counted could be repeated for ever.
        b = found.giveUp();
    }
    if (load(io, volume, b.start)) |c| return with(c, b);
    if (b.next.status == .trial) {
        b = b.next.giveUp();
        _ = s.save(io, b.next);
        if (load(io, volume, b.start)) |c| return with(c, b);
    } else if (b.next.good.number != 0 and b.next.good.number != b.start.number) {
        // The known good kernel is damaged. The one before it is better than nothing; the state stays.
        if (load(io, volume, b.next.good)) |c| return c;
    }
    return .unmanaged;
}

fn with(c: Choice, b: state.State.Boot) Choice {
    var out = c;
    if (out == .kernel) out.kernel.trial = b.next.status == .trial;
    return out;
}

/// The generation's kernel, read and checked, or null when it is not what was installed.
fn load(io: Io, volume: ext4.Volume, g: state.Generation) ?Choice {
    if (g.number == 0) return null;
    const k = g.kernel;
    if (k.path.len == 0) return .{ .loaders = g.number };
    if (k.size == 0 or k.size > max_kernel) return null;
    const inode = volume.find(k.path) catch return null;
    if (!inode.isFile() or inode.size != k.size) return null;
    const image = io.memory(io.disk.ctx, @intCast(k.size)) orelse return null;
    volume.read(inode, 0, image) catch return null;
    var sha: [32]u8 = undefined;
    Sha256.hash(image, &sha, .{});
    if (!std.mem.eql(u8, &sha, &k.sha256)) return null;
    return .{ .kernel = .{ .generation = g.number, .image = image, .trial = false } };
}
