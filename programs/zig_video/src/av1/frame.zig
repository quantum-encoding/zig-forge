//! Decoded pictures and the per-frame state tiles share.

const std = @import("std");
const Allocator = std.mem.Allocator;
const header = @import("header.zig");
const cdf = @import("cdf.zig");

pub const Mv = extern struct {
    row: i16 = 0,
    col: i16 = 0,

    pub const invalid: Mv = .{ .row = -32768, .col = -32768 };

    pub inline fn eql(a: Mv, b: Mv) bool {
        return a.row == b.row and a.col == b.col;
    }

    pub fn neg(a: Mv) Mv {
        return .{ .row = -%a.row, .col = -%a.col };
    }
};

pub const none = -1;
/// ref_frame[0] of positions no block of this frame has written yet.
pub const unwritten = -2;

/// Mode info of one 4x4 luma unit, as later blocks, the loop filter and motion vector storage
/// read it.
pub const ModeInfo = struct {
    mv: [2]Mv = @splat(.{}),
    ref_frame: [2]i8 = .{ unwritten, none },
    size: u8 = 0,
    y_mode: u8 = 0,
    uv_mode: u8 = 0,
    segment_id: u8 = 0,
    interp_filter: [2]u8 = @splat(0),
    palette_size: [2]u8 = @splat(0),
    delta_lf: [4]i8 = @splat(0),
    is_inter: bool = false,
    skip: bool = false,
    skip_mode: bool = false,
    comp_group_idx: u8 = 0,
    compound_idx: u8 = 0,
};

pub const SavedMv = struct {
    mv: Mv = .{},
    ref_frame: i8 = none,
};

pub const Plane = struct {
    data: []align(64) u16 = &.{},
    stride: usize = 0,
    /// Size of the visible picture in this plane.
    width: usize = 0,
    height: usize = 0,

    pub fn row(self: *const Plane, y: usize) []u16 {
        return self.data[y * self.stride ..][0..self.width];
    }
};

pub const Planes = [3]Plane;

/// Luma samples that `allocPlanes` takes memory for. Narrow pictures take far more than they show.
pub fn paddedSamples(width: u32, height: u32) u64 {
    return (std.mem.alignForward(u64, width, 128) + 32) * std.mem.alignForward(u64, height, 128);
}

test "padded samples are what is allocated" {
    for ([_][2]u32{ .{ 1, 1 }, .{ 1, 4096 }, .{ 352, 288 }, .{ 129, 128 } }) |s| {
        var planes = try allocPlanes(std.testing.allocator, s[0], s[1], 1, 1, 3);
        defer freePlanes(std.testing.allocator, &planes);
        try std.testing.expectEqual(planes[0].data.len, paddedSamples(s[0], s[1]));
    }
}

pub fn allocPlanes(gpa: Allocator, width: u32, height: u32, ss_x: u1, ss_y: u1, num_planes: usize) Allocator.Error!Planes {
    var planes: Planes = @splat(.{});
    errdefer freePlanes(gpa, &planes);
    // Blocks reach past the picture up to the superblock grid.
    const aw = std.mem.alignForward(usize, width, 128) + 32;
    const ah = std.mem.alignForward(usize, height, 128);
    for (planes[0..num_planes], 0..) |*p, i| {
        const sx: u1 = if (i > 0) ss_x else 0;
        const sy: u1 = if (i > 0) ss_y else 0;
        p.stride = std.mem.alignForward(usize, aw >> sx, 32);
        p.width = (@as(usize, width) + sx) >> sx;
        p.height = (@as(usize, height) + sy) >> sy;
        p.data = try gpa.alignedAlloc(u16, .@"64", p.stride * (ah >> sy));
    }
    return planes;
}

pub fn freePlanes(gpa: Allocator, planes: *Planes) void {
    for (planes) |*p| {
        if (p.data.len > 0) gpa.free(p.data);
        p.* = .{};
    }
}

/// A finished picture with everything later frames may read from it. Reference counted by the
/// decoder, which is the only one to touch `refs`.
pub const Picture = struct {
    refs: u32,
    /// How often it is in the decoder's output queue.
    waiting: u32 = 0,
    planes: Planes = @splat(.{}),
    meta: header.RefMeta = .{},
    /// Saved motion vectors, one per 8x8 luma block.
    mvs: []SavedMv = &.{},
    segment_ids: []u8 = &.{},
    cdfs: cdf.Cdfs = .{},

    pub fn create(gpa: Allocator, size: header.FrameSize, seq: *const header.SequenceHeader) Allocator.Error!*Picture {
        const self = try gpa.create(Picture);
        self.* = .{ .refs = 1 };
        errdefer self.destroy(gpa);
        const c = seq.color;
        self.planes = try allocPlanes(gpa, @max(size.upscaled_width, size.mi_cols * 4), size.mi_rows * 4, c.subsampling_x, c.subsampling_y, c.numPlanes());
        // Intra block copy filters rows that are not decoded yet (with zero taps on them), and a
        // hostile stream must never see old memory.
        for (self.planes) |p| @memset(p.data, 0);
        setVisible(&self.planes, size.upscaled_width, size.frame_height, c);
        self.mvs = try gpa.alloc(SavedMv, @as(usize, size.mi_rows >> 1) * (size.mi_cols >> 1));
        self.segment_ids = try gpa.alloc(u8, @as(usize, size.mi_rows) * size.mi_cols);
        @memset(self.mvs, .{});
        @memset(self.segment_ids, 0);
        return self;
    }

    pub fn destroy(self: *Picture, gpa: Allocator) void {
        freePlanes(gpa, &self.planes);
        gpa.free(self.mvs);
        gpa.free(self.segment_ids);
        gpa.destroy(self);
    }

    pub fn ref(self: *Picture) *Picture {
        self.refs += 1;
        return self;
    }

    pub fn unref(self: *Picture, gpa: Allocator) void {
        self.refs -= 1;
        if (self.refs == 0) self.destroy(gpa);
    }
};

pub fn setVisible(planes: *Planes, width: u32, height: u32, c: header.ColorConfig) void {
    for (planes, 0..) |*p, i| {
        if (p.data.len == 0) continue;
        const sx: u1 = if (i > 0) c.subsampling_x else 0;
        const sy: u1 = if (i > 0) c.subsampling_y else 0;
        p.width = (@as(usize, width) + sx) >> sx;
        p.height = (@as(usize, height) + sy) >> sy;
    }
}

pub const LrUnit = struct {
    type: header.RestorationType = .none,
    wiener: [2][3]i8 = @splat(@splat(0)),
    sgr_set: u4 = 0,
    sgr_xqd: [2]i8 = @splat(0),
};

/// State shared by all tiles of the frame being decoded. Tiles write only the positions they
/// cover, so they can run at the same time.
pub const Frame = struct {
    seq: *const header.SequenceHeader,
    hdr: *const header.FrameHeader,
    pic: *Picture,
    /// Planes being reconstructed (coded, not upscaled, size).
    planes: Planes,
    num_planes: usize,
    ss_x: u1,
    ss_y: u1,
    bit_depth: u4,
    mi_rows: u32,
    mi_cols: u32,
    mi: []ModeInfo,
    /// InterTxSizes.
    inter_tx: []u8,
    /// LoopfilterTxSizes for luma, and for both chroma planes.
    lf_tx: [2][]u8,
    /// One entry per 64x64 luma block, -1 when CDEF is off for it.
    cdef_idx: []i8,
    cdef_stride: usize,
    lr_units: [3][]LrUnit,
    lr_cols: [3]u32,
    lr_rows: [3]u32,
    /// Segment ids of the primary reference frame, when they apply.
    prev_segment_ids: ?[]const u8,
    ref_pics: [header.total_refs_per_frame]?*Picture,
    /// MotionFieldMvs[ ref ], one per 8x8 luma block; empty unless use_ref_frame_mvs.
    motion_field: [header.total_refs_per_frame][]Mv,
    /// CDFs every tile starts from.
    cdfs: *const cdf.Cdfs,

    pub inline fn miAt(self: *const Frame, r: usize, c: usize) *ModeInfo {
        return &self.mi[r * self.mi_cols + c];
    }
};
