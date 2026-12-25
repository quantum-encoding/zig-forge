//! IVF demuxer: a 32-byte file header, then frames of (u32 size, u64 timestamp, data), all little
//! endian. Slices into the caller's buffer; allocates nothing.

const std = @import("std");
const container = @import("container.zig");
const Error = container.Error;

pub const Demuxer = struct {
    data: []const u8,
    info: container.Info,

    pub fn init(data: []const u8) Error!Demuxer {
        if (data.len < 32) return error.Truncated;
        if (!std.mem.eql(u8, data[0..4], "DKIF")) return error.InvalidContainer;
        const version = std.mem.readInt(u16, data[4..6], .little);
        const header_len = std.mem.readInt(u16, data[6..8], .little);
        if (version != 0 or header_len < 32) return error.InvalidContainer;
        if (header_len > data.len) return error.Truncated;
        if (!std.mem.eql(u8, data[8..12], "AV01")) return error.NoAv1Track;
        return .{
            .data = data[header_len..],
            .info = .{
                .width = std.mem.readInt(u16, data[12..14], .little),
                .height = std.mem.readInt(u16, data[14..16], .little),
                .timebase_den = std.mem.readInt(u32, data[16..20], .little),
                .timebase_num = std.mem.readInt(u32, data[20..24], .little),
            },
        };
    }

    pub fn next(self: *Demuxer) Error!?container.Packet {
        if (self.data.len == 0) return null;
        if (self.data.len < 12) return error.Truncated;
        const size = std.mem.readInt(u32, self.data[0..4], .little);
        const pts = std.mem.readInt(u64, self.data[4..12], .little);
        const body = self.data[12..];
        if (size > body.len) return error.Truncated;
        self.data = body[size..];
        return .{ .data = body[0..size], .pts = @bitCast(pts) };
    }
};
