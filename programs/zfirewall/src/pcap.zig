//! Reads classic pcap files (https://www.ietf.org/archive/id/draft-ietf-opsawg-pcap-04.html):
//! both byte orders, microseconds or nanoseconds, Ethernet or bare IP. The file is untrusted.

const std = @import("std");

pub const Record = struct { ns: u64, ip: ?[]const u8 };

pub const Reader = struct {
    data: []const u8,
    at: usize = 24,
    endian: std.builtin.Endian,
    tick: u32,
    ethernet: bool,

    pub fn init(data: []const u8) error{NotPcap}!Reader {
        if (data.len < 24) return error.NotPcap;
        const magic = std.mem.readInt(u32, data[0..4], .little);
        const endian: std.builtin.Endian, const tick: u32 = switch (magic) {
            0xA1B2C3D4 => .{ .little, 1000 },
            0xA1B23C4D => .{ .little, 1 },
            0xD4C3B2A1 => .{ .big, 1000 },
            0x4D3CB2A1 => .{ .big, 1 },
            else => return error.NotPcap,
        };
        const link = std.mem.readInt(u32, data[20..24], endian) & 0x0FFFFFFF;
        return .{ .data = data, .endian = endian, .tick = tick, .ethernet = switch (link) {
            1 => true,
            101, 228, 229 => false,
            else => return error.NotPcap,
        } };
    }

    /// The next packet; `ip` is null for a frame that is not IP. A cut-off file just ends.
    pub fn next(r: *Reader) ?Record {
        const rest = r.data[r.at..];
        if (rest.len < 16) return null;
        const seconds: u64 = std.mem.readInt(u32, rest[0..4], r.endian);
        const part: u64 = std.mem.readInt(u32, rest[4..8], r.endian);
        const len = std.mem.readInt(u32, rest[8..12], r.endian);
        if (len > rest.len - 16) return null;
        r.at += 16 + @as(usize, len);
        const frame = rest[16..][0..len];
        return .{ .ns = seconds * std.time.ns_per_s + part * r.tick, .ip = if (r.ethernet) ipOf(frame) else frame };
    }
};

/// The IP packet in an Ethernet frame, or null. The type must agree with the packet's version.
pub fn ipOf(frame: []const u8) ?[]const u8 {
    if (frame.len < 15) return null;
    const version = frame[14] >> 4;
    return switch (std.mem.readInt(u16, frame[12..14], .big)) {
        0x0800 => if (version == 4) frame[14..] else null,
        0x86DD => if (version == 6) frame[14..] else null,
        else => null,
    };
}

test "a hostile pcap ends, whatever it says" {
    var prng = std.Random.DefaultPrng.init(1);
    const rng = prng.random();
    for (0..20_000) |_| {
        var buf: [128]u8 = undefined;
        const n = rng.uintAtMost(usize, buf.len);
        rng.bytes(buf[0..n]);
        if (n >= 24) {
            buf[0..4].* = .{ 0xD4, 0xC3, 0xB2, 0xA1 };
            buf[20..24].* = .{ 1, 0, 0, 0 };
            if (n >= 40) buf[32..36].* = .{ rng.int(u8) & 63, 0, 0, 0 };
        }
        const data = try std.testing.allocator.dupe(u8, buf[0..n]);
        defer std.testing.allocator.free(data);
        var r = Reader.init(data) catch continue;
        while (r.next()) |x| if (x.ip) |ip| try std.testing.expect(ip.len > 0);
    }
}
