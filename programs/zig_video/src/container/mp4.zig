//! MP4 (ISO/IEC 14496-12) demuxer for the first `av01` video track, with the AV1 binding of the
//! AOM "AV1 Codec ISO Media File Format Binding". Reads progressive files (stbl) and fragmented
//! ones (moof/traf/trun). Samples come out in decoding order; edit lists are not applied. Slices
//! into the caller's buffer and allocates nothing: the sample tables are walked in place.

const std = @import("std");
const container = @import("container.zig");
const Error = container.Error;

const Box = struct { type: [4]u8, body: []const u8 };

fn u32At(data: []const u8, off: usize) Error!u32 {
    if (off > data.len or data.len - off < 4) return error.Truncated;
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

fn u64At(data: []const u8, off: usize) Error!u64 {
    if (off > data.len or data.len - off < 8) return error.Truncated;
    return std.mem.readInt(u64, data[off..][0..8], .big);
}

const Boxes = struct {
    data: []const u8,

    fn next(self: *Boxes) Error!?Box {
        if (self.data.len == 0) return null;
        var size: u64 = try u32At(self.data, 0);
        if (self.data.len < 8) return error.Truncated;
        const kind = self.data[4..8].*;
        var header: usize = 8;
        if (size == 1) {
            size = try u64At(self.data, 8);
            header = 16;
        } else if (size == 0) {
            size = self.data.len;
        }
        if (size < header) return error.InvalidContainer;
        if (size > self.data.len) return error.Truncated;
        const end: usize = @intCast(size);
        const box: Box = .{ .type = kind, .body = self.data[header..end] };
        self.data = self.data[end..];
        return box;
    }
};

fn is(box: Box, comptime name: *const [4]u8) bool {
    return std.mem.eql(u8, &box.type, name);
}

fn child(data: []const u8, comptime name: *const [4]u8) Error!?[]const u8 {
    var it: Boxes = .{ .data = data };
    while (try it.next()) |b| if (is(b, name)) return b.body;
    return null;
}

/// A full box's table of fixed-size entries after a u32 count at `count_off`.
const Table = struct {
    entries: []const u8 = &.{},
    count: u32 = 0,
    stride: usize = 4,

    fn init(body: []const u8, count_off: usize, stride: usize) Error!Table {
        const count = try u32At(body, count_off);
        const entries = body[count_off + 4 ..];
        if (@as(u64, count) * stride > entries.len) return error.Truncated;
        return .{ .entries = entries, .count = count, .stride = stride };
    }

    fn get(self: Table, i: u32, field: usize) u32 {
        std.debug.assert(i < self.count);
        return std.mem.readInt(u32, self.entries[@as(usize, i) * self.stride + field ..][0..4], .big);
    }
};

pub const Demuxer = struct {
    file: []const u8,
    info: container.Info = .{},
    track_id: u32 = 0,

    // Progressive sample tables.
    stts: Table = .{},
    ctts: Table = .{},
    ctts_signed: bool = false,
    stsc: Table = .{},
    stsz: Table = .{},
    fixed_size: u32 = 0,
    sample_count: u32 = 0,
    chunks: Table = .{},
    sample: u32 = 0,
    chunk: u32 = 0,
    stsc_index: u32 = 0,
    in_chunk: u32 = 0,
    chunk_pos: u64 = 0,
    stts_index: u32 = 0,
    stts_used: u32 = 0,
    ctts_index: u32 = 0,
    ctts_used: u32 = 0,
    dts: i64 = 0,

    // Fragments.
    trex_duration: u32 = 0,
    trex_size: u32 = 0,
    fragments: Boxes = .{ .data = &.{} },
    moof_offset: u64 = 0,
    /// Track fragments seen in this moof.
    traf_count: u32 = 0,
    trafs: Boxes = .{ .data = &.{} },
    truns: Boxes = .{ .data = &.{} },
    base_offset: u64 = 0,
    default_duration: u32 = 0,
    default_size: u32 = 0,
    data_pos: u64 = 0,
    run: Run = .{},

    const Run = struct {
        entries: []const u8 = &.{},
        left: u32 = 0,
        flags: u32 = 0,
        version: u8 = 0,
    };

    pub fn init(file: []const u8) Error!Demuxer {
        var self: Demuxer = .{ .file = file };
        var top: Boxes = .{ .data = file };
        const moov = while (try top.next()) |b| {
            if (is(b, "moov")) break b.body;
        } else return error.InvalidContainer;
        var traks: Boxes = .{ .data = moov };
        while (try traks.next()) |b| {
            if (is(b, "trak") and try self.readTrack(b.body)) break;
        } else return error.NoAv1Track;
        if (try child(moov, "mvex")) |mvex| {
            var it: Boxes = .{ .data = mvex };
            while (try it.next()) |b| if (is(b, "trex") and try u32At(b.body, 4) == self.track_id) {
                self.trex_duration = try u32At(b.body, 12);
                self.trex_size = try u32At(b.body, 16);
            };
            self.fragments = .{ .data = file };
        }
        return self;
    }

    fn readTrack(self: *Demuxer, trak: []const u8) Error!bool {
        const tkhd = try child(trak, "tkhd") orelse return error.InvalidContainer;
        const mdia = try child(trak, "mdia") orelse return error.InvalidContainer;
        const minf = try child(mdia, "minf") orelse return error.InvalidContainer;
        const stbl = try child(minf, "stbl") orelse return error.InvalidContainer;
        const stsd = try child(stbl, "stsd") orelse return error.InvalidContainer;
        if (stsd.len < 8) return error.Truncated;
        const av01 = try child(stsd[8..], "av01") orelse return false;
        if (tkhd.len < 4) return error.Truncated;
        self.track_id = try u32At(tkhd, if (tkhd[0] == 1) 20 else 12);
        const mdhd = try child(mdia, "mdhd") orelse return error.InvalidContainer;
        if (mdhd.len < 4) return error.Truncated;
        const timescale = try u32At(mdhd, if (mdhd[0] == 1) 20 else 12);
        if (timescale == 0) return error.InvalidContainer;
        // VisualSampleEntry: 78 bytes, then boxes.
        if (av01.len < 78) return error.Truncated;
        self.info = .{
            .width = std.mem.readInt(u16, av01[24..26], .big),
            .height = std.mem.readInt(u16, av01[26..28], .big),
            .timebase_num = 1,
            .timebase_den = timescale,
        };
        const av1c = try child(av01[78..], "av1C") orelse return error.InvalidContainer;
        self.info.config_obus = try container.parseAv1C(av1c);

        self.stts = try Table.init(try child(stbl, "stts") orelse return error.InvalidContainer, 4, 8);
        self.stsc = try Table.init(try child(stbl, "stsc") orelse return error.InvalidContainer, 4, 12);
        if (try child(stbl, "ctts")) |b| {
            self.ctts = try Table.init(b, 4, 8);
            self.ctts_signed = b[0] == 1;
        }
        const stsz = try child(stbl, "stsz") orelse return error.InvalidContainer;
        self.fixed_size = try u32At(stsz, 4);
        self.sample_count = try u32At(stsz, 8);
        if (self.fixed_size == 0) self.stsz = try Table.init(stsz, 8, 4);
        if (try child(stbl, "stco")) |b| {
            self.chunks = try Table.init(b, 4, 4);
        } else if (try child(stbl, "co64")) |b| {
            self.chunks = try Table.init(b, 4, 8);
        } else return error.InvalidContainer;
        return true;
    }

    fn slice(self: *const Demuxer, pos: u64, size: u32) Error![]const u8 {
        if (pos > self.file.len or size > self.file.len - pos) return error.Truncated;
        return self.file[@intCast(pos)..][0..size];
    }

    pub fn next(self: *Demuxer) Error!?container.Packet {
        if (self.sample < self.sample_count) return try self.nextProgressive();
        return self.nextFragment();
    }

    fn nextProgressive(self: *Demuxer) Error!container.Packet {
        // stsc: first_chunk (1-based), samples_per_chunk, sample_description_index.
        if (self.stsc.count == 0) return error.InvalidContainer;
        while (true) {
            if (self.chunk >= self.chunks.count) return error.InvalidContainer;
            while (self.stsc_index + 1 < self.stsc.count and
                self.stsc.get(self.stsc_index + 1, 0) <= self.chunk + 1) self.stsc_index += 1;
            if (self.in_chunk < self.stsc.get(self.stsc_index, 4)) break;
            self.chunk += 1;
            self.in_chunk = 0;
        }
        if (self.in_chunk == 0) {
            self.chunk_pos = self.chunks.get(self.chunk, 0);
            if (self.chunks.stride == 8) self.chunk_pos = self.chunk_pos << 32 | self.chunks.get(self.chunk, 4);
        }
        const size = if (self.fixed_size != 0) self.fixed_size else self.stsz.get(self.sample, 0);
        const data = try self.slice(self.chunk_pos, size);
        self.chunk_pos += size;
        self.in_chunk += 1;
        self.sample += 1;

        var offset: i64 = 0;
        while (self.ctts_index < self.ctts.count) {
            if (self.ctts_used < self.ctts.get(self.ctts_index, 0)) {
                const raw = self.ctts.get(self.ctts_index, 4);
                offset = if (self.ctts_signed) @as(i32, @bitCast(raw)) else raw;
                self.ctts_used += 1;
                break;
            }
            self.ctts_index += 1;
            self.ctts_used = 0;
        }
        const pts = self.dts +| offset;
        while (self.stts_index < self.stts.count) {
            if (self.stts_used < self.stts.get(self.stts_index, 0)) {
                self.dts +|= self.stts.get(self.stts_index, 4);
                self.stts_used += 1;
                break;
            }
            self.stts_index += 1;
            self.stts_used = 0;
        }
        return .{ .data = data, .pts = pts };
    }

    fn nextFragment(self: *Demuxer) Error!?container.Packet {
        while (true) {
            if (self.run.left > 0) return try self.nextInRun();
            if (try self.truns.next()) |b| {
                if (is(b, "trun")) try self.openRun(b.body);
                continue;
            }
            if (try self.trafs.next()) |b| {
                if (is(b, "traf")) try self.openTraf(b.body);
                continue;
            }
            const before = self.fragments.data;
            const b = try self.fragments.next() orelse return null;
            if (is(b, "moof")) {
                self.moof_offset = self.file.len - before.len;
                self.traf_count = 0;
                self.trafs = .{ .data = b.body };
            }
        }
    }

    fn openTraf(self: *Demuxer, traf: []const u8) Error!void {
        self.traf_count += 1;
        const tfhd = try child(traf, "tfhd") orelse return error.InvalidContainer;
        const flags = try u32At(tfhd, 0) & 0xffffff;
        if (try u32At(tfhd, 4) != self.track_id) return;
        var off: usize = 8;
        self.base_offset = self.moof_offset;
        if (flags & 0x1 != 0) {
            self.base_offset = try u64At(tfhd, off);
            off += 8;
        } else if (flags & 0x20000 == 0 and self.traf_count > 1) {
            // The data would begin where that of the track fragment before ends.
            return error.Unsupported;
        }
        if (flags & 0x2 != 0) off += 4;
        self.default_duration = self.trex_duration;
        self.default_size = self.trex_size;
        if (flags & 0x8 != 0) {
            self.default_duration = try u32At(tfhd, off);
            off += 4;
        }
        if (flags & 0x10 != 0) self.default_size = try u32At(tfhd, off);
        self.data_pos = self.base_offset;
        if (try child(traf, "tfdt")) |tfdt| {
            if (tfdt.len < 4) return error.Truncated;
            const t = if (tfdt[0] == 1) try u64At(tfdt, 4) else try u32At(tfdt, 4);
            self.dts = std.math.cast(i64, t) orelse return error.InvalidContainer;
        }
        self.truns = .{ .data = traf };
    }

    fn openRun(self: *Demuxer, trun: []const u8) Error!void {
        const head = try u32At(trun, 0);
        const flags = head & 0xffffff;
        const count = try u32At(trun, 4);
        var off: usize = 8;
        if (flags & 0x1 != 0) {
            const rel: i32 = @bitCast(try u32At(trun, off));
            const pos = @as(i128, self.base_offset) + rel;
            self.data_pos = std.math.cast(u64, pos) orelse return error.InvalidContainer;
            off += 4;
        }
        if (flags & 0x4 != 0) off += 4;
        if (off > trun.len) return error.Truncated;
        const stride: u64 = @as(u64, @popCount(flags & 0xf00)) * 4;
        if (stride * count > trun.len - off) return error.Truncated;
        // Without per-sample sizes nothing in the box bounds the count; the data itself must.
        if (flags & 0x200 == 0 and @as(u64, self.default_size) * count > self.file.len) return error.Truncated;
        if (flags & 0x200 == 0 and self.default_size == 0 and count > 0) return error.InvalidContainer;
        self.run = .{ .entries = trun[off..], .left = count, .flags = flags, .version = @truncate(head >> 24) };
    }

    fn nextInRun(self: *Demuxer) Error!container.Packet {
        const r = &self.run;
        r.left -= 1;
        var duration = self.default_duration;
        var size = self.default_size;
        var offset: i64 = 0;
        if (r.flags & 0x100 != 0) duration = try takeU32(&r.entries);
        if (r.flags & 0x200 != 0) size = try takeU32(&r.entries);
        if (r.flags & 0x400 != 0) _ = try takeU32(&r.entries);
        if (r.flags & 0x800 != 0) {
            const raw = try takeU32(&r.entries);
            offset = if (r.version == 0) raw else @as(i32, @bitCast(raw));
        }
        const data = try self.slice(self.data_pos, size);
        self.data_pos += size;
        const pts = self.dts +| offset;
        self.dts +|= duration;
        return .{ .data = data, .pts = pts };
    }

    fn takeU32(data: *[]const u8) Error!u32 {
        const v = try u32At(data.*, 0);
        data.* = data.*[4..];
        return v;
    }
};
