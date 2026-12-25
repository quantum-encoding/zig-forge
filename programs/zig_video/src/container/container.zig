//! Container front end: finds out what a buffer is and hands out temporal units.
//! Every demuxer works on a borrowed, whole-file slice and allocates nothing. An MP4 can
//! name the same bytes in many samples, so its length does not bound the number of packets.

const std = @import("std");
const bits = @import("../av1/bits.zig");
const obu = @import("../av1/obu.zig");

pub const ivf = @import("ivf.zig");
pub const webm = @import("webm.zig");
pub const mp4 = @import("mp4.zig");

pub const Error = error{ Truncated, InvalidContainer, NoAv1Track, Unsupported };

pub const Info = struct {
    width: u32 = 0,
    height: u32 = 0,
    /// A timestamp is `pts * timebase_num / timebase_den` seconds.
    timebase_num: u32 = 1,
    timebase_den: u32 = 1,
    /// OBUs from the av1C record (normally the sequence header).
    config_obus: []const u8 = &.{},
};

pub const Packet = struct {
    /// One temporal unit.
    data: []const u8,
    pts: i64,
    format: Format = .low_overhead,

    pub const Format = enum { low_overhead, annex_b };
};

/// AV1CodecConfigurationRecord: returns configOBUs.
pub fn parseAv1C(body: []const u8) Error![]const u8 {
    if (body.len < 4) return error.Truncated;
    if (body[0] != 0x81) return error.InvalidContainer; // marker 1, version 1
    return body[4..];
}

/// A raw OBU file in the low-overhead format ("Section 5"): split at temporal delimiters.
pub const ObuStream = struct {
    data: []const u8,
    index: i64 = 0,

    pub fn init(data: []const u8) Error!ObuStream {
        var it: obu.Iterator = .{ .data = data };
        const first = (it.next() catch return error.InvalidContainer) orelse return error.Truncated;
        if (first.type != .temporal_delimiter or first.payload.len != 0) return error.InvalidContainer;
        return .{ .data = data };
    }

    pub fn next(self: *ObuStream) Error!?Packet {
        if (self.data.len == 0) return null;
        var it: obu.Iterator = .{ .data = self.data };
        var end: usize = 0;
        while (true) {
            const o = (it.next() catch return error.Truncated) orelse break;
            if (o.type == .temporal_delimiter and end != 0) break;
            end = self.data.len - it.data.len;
        }
        const tu = self.data[0..end];
        self.data = self.data[end..];
        defer self.index += 1;
        return .{ .data = tu, .pts = self.index };
    }
};

/// A raw OBU file in the length-delimited format of Annex B.
pub const AnnexBStream = struct {
    data: []const u8,
    index: i64 = 0,

    /// Accepts the buffer only when its first temporal unit is well formed and opens with a
    /// temporal delimiter, since the format has no signature.
    pub fn init(data: []const u8) Error!AnnexBStream {
        var probe = data;
        const tu = obu.takeSized(&probe) catch return error.InvalidContainer;
        var it: obu.AnnexBIterator = .{ .data = tu };
        var n: usize = 0;
        while (it.next() catch return error.InvalidContainer) |o| : (n += 1) {
            // Later delimiters break the annex's rule, but the Argon suite has units with them.
            if (n == 0 and o.type != .temporal_delimiter) return error.InvalidContainer;
        }
        if (n < 2) return error.InvalidContainer;
        return .{ .data = data };
    }

    pub fn next(self: *AnnexBStream) Error!?Packet {
        if (self.data.len == 0) return null;
        const tu = obu.takeSized(&self.data) catch return error.Truncated;
        defer self.index += 1;
        return .{ .data = tu, .pts = self.index, .format = .annex_b };
    }
};

pub const Demuxer = union(enum) {
    ivf: ivf.Demuxer,
    webm: webm.Demuxer,
    mp4: mp4.Demuxer,
    obu: ObuStream,
    annex_b: AnnexBStream,

    /// Detects the container by its signature.
    pub fn init(data: []const u8) Error!Demuxer {
        if (data.len < 8) return error.Truncated;
        if (std.mem.eql(u8, data[0..4], "DKIF")) return .{ .ivf = try ivf.Demuxer.init(data) };
        if (std.mem.eql(u8, data[0..4], "\x1a\x45\xdf\xa3")) return .{ .webm = try webm.Demuxer.init(data) };
        const box = data[4..8];
        for ([_]*const [4]u8{ "ftyp", "styp", "moov", "free", "skip", "mdat" }) |t|
            if (std.mem.eql(u8, box, t)) return .{ .mp4 = try mp4.Demuxer.init(data) };
        if (AnnexBStream.init(data)) |s| return .{ .annex_b = s } else |_| {}
        return .{ .obu = try ObuStream.init(data) };
    }

    pub fn info(self: *const Demuxer) Info {
        return switch (self.*) {
            inline .ivf, .webm, .mp4 => |*d| d.info,
            .obu, .annex_b => .{},
        };
    }

    pub fn next(self: *Demuxer) Error!?Packet {
        return switch (self.*) {
            inline else => |*d| d.next(),
        };
    }
};
