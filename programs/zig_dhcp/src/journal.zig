//! Keeps a server's leases on disk. Every change is one record at the end of a file, durable
//! before the client hears of it. A record is 128 octets with a checksum, so whatever a power
//! cut left at the end is recognized and dropped. The file is written anew at start and when it
//! has grown long.

const std = @import("std");
const table = @import("table.zig");
const Table = table.Table;
const Entry = table.Entry;

pub const record_len = 128;
const magic = "zDH1".*;

pub const Error = error{StorageFailed};

/// Where the file is. Implemented by the caller.
pub const Storage = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Add to the end of the file. Once this returns, a power cut cannot undo it.
        append: *const fn (*anyopaque, []const u8) Error!void,
        /// Start a new file beside the one in use; `add` to it; `commit` puts it in the other's
        /// place, whole and durable, or fails and leaves the old one.
        begin: *const fn (*anyopaque) Error!void,
        add: *const fn (*anyopaque, []const u8) Error!void,
        commit: *const fn (*anyopaque) Error!void,
    };
};

pub const Record = struct {
    state: table.State,
    len: u8,
    until: u64,
    /// The server's clock when it was written.
    at: u64,
    address: table.Address,
    key: table.Key,
    mac: [6]u8,
    name_buf: [table.max_name]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn name(r: *const Record) []const u8 {
        return r.name_buf[0..r.name_len];
    }

    pub fn of(e: *const Entry, now: u64) Record {
        var r: Record = .{ .state = e.state, .len = e.len, .until = e.until, .at = now, .address = e.address, .key = e.key, .mac = e.mac, .name_len = e.name_len };
        @memcpy(r.name_buf[0..e.name_len], e.name());
        return r;
    }

    pub fn encode(r: *const Record) [record_len]u8 {
        var b: [record_len]u8 = @splat(0);
        b[0..4].* = magic;
        b[8] = @intFromEnum(r.state);
        b[9] = r.len;
        std.mem.writeInt(u64, b[16..24], r.until, .little);
        std.mem.writeInt(u64, b[24..32], r.at, .little);
        b[32..48].* = r.address;
        b[48..64].* = r.key;
        b[64..70].* = r.mac;
        b[70] = r.name_len;
        b[71..128].* = r.name_buf;
        std.mem.writeInt(u32, b[4..8], std.hash.Crc32.hash(b[8..]), .little);
        return b;
    }

    /// Null when damaged.
    pub fn decode(b: *const [record_len]u8) ?Record {
        if (!std.mem.eql(u8, b[0..4], &magic)) return null;
        if (std.mem.readInt(u32, b[4..8], .little) != std.hash.Crc32.hash(b[8..])) return null;
        const state: table.State = switch (b[8]) {
            0 => .unused,
            2 => .leased,
            3 => .declined,
            else => return null,
        };
        if (b[9] > 128 or b[70] > table.max_name) return null;
        return .{
            .state = state,
            .len = b[9],
            .until = std.mem.readInt(u64, b[16..24], .little),
            .at = std.mem.readInt(u64, b[24..32], .little),
            .address = b[32..48].*,
            .key = b[48..64].*,
            .mac = b[64..70].*,
            .name_len = b[70],
            .name_buf = b[71..128].*,
        };
    }
};

pub const Journal = struct {
    storage: Storage,
    /// Records added since the file was last written anew.
    added: u32 = 0,
    /// The end of the file is not known to be whole, so nothing may be added to it.
    broken: bool = true,

    /// Call once the table holds what was read, before anything is recorded.
    pub fn open(storage: Storage, t: *Table, now: u64) Error!Journal {
        var j: Journal = .{ .storage = storage };
        try j.rewrite(t, now);
        return j;
    }

    pub fn write(j: *Journal, t: *Table, e: *const Entry, now: u64) Error!void {
        // The new file holds `e` as well.
        if (j.broken or j.added >= @max(1024, 2 * t.len)) return j.rewrite(t, now);
        const b = Record.of(e, now).encode();
        j.storage.vtable.append(j.storage.ctx, &b) catch |err| {
            j.broken = true;
            return err;
        };
        j.added += 1;
    }

    fn rewrite(j: *Journal, t: *Table, now: u64) Error!void {
        const s = j.storage;
        // If this fails half way, which file is in place is not known.
        j.broken = true;
        try s.vtable.begin(s.ctx);
        for (t.used()) |*e| {
            var r: Record = .of(e, now);
            // An offer is not a lease. The key is kept, as for an address that ran out.
            if (r.state == .offered) r.state = .unused;
            if (r.state == .unused and std.mem.eql(u8, &r.key, &table.no_key)) continue;
            try s.vtable.add(s.ctx, &r.encode());
        }
        try s.vtable.commit(s.ctx);
        j.added = 0;
        j.broken = false;
    }
};
