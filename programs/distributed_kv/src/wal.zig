//! The log on the disk: what a node promised, which it must know again after a crash.
//!
//!     header  "KVRAFT02", 16 random bytes, id of the node, digest of the members, CRC-32 of these
//!     batch   marker (4), length (4), number (8), CRC-32 of the records (4), CRC-32 of these (4), records
//!     record  1, term (8), vote (8) + 1 or 0 | 2, index (8), term (8), kind (1), length (4), data
//!             | 3: here a damaged end was cut off
//!
//! What happens between two calls of `sync` is one batch, written at once, and the next is written only when it is
//! durable. So a crash can only damage the last batch: a damaged one with another behind it was durable once, and
//! what it said may have been confirmed to somebody. Then the node must not start: it would break its word.
//!
//! When a sync fails, the system may take for written what isn't on the disk, show it to the next start, and find
//! nothing to do at the next sync. So a start writes the last batch again before it believes in it.
//!
//! The checksums begin with the random bytes, so that no value looks like a batch.

const std = @import("std");
const raft = @import("raft.zig");
const Allocator = std.mem.Allocator;
const Crc = std.hash.Crc32;

/// Where the log is kept: a file, or in the simulator the memory of a disk.
pub const File = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (ctx: *anyopaque, at: u64, into: []u8) anyerror!void,
        write: *const fn (ctx: *anyopaque, at: u64, bytes: []const u8) anyerror!void,
        /// All that was written is durable, and so is the length.
        sync: *const fn (ctx: *anyopaque) anyerror!void,
        size: *const fn (ctx: *anyopaque) anyerror!u64,
        cut: *const fn (ctx: *anyopaque, size: u64) anyerror!void,
        /// Keeps a copy of the end that could not be read.
        aside: *const fn (ctx: *anyopaque, from: u64, size: u64) anyerror!void,
    };

    fn read(f: File, at: u64, into: []u8) !void {
        return f.vtable.read(f.ctx, at, into);
    }
};

const magic = "KVRAFT02";
pub const header_size = 8 + 16 + 8 + 8 + 4;
pub const batch_header = 4 + 4 + 8 + 4 + 4;
const marker = [4]u8{ 0xb7, 'l', 'o', 'g' };
const state_size = 1 + 8 + 8 + 1;
const entry_size = 1 + 8 + 8 + 1 + 4;

/// Changes when the members do: a log belongs to one group of nodes.
pub fn members(nodes: []const raft.NodeId) u64 {
    var sum: u64 = nodes.len;
    // Whatever their order.
    for (nodes) |id| sum +%= std.hash.Wyhash.hash(1, std.mem.asBytes(&std.mem.nativeToLittle(u64, id)));
    return sum;
}

pub const Log = struct {
    gpa: Allocator,
    file: File,
    salt: [16]u8,
    size: u64,
    number: u64 = 0,
    /// The batch being made, with room for its header.
    batch: std.ArrayListUnmanaged(u8) = .empty,
    /// Bytes of a batch that a crash cut short.
    set_aside: u64 = 0,

    /// Makes an empty log; the file has to be empty.
    pub fn create(file: File, id: raft.NodeId, nodes: []const raft.NodeId, salt: [16]u8) !void {
        var h: [header_size]u8 = undefined;
        h[0..8].* = magic.*;
        h[8..24].* = salt;
        std.mem.writeInt(u64, h[24..32], id, .little);
        std.mem.writeInt(u64, h[32..40], members(nodes), .little);
        std.mem.writeInt(u32, h[40..44], Crc.hash(h[0..40]), .little);
        if (try file.vtable.size(file.ctx) != 0) return error.NotEmpty;
        try file.vtable.write(file.ctx, 0, &h);
        try file.vtable.sync(file.ctx);
    }

    /// Reads what there is. `restored` is the caller's, its entries belong to `gpa`.
    pub fn open(gpa: Allocator, file: File, id: raft.NodeId, nodes: []const raft.NodeId, restored: *raft.Raft.Restored) !Log {
        const size = try file.vtable.size(file.ctx);
        var h: [header_size]u8 = undefined;
        if (size < h.len) return error.NotALog;
        try file.read(0, &h);
        if (!std.mem.eql(u8, h[0..6], magic[0..6]) or std.mem.readInt(u32, h[40..44], .little) != Crc.hash(h[0..40])) return error.NotALog;
        if (!std.mem.eql(u8, h[6..8], magic[6..8])) return error.OtherVersion;
        if (std.mem.readInt(u64, h[24..32], .little) != id) return error.OtherNode;
        if (std.mem.readInt(u64, h[32..40], .little) != members(nodes)) return error.OtherMembers;

        var self: Log = .{ .gpa = gpa, .file = file, .salt = h[8..24].*, .size = header_size };
        var found: raft.Raft.Restored = .{};
        errdefer {
            for (found.log.items) |e| gpa.free(e.data);
            found.log.deinit(gpa);
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(gpa);
        var last: struct { at: u64, size: u64 } = .{ .at = 0, .size = header_size };
        while (self.size < size) {
            const records = try self.batchAt(&buf, self.size, size) orelse break;
            last = .{ .at = self.size, .size = batch_header + records.len };
            // Its checksum is right, so it says what was written: anything else is a fault, not damage.
            try self.replay(records, &found);
            self.size += batch_header + records.len;
            self.number += 1;
        }
        if (self.size < size and try self.batchBehind(size)) return error.DamagedLog;
        // Those before it were durable when it was begun.
        try buf.resize(gpa, @intCast(last.size));
        try file.read(last.at, buf.items);
        try file.vtable.write(file.ctx, last.at, buf.items);
        try file.vtable.sync(file.ctx);
        if (self.size < size) {
            self.set_aside = size - self.size;
            try file.vtable.aside(file.ctx, self.size, self.set_aside);
            found.lost_end = true;
            errdefer self.batch.deinit(gpa);
            try self.begin(1);
            try self.batch.append(gpa, 3);
            // Over the damage, and only then is the rest cut off: until one says that something is lost, the other does.
            try sync(&self);
            if (self.size < size) try file.vtable.cut(file.ctx, self.size);
            try file.vtable.sync(file.ctx);
        }
        restored.* = found;
        return self;
    }

    pub fn deinit(self: *Log) void {
        self.batch.deinit(self.gpa);
    }

    fn checksum(self: *const Log, number: u64, records: []const u8) u32 {
        var c = Crc.init();
        c.update(&self.salt);
        var n: [12]u8 = undefined;
        std.mem.writeInt(u64, n[0..8], number, .little);
        std.mem.writeInt(u32, n[8..12], @intCast(records.len), .little);
        c.update(&n);
        c.update(records);
        return c.final();
    }

    const Header = struct { number: u64, len: u32, crc: u32 };

    fn headerCrc(self: *const Log, h: *const [batch_header]u8) u32 {
        var c = Crc.init();
        c.update(&self.salt);
        c.update(h[0..20]);
        return c.final();
    }

    fn header(self: *const Log, h: *const [batch_header]u8) ?Header {
        if (!std.mem.eql(u8, h[0..4], &marker) or std.mem.readInt(u32, h[20..24], .little) != self.headerCrc(h)) return null;
        return .{ .len = std.mem.readInt(u32, h[4..8], .little), .number = std.mem.readInt(u64, h[8..16], .little), .crc = std.mem.readInt(u32, h[16..20], .little) };
    }

    /// The batch with the next number, or null if there is no whole one here.
    fn batchAt(self: *const Log, buf: *std.ArrayListUnmanaged(u8), at: u64, size: u64) !?[]const u8 {
        if (size - at < batch_header) return null;
        var h: [batch_header]u8 = undefined;
        try self.file.read(at, &h);
        const x = self.header(&h) orelse return null;
        if (x.number != self.number or x.len > size - at - batch_header) return null;
        try buf.resize(self.gpa, x.len);
        try self.file.read(at + batch_header, buf.items);
        return if (x.crc == self.checksum(x.number, buf.items)) buf.items else null;
    }

    /// Whether a later batch was begun. Its header is enough, and reading no more than that keeps this short
    /// whatever the values are.
    fn batchBehind(self: *const Log, size: u64) !bool {
        var window: [64 * 1024]u8 = undefined;
        var at = self.size + 1;
        while (at + batch_header <= size) {
            const n: usize = @intCast(@min(window.len, size - at));
            try self.file.read(at, window[0..n]);
            var i: usize = 0;
            while (i + batch_header <= n) : (i += 1) {
                i = std.mem.indexOfPos(u8, window[0..n], i, &marker) orelse break;
                if (i + batch_header > n) break;
                const x = self.header(window[i..][0..batch_header]) orelse continue;
                if (x.number > self.number) return true;
            }
            at += n - batch_header + 1;
        }
        return false;
    }

    fn replay(self: *const Log, records: []const u8, to: *raft.Raft.Restored) !void {
        var r = records;
        while (r.len > 0) switch (r[0]) {
            1 => {
                if (r.len < state_size) return error.InvalidLog;
                to.term = std.mem.readInt(u64, r[1..9], .little);
                to.vote = if (r[17] == 1) std.mem.readInt(u64, r[9..17], .little) else null;
                r = r[state_size..];
            },
            2 => {
                if (r.len < entry_size) return error.InvalidLog;
                const index = std.mem.readInt(u64, r[1..9], .little);
                const kind: raft.Kind = switch (r[17]) {
                    0 => .noop,
                    1 => .command,
                    else => return error.InvalidLog,
                };
                const len = std.mem.readInt(u32, r[18..22], .little);
                if (len > r.len - entry_size or index == 0 or index > to.log.items.len + 1) return error.InvalidLog;
                for (to.log.items[@intCast(index - 1)..]) |e| self.gpa.free(e.data);
                to.log.items.len = @intCast(index - 1);
                try to.log.ensureUnusedCapacity(self.gpa, 1);
                try to.log.append(self.gpa, .{
                    .term = std.mem.readInt(u64, r[9..17], .little),
                    .kind = kind,
                    .data = try self.gpa.dupe(u8, r[entry_size..][0..len]),
                });
                to.lost_end = false;
                r = r[entry_size + len ..];
            },
            3 => {
                to.lost_end = true;
                r = r[1..];
            },
            else => return error.InvalidLog,
        };
    }

    // ---- as the storage of a node ----

    pub fn storage(self: *Log) raft.Storage {
        return .{ .ctx = self, .vtable = &.{ .state = state, .append = append, .sync = sync } };
    }

    fn begin(self: *Log, more: usize) !void {
        if (self.batch.items.len == 0) try self.batch.appendNTimes(self.gpa, 0, batch_header);
        try self.batch.ensureUnusedCapacity(self.gpa, more);
    }

    fn state(ctx: *anyopaque, term: raft.Term, vote: ?raft.NodeId) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        var r: [state_size]u8 = undefined;
        r[0] = 1;
        std.mem.writeInt(u64, r[1..9], term, .little);
        std.mem.writeInt(u64, r[9..17], vote orelse 0, .little);
        r[17] = @intFromBool(vote != null);
        try self.begin(r.len);
        try self.batch.appendSlice(self.gpa, &r);
    }

    fn append(ctx: *anyopaque, first: raft.Index, entries: []const raft.Entry) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        for (entries, first..) |e, index| {
            var r: [entry_size]u8 = undefined;
            r[0] = 2;
            std.mem.writeInt(u64, r[1..9], index, .little);
            std.mem.writeInt(u64, r[9..17], e.term, .little);
            r[17] = @intFromEnum(e.kind);
            std.mem.writeInt(u32, r[18..22], std.math.cast(u32, e.data.len) orelse return error.TooLarge, .little);
            try self.begin(r.len + e.data.len);
            try self.batch.appendSlice(self.gpa, &r);
            try self.batch.appendSlice(self.gpa, e.data);
        }
    }

    fn sync(ctx: *anyopaque) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        if (self.batch.items.len == 0) return;
        const b = self.batch.items;
        const records = b[batch_header..];
        b[0..4].* = marker;
        std.mem.writeInt(u32, b[4..8], std.math.cast(u32, records.len) orelse return error.TooLarge, .little);
        std.mem.writeInt(u64, b[8..16], self.number, .little);
        std.mem.writeInt(u32, b[16..20], self.checksum(self.number, records), .little);
        std.mem.writeInt(u32, b[20..24], self.headerCrc(b[0..batch_header]), .little);
        try self.file.vtable.write(self.file.ctx, self.size, b);
        try self.file.vtable.sync(self.file.ctx);
        self.size += b.len;
        self.number += 1;
        if (self.batch.capacity > 1 << 22) self.batch.clearAndFree(self.gpa) else self.batch.clearRetainingCapacity();
    }
};
