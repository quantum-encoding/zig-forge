//! WebM/Matroska demuxer (RFC 9559 over the EBML of RFC 8794) for the first V_AV1 track.
//! Reads Segment > Info, Tracks and Clusters (SimpleBlock and BlockGroup); everything else is
//! skipped. Unknown-size Segments and Clusters are read. Laced blocks are refused: AV1 blocks hold
//! one temporal unit. Slices into the caller's buffer; allocates nothing.

const std = @import("std");
const container = @import("container.zig");
const Error = container.Error;

const id_ebml = 0x1A45DFA3;
const id_doctype = 0x4282;
const id_segment = 0x18538067;
const id_info = 0x1549A966;
const id_timestamp_scale = 0x2AD7B1;
const id_tracks = 0x1654AE6B;
const id_track_entry = 0xAE;
const id_track_number = 0xD7;
const id_codec_id = 0x86;
const id_codec_private = 0x63A2;
const id_video = 0xE0;
const id_pixel_width = 0xB0;
const id_pixel_height = 0xBA;
const id_cluster = 0x1F43B675;
const id_timestamp = 0xE7;
const id_simple_block = 0xA3;
const id_block_group = 0xA0;
const id_block = 0xA1;

const Element = struct {
    id: u32,
    /// Null when the element has an unknown size.
    body: ?[]const u8,
    /// Everything after the element's header.
    rest: []const u8,
};

const Vint = struct { value: u64, len: usize, unknown: bool };

fn readVint(data: []const u8, max_len: usize) Error!Vint {
    if (data.len == 0) return error.Truncated;
    const len: usize = @as(usize, @clz(data[0])) + 1;
    if (len > max_len) return error.InvalidContainer;
    if (len > data.len) return error.Truncated;
    var v: u64 = data[0] & (@as(u16, 0xff) >> @intCast(len));
    for (data[1..len]) |b| v = v << 8 | b;
    return .{ .value = v, .len = len, .unknown = v == (@as(u64, 1) << @intCast(7 * len)) - 1 };
}

fn readElement(data: []const u8) Error!Element {
    const id = try readVint(data, 4);
    // Element ids keep their length marker.
    const full_id = @as(u32, @intCast(id.value)) | @as(u32, 1) << @intCast(7 * id.len);
    const after_id = data[id.len..];
    const size = try readVint(after_id, 8);
    const rest = after_id[size.len..];
    if (size.unknown) {
        if (full_id != id_segment and full_id != id_cluster) return error.InvalidContainer;
        return .{ .id = full_id, .body = null, .rest = rest };
    }
    if (size.value > rest.len) return error.Truncated;
    return .{ .id = full_id, .body = rest[0..@intCast(size.value)], .rest = rest };
}

const Children = struct {
    data: []const u8,

    fn next(self: *Children) Error!?Element {
        if (self.data.len == 0) return null;
        const e = try readElement(self.data);
        const body = e.body orelse return error.InvalidContainer;
        self.data = e.rest[body.len..];
        return e;
    }
};

fn uint(body: []const u8) Error!u64 {
    if (body.len > 8) return error.InvalidContainer;
    var v: u64 = 0;
    for (body) |b| v = v << 8 | b;
    return v;
}

pub const Demuxer = struct {
    /// Unread elements of the Segment, or of an open Cluster.
    data: []const u8,
    /// Bytes of the Segment after the open Cluster, when its size is known.
    after_cluster: ?[]const u8 = null,
    cluster_time: u64 = 0,
    in_cluster: bool = false,
    track: u64,
    info: container.Info,

    pub fn init(data: []const u8) Error!Demuxer {
        const head = try readElement(data);
        if (head.id != id_ebml) return error.InvalidContainer;
        const head_body = head.body orelse return error.InvalidContainer;
        var kids: Children = .{ .data = head_body };
        while (try kids.next()) |e| if (e.id == id_doctype) {
            const doctype = std.mem.trimEnd(u8, e.body.?, "\x00");
            if (!std.mem.eql(u8, doctype, "webm") and !std.mem.eql(u8, doctype, "matroska"))
                return error.InvalidContainer;
        };
        var rest = head.rest[head_body.len..];
        const segment = while (rest.len > 0) {
            const e = try readElement(rest);
            if (e.id == id_segment) break e;
            const body = e.body orelse return error.InvalidContainer;
            rest = e.rest[body.len..];
        } else return error.Truncated;

        var self: Demuxer = .{ .data = segment.body orelse segment.rest, .track = 0, .info = .{} };
        var scale: u64 = 1_000_000;
        var found = false;
        while (self.data.len > 0) {
            const e = try readElement(self.data);
            if (e.id == id_cluster) break;
            const body = e.body orelse return error.InvalidContainer;
            if (e.id == id_info) {
                var k: Children = .{ .data = body };
                while (try k.next()) |c| if (c.id == id_timestamp_scale) {
                    scale = try uint(c.body.?);
                };
            } else if (e.id == id_tracks and !found) {
                found = try self.readTracks(body);
            }
            self.data = e.rest[body.len..];
        }
        if (!found) return error.NoAv1Track;
        if (scale == 0 or scale > std.math.maxInt(u32)) return error.InvalidContainer;
        self.info.timebase_num = @intCast(scale);
        self.info.timebase_den = 1_000_000_000;
        return self;
    }

    fn readTracks(self: *Demuxer, tracks: []const u8) Error!bool {
        var entries: Children = .{ .data = tracks };
        while (try entries.next()) |entry| {
            if (entry.id != id_track_entry) continue;
            var number: u64 = 0;
            var is_av1 = false;
            var info: container.Info = .{};
            var fields: Children = .{ .data = entry.body.? };
            while (try fields.next()) |f| {
                const body = f.body.?;
                switch (f.id) {
                    id_track_number => number = try uint(body),
                    id_codec_id => is_av1 = std.mem.eql(u8, std.mem.trimEnd(u8, body, "\x00"), "V_AV1"),
                    id_codec_private => info.config_obus = try container.parseAv1C(body),
                    id_video => {
                        var v: Children = .{ .data = body };
                        while (try v.next()) |c| switch (c.id) {
                            id_pixel_width => info.width = std.math.cast(u32, try uint(c.body.?)) orelse return error.InvalidContainer,
                            id_pixel_height => info.height = std.math.cast(u32, try uint(c.body.?)) orelse return error.InvalidContainer,
                            else => {},
                        };
                    },
                    else => {},
                }
            }
            if (is_av1) {
                self.track = number;
                self.info = info;
                return true;
            }
        }
        return false;
    }

    pub fn next(self: *Demuxer) Error!?container.Packet {
        while (true) {
            if (self.data.len == 0) {
                if (!self.in_cluster) return null;
                self.in_cluster = false;
                self.data = self.after_cluster orelse return null;
                self.after_cluster = null;
                continue;
            }
            const e = try readElement(self.data);
            if (e.id == id_cluster) {
                // A Cluster inside one of known size is malformed; inside one of unknown size it
                // is the next Cluster.
                if (self.in_cluster and self.after_cluster != null) return error.InvalidContainer;
                self.in_cluster = true;
                self.cluster_time = 0;
                if (e.body) |body| {
                    self.data = body;
                    self.after_cluster = e.rest[body.len..];
                } else {
                    self.data = e.rest;
                }
                continue;
            }
            const body = e.body orelse return error.InvalidContainer;
            self.data = e.rest[body.len..];
            if (!self.in_cluster) continue;
            switch (e.id) {
                id_timestamp => self.cluster_time = try uint(body),
                id_simple_block => if (try self.block(body)) |p| return p,
                id_block_group => {
                    var kids: Children = .{ .data = body };
                    while (try kids.next()) |c| if (c.id == id_block) {
                        if (try self.block(c.body.?)) |p| return p;
                    };
                },
                else => {},
            }
        }
    }

    fn block(self: *const Demuxer, body: []const u8) Error!?container.Packet {
        const track = try readVint(body, 8);
        const rest = body[track.len..];
        if (rest.len < 3) return error.Truncated;
        if (track.value != self.track) return null;
        if (rest[2] & 0x06 != 0) return error.Unsupported; // lacing
        const relative = std.mem.readInt(i16, rest[0..2], .big);
        const base = std.math.cast(i64, self.cluster_time) orelse return error.InvalidContainer;
        const pts = std.math.add(i64, base, relative) catch return error.InvalidContainer;
        return .{ .data = rest[3..], .pts = pts };
    }
};
