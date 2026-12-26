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
    /// Whether the loader can start this kernel. One it cannot start is as good as a damaged one.
    usable: *const fn (ctx: *anyopaque, image: []const u8) bool,
};

pub const Choice = union(enum) {
    /// There is no state here, or none that is readable: start what the loader starts without zpkg.
    unmanaged,
    /// The generation has no kernel of its own: start the loader's.
    loaders: struct { generation: u64, trial: bool },
    kernel: struct { generation: u64, image: []const u8, trial: bool },

    pub fn onTrial(c: Choice) bool {
        return switch (c) {
            .unmanaged => false,
            inline else => |g| g.trial,
        };
    }
};

const Slots = struct {
    volume: ext4.Volume,
    /// Where on the disk each file is, or null when it is not there or not in one piece.
    at: [2]?u64 = .{ null, null },
    bytes: [2][state.file_size]u8 = undefined,
    /// The one the state is from.
    newest: usize = 0,
    /// The highest number of any undamaged slot, also of one with an unknown version.
    seq: u64 = 0,
    /// That slot is not the one the state is from, and the client would go by it.
    superseded: bool = false,

    /// Whatever is wrong with one file, the other one is enough.
    fn load(s: *Slots) ?state.State {
        var found: ?state.State = null;
        var own: u64 = 0;
        var both = true;
        for (0..2) |i| {
            var fine = false;
            defer both = both and fine;
            s.readSlot(i) catch continue;
            const d = slots.decode(&s.bytes[i]) orelse continue;
            s.seq = @max(s.seq, d.seq);
            const decoded = state.State.decode(d.payload) orelse continue;
            fine = true;
            if (found == null or d.seq > own) {
                found = decoded;
                own = d.seq;
                s.newest = i;
            }
        }
        s.superseded = s.seq != own;
        // The one that cannot be read may have been the newer one, and name a higher generation.
        if (found != null and !both) found.?.or_higher = true;
        return found;
    }

    fn readSlot(s: *Slots, i: usize) ext4.Error!void {
        const inode = try s.volume.find(if (i == 0) state.path ++ ".0" else state.path ++ ".1");
        if (!inode.isFile() or inode.size != state.file_size) return error.Damaged;
        const at = try s.volume.whole(inode);
        try s.volume.read(inode, 0, &s.bytes[i]);
        s.at[i] = at;
    }

    /// Over the older of the two, in place, as the client does it. With only one left, over that one:
    /// a write that is cut off loses the state then, and the loader's own kernel starts. An attempt
    /// that is not counted could be repeated for ever.
    fn save(s: *Slots, io: Io, next: state.State) bool {
        // The filesystem is known to be damaged: a block may belong to more than one file.
        if (s.volume.errors) return false;
        const seq = std.math.add(u64, s.seq, 1) catch return false;
        const encoded = next.encode();
        var out: [state.file_size]u8 = undefined;
        slots.encode(&out, seq, &encoded);
        const i = if (s.isSlot(io, 1 - s.newest)) 1 - s.newest else if (s.isSlot(io, s.newest)) s.newest else return false;
        if (!io.write(io.disk.ctx, s.at[i].?, &out)) return false;
        s.newest = i;
        s.seq = seq;
        s.superseded = false;
        return true;
    }

    /// The disk itself is asked, at the place that would be written: an inode can point anywhere.
    fn isSlot(s: *Slots, io: Io, i: usize) bool {
        const at = s.at[i] orelse return false;
        var head: [slots.header_len + 1]u8 = undefined;
        if (!io.disk.read(io.disk.ctx, at, &head)) return false;
        return std.mem.eql(u8, head[0..slots.magic.len], slots.magic) and head[slots.header_len] == state.State.version;
    }
};

pub fn choose(io: Io) Choice {
    const volume = ext4.Volume.open(io.disk) catch return .unmanaged;
    var s: Slots = .{ .volume = volume };
    const found = s.load() orelse return .unmanaged;

    var b = found.boot();
    const same = !s.superseded and std.mem.eql(u8, &found.encode(), &b.next.encode());
    if (!same and !s.save(io, b.next) and found.status == .trial) {
        // An attempt that cannot be counted could be repeated for ever.
        b = found.giveUp();
    }
    if (load(io, volume, b.start)) |c| return with(c, b);
    if (b.next.status == .trial) {
        b = b.next.giveUp();
        _ = s.save(io, b.next);
        if (load(io, volume, b.start)) |c| return with(c, b);
    } else if (b.next.good.number != b.start.number) {
        // The known good kernel is damaged. The one before it is better than nothing, and the state has
        // to say so: the first process goes by it.
        b = b.next.giveUp();
        if (load(io, volume, b.start)) |c| {
            _ = s.save(io, b.next);
            return with(c, b);
        }
    }
    return .unmanaged;
}

fn with(c: Choice, b: state.State.Boot) Choice {
    var out = c;
    switch (out) {
        .unmanaged => {},
        inline else => |*g| g.trial = b.next.status == .trial,
    }
    return out;
}

/// The generation's kernel, read and checked, or null when it is not what was installed or cannot be started.
fn load(io: Io, volume: ext4.Volume, g: state.Generation) ?Choice {
    if (g.number == 0) return null;
    const k = g.kernel;
    if (k.path.len == 0) return .{ .loaders = .{ .generation = g.number, .trial = false } };
    if (k.size == 0 or k.size > max_kernel) return null;
    const inode = volume.find(k.path) catch return null;
    if (!inode.isFile() or inode.size != k.size) return null;
    const image = io.memory(io.disk.ctx, @intCast(k.size)) orelse return null;
    volume.read(inode, 0, image) catch return null;
    var sha: [32]u8 = undefined;
    Sha256.hash(image, &sha, .{});
    if (!std.mem.eql(u8, &sha, &k.sha256)) return null;
    if (!io.usable(io.disk.ctx, image)) return null;
    return .{ .kernel = .{ .generation = g.number, .image = image, .trial = false } };
}
