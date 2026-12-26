//! The boot loader's side, on filesystems made by e2fsprogs.

const std = @import("std");
const data = @import("testdata");
const zpkg = @import("root.zig");
const ext4 = zpkg.ext4;
const boot = zpkg.boot;
const slots = zpkg.slots;
const state = zpkg.state;
const testing = std.testing;
const Allocator = std.mem.Allocator;

pub const Machine = struct {
    a: Allocator,
    image: []u8,
    writes: usize = 0,
    broken: bool = false,
    /// A kernel that starts with this cannot be started.
    unusable: []const u8 = "none",

    pub fn init(a: Allocator, image: []const u8) !Machine {
        return .{ .a = a, .image = try a.dupe(u8, image) };
    }
    pub fn io(m: *Machine) boot.Io {
        return .{ .disk = .{ .ctx = m, .read = read }, .write = write, .memory = memory, .usable = usable };
    }
    fn read(ctx: *anyopaque, offset: u64, buf: []u8) bool {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        if (offset > m.image.len or buf.len > m.image.len - offset) return false;
        @memcpy(buf, m.image[@intCast(offset)..][0..buf.len]);
        return true;
    }
    fn write(ctx: *anyopaque, offset: u64, bytes: []const u8) bool {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        if (m.broken or offset > m.image.len or bytes.len > m.image.len - offset) return false;
        @memcpy(m.image[@intCast(offset)..][0..bytes.len], bytes);
        m.writes += 1;
        return true;
    }
    fn memory(ctx: *anyopaque, len: usize) ?[]u8 {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        return m.a.alloc(u8, len) catch null;
    }

    fn usable(ctx: *anyopaque, image: []const u8) bool {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        return !std.mem.startsWith(u8, image, m.unusable);
    }
    /// The one place where `bytes` is.
    fn only(m: *Machine, bytes: []const u8) !usize {
        const i = std.mem.indexOf(u8, m.image, bytes) orelse return error.NotThere;
        if (std.mem.indexOfPos(u8, m.image, i + 1, bytes) != null) return error.Twice;
        return i;
    }
    fn remove(m: *Machine, slot: u8) !void {
        const v = try ext4.Volume.open(m.io().disk);
        const dir = try v.find("zpkg");
        const block: usize = @intCast((try v.blockOf(dir, 0)).? * v.block_size);
        const name = std.mem.indexOf(u8, m.image[block..][0..v.block_size], &.{ 's', 't', 'a', 't', 'e', '.', slot }).?;
        m.image[block + name] = 'x';
    }

    fn at(m: *Machine, path: []const u8) !usize {
        const v = try ext4.Volume.open(m.io().disk);
        return @intCast(try v.whole(try v.find(path)));
    }
    pub fn put(m: *Machine, slot: usize, seq: u64, s: state.State) !void {
        const offset = try m.at(if (slot == 0) "zpkg/state.0" else "zpkg/state.1");
        slots.encode(m.image[offset..][0..state.file_size], seq, &s.encode());
    }
    fn get(m: *Machine) !state.State {
        var best: ?slots.Decoded = null;
        for ([_][]const u8{ "zpkg/state.0", "zpkg/state.1" }) |p| {
            const d = slots.decode(m.image[try m.at(p)..][0..state.file_size]) orelse continue;
            if (best == null or d.seq > best.?.seq) best = d;
        }
        return state.State.decode(best.?.payload).?;
    }
};

const Listed = struct { path: []const u8, size: u64, sha256: []const u8, first: u64, last: u64 };

fn listed(line: []const u8) !Listed {
    var f = std.mem.splitScalar(u8, line, ' ');
    return .{
        .path = f.next().?,
        .size = try std.fmt.parseInt(u64, f.next().?, 10),
        .sha256 = f.next().?,
        .first = try std.fmt.parseInt(u64, f.next().?, 10),
        .last = try std.fmt.parseInt(u64, f.next().?, 10),
    };
}

/// A generation whose kernel is the one e2fsprogs put there.
pub fn generation(number: u64, files: []const u8) !state.Generation {
    var lines = std.mem.tokenizeScalar(u8, files, '\n');
    while (lines.next()) |line| {
        const l = try listed(line);
        if (!std.mem.endsWith(u8, l.path, "/boot/kernel") or l.path["zpkg/store/".len] != '0' + @as(u8, @intCast(number))) continue;
        return .{ .number = number, .kernel = .{ .path = l.path, .size = l.size, .sha256 = try zpkg.json.unhex(32, l.sha256) } };
    }
    return error.NoSuchKernel;
}

test "ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ data.ext4_fs, data.ext4_files }, .{ data.ext2_fs, data.ext2_files } }) |fs| {
        var m: Machine = try .init(a, fs[0]);
        const v = try ext4.Volume.open(m.io().disk);
        var lines = std.mem.tokenizeScalar(u8, fs[1], '\n');
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            const l = try listed(line);
            errdefer std.debug.print("{s}\n", .{l.path});
            const i = try v.find(l.path);
            try testing.expect(i.isFile());
            try testing.expectEqual(l.size, i.size);
            const content = try a.alloc(u8, @intCast(l.size));
            try v.read(i, 0, content);
            try testing.expectEqualStrings(l.sha256, &zpkg.json.hexDigest(content));
            if (l.size == 0) continue;
            try testing.expectEqual(l.first, (try v.blockOf(i, 0)).?);
            try testing.expectEqual(l.last, (try v.blockOf(i, (l.size - 1) / v.block_size)).?);
            // From the middle, across block borders.
            const part = try a.alloc(u8, @intCast(l.size / 3));
            try v.read(i, l.size / 2, part);
            try testing.expectEqualSlices(u8, content[@intCast(l.size / 2)..][0..part.len], part);
        }
        try testing.expectEqual(27, count);
        try testing.expectError(error.NotFound, v.find("zpkg/none"));
        try testing.expectError(error.NotFound, v.find("empty/x"));
        // Nor is a file a directory, whatever is in it.
        try testing.expectError(error.NotFound, v.find("posing/root/zpkg/state.0"));
        // Links are not followed.
        try testing.expectError(error.NotFound, v.find("link/state.0"));
        try testing.expectError(error.Damaged, v.whole(try v.find("holes")));
    }
}

test "a file that goes on behind the end of the filesystem is not read, nor found for writing" {
    for ([_][2][]const u8{ .{ data.ext4_fs, data.ext4_files }, .{ data.ext2_fs, data.ext2_files } }) |fs| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var m: Machine = try .init(arena.allocator(), fs[0]);
        var v = try ext4.Volume.open(m.io().disk);
        const g = try generation(1, fs[1]);
        const i = try v.find(g.kernel.path);
        const content = try arena.allocator().alloc(u8, @intCast(i.size));
        try v.read(i, 0, content);
        const slot = try v.find("zpkg/state.0");
        _ = try v.whole(slot);
        // The disk goes on, with something else on it.
        v.blocks = (try v.blockOf(i, (i.size - 1) / v.block_size)).?;
        try testing.expectError(error.Damaged, v.read(i, 0, content));
        v.blocks = (try v.blockOf(slot, (slot.size - 1) / v.block_size)).?;
        try testing.expectError(error.Damaged, v.whole(slot));
    }
}

fn expectKernel(want: u64, trial: bool, files: []const u8, c: boot.Choice) !void {
    try testing.expectEqual(want, c.kernel.generation);
    try testing.expectEqual(trial, c.kernel.trial);
    const g = try generation(want, files);
    try testing.expectEqualStrings(&std.fmt.bytesToHex(g.kernel.sha256, .lower), &zpkg.json.hexDigest(c.kernel.image));
}

test "loader: three attempts at a trial, each written down first, then back for good" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ data.ext4_fs, data.ext4_files }, .{ data.ext2_fs, data.ext2_files } }) |fs| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        try testing.expectEqual(boot.Choice.unmanaged, boot.choose(m.io()));
        try testing.expectEqual(0, m.writes);
        try m.put(0, 8, .{ .target = try generation(1, fs[1]) });
        try m.put(1, 9, .{ .status = .trial, .tries = 3, .target = try generation(2, fs[1]), .good = try generation(1, fs[1]) });
        for ([_]u8{ 2, 1, 0 }, 0..) |left, n| {
            // The newest state is what a power cut during the write falls back on.
            const newest = try m.at(if (n % 2 == 0) "zpkg/state.1" else "zpkg/state.0");
            const before = m.image[newest..][0..state.file_size].*;
            try expectKernel(2, true, fs[1], boot.choose(m.io()));
            try testing.expectEqualSlices(u8, &before, m.image[newest..][0..state.file_size]);
            try testing.expectEqual(left, (try m.get()).tries);
            try testing.expectEqual(2, (try m.get()).booted);
        }
        for (0..2) |_| {
            try expectKernel(1, false, fs[1], boot.choose(m.io()));
            const s = try m.get();
            try testing.expectEqual(1, s.booted);
            try testing.expectEqual(2, s.failed);
            try testing.expectEqual(.confirmed, s.status);
        }
    }
}

test "loader: a damaged kernel, a damaged state, a disk that does not take writes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try generation(1, data.ext4_files);
    const two = try generation(2, data.ext4_files);
    const trial: state.State = .{ .status = .trial, .tries = 3, .target = two, .good = one };

    var m: Machine = try .init(a, data.ext4_fs);
    try m.put(0, 1, trial);
    m.image[try m.at(two.kernel.path) + 60999] ^= 1;
    try expectKernel(1, false, data.ext4_files, boot.choose(m.io()));
    try testing.expectEqual(2, (try m.get()).failed);

    // Confirmed, and damaged since: the one before it.
    m = try .init(a, data.ext4_fs);
    try m.put(0, 1, .{ .target = two, .good = one });
    m.image[try m.at(two.kernel.path)] ^= 1;
    try expectKernel(1, false, data.ext4_files, boot.choose(m.io()));
    // And the state says so, or the first process would start the files of the other one.
    try testing.expectEqual(1, (try m.get()).live().number);
    try testing.expectEqual(1, (try m.get()).booted);
    try testing.expectEqual(2, (try m.get()).failed);
    const writes = m.writes;
    m.image[try m.at(one.kernel.path)] ^= 1;
    try testing.expectEqual(boot.Choice.unmanaged, boot.choose(m.io()));
    try testing.expectEqual(writes, m.writes);

    // The newest copy of the state was cut off while it was written: the one before it counts.
    m = try .init(a, data.ext4_fs);
    try m.put(0, 1, .{ .target = one });
    try m.put(1, 2, trial);
    m.image[try m.at("zpkg/state.1") + 100] ^= 1;
    try expectKernel(1, false, data.ext4_files, boot.choose(m.io()));

    // Attempts that cannot be counted are not made.
    m = try .init(a, data.ext4_fs);
    try m.put(0, 1, trial);
    m.broken = true;
    try expectKernel(1, false, data.ext4_files, boot.choose(m.io()));

    m = try .init(a, data.ext4_fs);
    try m.put(0, 1, .{ .target = .{ .number = 5 } });
    try testing.expectEqual(5, boot.choose(m.io()).loaders.generation);

    const lost = try a.alloc(u8, 3000);
    @memset(lost, 0);
    m.image = lost;
    try testing.expectEqual(boot.Choice.unmanaged, boot.choose(m.io()));
}

const filesystems = [_][2][]const u8{ .{ data.ext4_fs, data.ext4_files }, .{ data.ext2_fs, data.ext2_files } };

test "loader: one state file is enough, and the attempts are counted in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| for ([_]u8{ 0, 1 }) |lost| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        const trial: state.State = .{ .status = .trial, .tries = 3, .target = try generation(2, fs[1]), .good = try generation(1, fs[1]) };
        try m.put(1 - lost, 7, trial);
        try m.remove('0' + lost);
        const left = try m.at(if (lost == 0) "zpkg/state.1" else "zpkg/state.0");
        for ([_]u8{ 2, 1, 0 }) |tries| {
            try expectKernel(2, true, fs[1], boot.choose(m.io()));
            const s = state.State.decode(slots.decode(m.image[left..][0..state.file_size]).?.payload).?;
            try testing.expectEqual(tries, s.tries);
        }
        try expectKernel(1, false, fs[1], boot.choose(m.io()));
        try expectKernel(1, false, fs[1], boot.choose(m.io()));
        // Three attempts and the end of them; what is so already is not written again.
        try testing.expectEqual(4, m.writes);
    };
}

test "loader: a state file whose blocks are another file's is not written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        const one = try generation(1, fs[1]);
        const two = try generation(2, fs[1]);
        try m.put(0, 7, .{ .status = .trial, .tries = 3, .target = two, .good = one });
        try m.put(1, 6, .{ .target = one });
        const v = try ext4.Volume.open(m.io().disk);
        const victim = try v.find(one.kernel.path);
        const map = try m.only(&(try v.find("zpkg/state.1")).map);
        @memcpy(m.image[map..][0..60], &victim.map);
        try testing.expectEqual(try v.blockOf(victim, 0), try v.blockOf(try v.find("zpkg/state.1"), 0));
        // Every attempt is counted, in the file that is one.
        for (0..3) |_| try expectKernel(2, true, fs[1], boot.choose(m.io()));
        // Its digest is looked at: the kernel is whole.
        try expectKernel(1, false, fs[1], boot.choose(m.io()));

        // Both are elsewhere: nothing is written, and a trial is not started.
        m = try .init(arena.allocator(), fs[0]);
        const trial: state.State = .{ .status = .trial, .tries = 3, .target = two, .good = one };
        var bytes: [state.file_size]u8 = undefined;
        slots.encode(&bytes, 7, &trial.encode());
        // Read as a state, and gone when it is looked at again.
        var moving: Moving = .{ .m = &m, .slot = &bytes, .at = .{ try m.at("zpkg/state.0"), try m.at("zpkg/state.1") } };
        try expectKernel(1, false, fs[1], boot.choose(moving.io()));
        try testing.expectEqual(0, m.writes);
    }
}

/// A disk that has the state at the places of its files when they are read whole, and other data when only the
/// start of them is.
const Moving = struct {
    m: *Machine,
    slot: []const u8,
    at: [2]usize,

    fn io(x: *Moving) boot.Io {
        return .{ .disk = .{ .ctx = x, .read = read }, .write = write, .memory = memory, .usable = usable };
    }
    fn read(ctx: *anyopaque, offset: u64, buf: []u8) bool {
        const x: *Moving = @ptrCast(@alignCast(ctx));
        for (x.at) |at| if (offset >= at and offset < at + state.file_size and buf.len >= 1024) {
            const into: usize = @intCast(offset - at);
            @memcpy(buf, x.slot[into..][0..buf.len]);
            return true;
        };
        return Machine.read(x.m, offset, buf);
    }
    fn write(ctx: *anyopaque, offset: u64, bytes: []const u8) bool {
        const x: *Moving = @ptrCast(@alignCast(ctx));
        return Machine.write(x.m, offset, bytes);
    }
    fn memory(ctx: *anyopaque, len: usize) ?[]u8 {
        const x: *Moving = @ptrCast(@alignCast(ctx));
        return Machine.memory(x.m, len);
    }
    fn usable(_: *anyopaque, _: []const u8) bool {
        return true;
    }
};

test "loader: nothing is written to a filesystem marked as damaged" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        try m.put(0, 7, .{ .status = .trial, .tries = 3, .target = try generation(2, fs[1]), .good = try generation(1, fs[1]) });
        // s_state, EXT2_ERROR_FS.
        m.image[1024 + 58] |= 2;
        const before = try arena.allocator().dupe(u8, m.image);
        try expectKernel(1, false, fs[1], boot.choose(m.io()));
        try testing.expectEqualSlices(u8, before, m.image);
        m.image[1024 + 58] &= ~@as(u8, 2);
        try expectKernel(2, true, fs[1], boot.choose(m.io()));
    }
}

test "loader: a kernel that it cannot start counts as damaged, on trial or confirmed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| for ([_]state.Status{ .trial, .confirmed }) |status| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        const two = try generation(2, fs[1]);
        try m.put(0, 7, .{ .status = status, .tries = if (status == .trial) 3 else 0, .target = two, .good = try generation(1, fs[1]) });
        const v = try ext4.Volume.open(m.io().disk);
        m.unusable = m.image[@intCast((try v.blockOf(try v.find(two.kernel.path), 0)).? * v.block_size)..][0..64];
        try expectKernel(1, false, fs[1], boot.choose(m.io()));
        try testing.expectEqual(1, (try m.get()).live().number);
        try testing.expectEqual(2, (try m.get()).failed);
        m.unusable = "";
        try testing.expectEqual(boot.Choice.unmanaged, boot.choose(m.io()));
    };
}

test "loader: a state that may not have been the newest says so when it is written again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| for ([_]bool{ true, false }) |damaged| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        const s: state.State = .{ .status = .trial, .tries = 3, .target = try generation(2, fs[1]), .good = try generation(1, fs[1]), .highest = 2 };
        try m.put(0, 7, s);
        try m.put(1, 6, s);
        if (damaged) m.image[try m.at("zpkg/state.1") + 60] ^= 1;
        try expectKernel(2, true, fs[1], boot.choose(m.io()));
        const now = try m.get();
        try testing.expectEqual(2, now.tries);
        try testing.expectEqual(2, now.highest);
        try testing.expectEqual(damaged, now.or_higher);
    };
}

test "loader: a newer state of an unknown version leaves the older one in force" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (filesystems) |fs| for ([_]usize{ 0, 1 }) |unknown| {
        var m: Machine = try .init(arena.allocator(), fs[0]);
        const one = try generation(1, fs[1]);
        try m.put(1 - unknown, 7, .{ .target = one, .booted = 1 });
        var other = (state.State{ .target = try generation(2, fs[1]) }).encode();
        other[0] = state.State.version + 1;
        const at = try m.at(if (unknown == 0) "zpkg/state.0" else "zpkg/state.1");
        slots.encode(m.image[at..][0..state.file_size], 8, &other);
        const before = m.image[at..][0..state.file_size].*;
        try expectKernel(1, false, fs[1], boot.choose(m.io()));
        // The client goes by the highest number, and has to come to the same answer.
        try testing.expectEqual(1, (try m.get()).target.number);
        try testing.expectEqualSlices(u8, &before, m.image[at..][0..state.file_size]);
    };
}
