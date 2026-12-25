//! Tile decoding: the block syntax of AV1 spec sections 5.11 (tile data) with the CDF selection of
//! 8.3.2, and the order in which prediction and residual are applied.
//!
//! Function and variable names follow the specification's. A TileDecoder touches only its own
//! state and the parts of the shared Frame its tile covers.

const std = @import("std");
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");
const intra = @import("intra.zig");
const transform = @import("transform.zig");
const mvpred = @import("mvpred.zig");
const inter = @import("inter.zig");
const cdf = @import("cdf.zig");
const SymbolDecoder = @import("symbol.zig").SymbolDecoder;
const Frame = frame.Frame;
const Mv = frame.Mv;
const ModeInfo = frame.ModeInfo;

pub const Error = error{InvalidBitstream};

pub const block_8x8 = 3;
pub const block_32x32 = 9;
pub const block_64x64 = 12;
pub const block_128x128 = 15;
pub const block_invalid = 22;
const tx_4x4 = 0;
const tx_16x16 = 2;
const tx_32x32 = 3;
const tx_64x64 = 4;
const tx_16x64 = 17;
const tx_64x16 = 18;

// YMode values of inter blocks.
pub const nearestmv = 14;
pub const nearmv = 15;
pub const globalmv = 16;
pub const newmv = 17;
pub const nearest_nearestmv = 18;
pub const near_nearmv = 19;
pub const nearest_newmv = 20;
pub const new_nearestmv = 21;
pub const near_newmv = 22;
pub const new_nearmv = 23;
pub const global_globalmv = 24;
pub const new_newmv = 25;

pub const MotionMode = enum(u2) { simple, obmc, local_warp };
pub const CompoundType = enum(u3) { wedge, diffwtd, average, intra, distance };

const none = frame.none;
const intra_frame = header.intra_frame;

pub inline fn blockWidth(size: u8) u32 {
    return @as(u32, t.num_4x4_blocks_wide[size]) * 4;
}

pub inline fn blockHeight(size: u8) u32 {
    return @as(u32, t.num_4x4_blocks_high[size]) * 4;
}

/// Variables of the block being decoded.
pub const Block = struct {
    mi_row: u32,
    mi_col: u32,
    size: u8,
    bw4: u32,
    bh4: u32,
    has_chroma: bool,
    avail_u: bool,
    avail_l: bool,
    avail_u_chroma: bool,
    avail_l_chroma: bool,
    skip: bool = false,
    skip_mode: bool = false,
    is_inter: bool = false,
    use_intrabc: bool = false,
    lossless: bool = false,
    segment_id: u8 = 0,
    ref_frame: [2]i8 = .{ intra_frame, none },
    y_mode: u8 = 0,
    uv_mode: u8 = 0,
    angle_delta_y: i32 = 0,
    angle_delta_uv: i32 = 0,
    cfl_alpha: [2]i32 = @splat(0),
    use_filter_intra: bool = false,
    filter_intra_mode: u8 = 0,
    palette_size: [2]u8 = @splat(0),
    palette_colors: [3][8]u16 = undefined,
    tx_size: u8 = 0,
    interp_filter: [2]u8 = @splat(0),
    mv: [2]Mv = @splat(.{}),
    motion_mode: MotionMode = .simple,
    compound_type: CompoundType = .average,
    interintra: bool = false,
    interintra_mode: u8 = 0,
    wedge_interintra: bool = false,
    wedge_index: u8 = 0,
    wedge_sign: u1 = 0,
    mask_type: u1 = 0,
    comp_group_idx: u8 = 0,
    compound_idx: u8 = 0,
    max_luma_w: usize = 0,
    max_luma_h: usize = 0,
    qindex: u8 = 0,
    /// Neighbouring reference frames, for the contexts of inter syntax.
    left_ref: [2]i8 = .{ intra_frame, none },
    above_ref: [2]i8 = .{ intra_frame, none },
    /// Local warp: samples found, and the model fitted to them.
    num_samples: u32 = 0,
    cand_list: [8][4]i32 = undefined,
    local_warp: [6]i32 = undefined,
    local_valid: bool = false,

    pub fn isCompound(self: *const Block) bool {
        return self.ref_frame[1] > intra_frame;
    }

    fn leftIntra(self: *const Block) bool {
        return self.left_ref[0] <= intra_frame;
    }

    fn aboveIntra(self: *const Block) bool {
        return self.above_ref[0] <= intra_frame;
    }

    fn leftSingle(self: *const Block) bool {
        return self.left_ref[1] <= intra_frame;
    }

    fn aboveSingle(self: *const Block) bool {
        return self.above_ref[1] <= intra_frame;
    }
};

/// Contexts along the top of the tile, one entry per 4x4 unit (chroma arrays in chroma units).
pub const AboveContext = struct {
    level: [3][]u8,
    dc: [3][]u8,
    seg_pred: []u8,
    palette: [2][][8]u16,

    /// Room for `cols` 4x4 columns.
    pub fn init(gpa: std.mem.Allocator, cols: usize) std.mem.Allocator.Error!AboveContext {
        const bytes = try gpa.alloc(u8, cols * 7);
        errdefer gpa.free(bytes);
        const colors = try gpa.alloc([8]u16, cols * 2);
        return .{
            .level = .{ bytes[0..cols], bytes[cols..][0..cols], bytes[2 * cols ..][0..cols] },
            .dc = .{ bytes[3 * cols ..][0..cols], bytes[4 * cols ..][0..cols], bytes[5 * cols ..][0..cols] },
            .seg_pred = bytes[6 * cols ..][0..cols],
            .palette = .{ colors[0..cols], colors[cols..] },
        };
    }

    pub fn deinit(self: *AboveContext, gpa: std.mem.Allocator) void {
        const cols = self.seg_pred.len;
        gpa.free(self.level[0].ptr[0 .. cols * 7]);
        gpa.free(self.palette[0].ptr[0 .. cols * 2]);
    }

    fn clear(self: *AboveContext) void {
        for (self.level) |s| @memset(s, 0);
        for (self.dc) |s| @memset(s, 0);
        @memset(self.seg_pred, 0);
    }
};

const LeftContext = struct {
    level: [3][32]u8 = @splat(@splat(0)),
    dc: [3][32]u8 = @splat(@splat(0)),
    seg_pred: [32]u8 = @splat(0),
    palette: [2][32][8]u16 = undefined,
};

/// Coefficient levels live in a grid with room to the right and below, so that context reads
/// need no bounds checks: 32 + 4 columns, 32 + 4 rows (and one more for the offset {4, 0}).
const level_stride = 36;

const TxClass = enum(u2) { two_d = 0, horiz = 1, vert = 2 };

fn txClass(tx_type: u8) TxClass {
    return switch (tx_type) {
        transform.v_dct, transform.v_adst, transform.v_flipadst => .vert,
        transform.h_dct, transform.h_adst, transform.h_flipadst => .horiz,
        else => .two_d,
    };
}

const base_offsets: [3][5]usize = blk: {
    var o: [3][5]usize = undefined;
    for (&o, t.sig_ref_diff_offset) |*c, s| for (c, s) |*e, rc| {
        e.* = @as(usize, rc[0]) * level_stride + rc[1];
    };
    break :blk o;
};

const br_offsets: [3][3]usize = blk: {
    var o: [3][3]usize = undefined;
    for (&o, t.mag_ref_offset_with_tx_class) |*c, s| for (c, s) |*e, rc| {
        e.* = @as(usize, rc[0]) * level_stride + rc[1];
    };
    break :blk o;
};

const default_scans = [19][]const u16{
    &t.default_scan_4x4,   &t.default_scan_8x8,   &t.default_scan_16x16, &t.default_scan_32x32,
    &t.default_scan_32x32, &t.default_scan_4x8,   &t.default_scan_8x4,   &t.default_scan_8x16,
    &t.default_scan_16x8,  &t.default_scan_16x32, &t.default_scan_32x16, &t.default_scan_32x32,
    &t.default_scan_32x32, &t.default_scan_4x16,  &t.default_scan_16x4,  &t.default_scan_8x32,
    &t.default_scan_32x8,  &t.default_scan_16x32, &t.default_scan_32x16,
};

fn mrowScan(tx_size: u8) []const u16 {
    return switch (tx_size) {
        0 => &t.mrow_scan_4x4,
        1 => &t.mrow_scan_8x8,
        2 => &t.mrow_scan_16x16,
        5 => &t.mrow_scan_4x8,
        6 => &t.mrow_scan_8x4,
        7 => &t.mrow_scan_8x16,
        8 => &t.mrow_scan_16x8,
        13 => &t.mrow_scan_4x16,
        else => &t.mrow_scan_16x4,
    };
}

fn mcolScan(tx_size: u8) []const u16 {
    return switch (tx_size) {
        0 => &t.mcol_scan_4x4,
        1 => &t.mcol_scan_8x8,
        2 => &t.mcol_scan_16x16,
        5 => &t.mcol_scan_4x8,
        6 => &t.mcol_scan_8x4,
        7 => &t.mcol_scan_8x16,
        8 => &t.mcol_scan_16x8,
        13 => &t.mcol_scan_4x16,
        else => &t.mcol_scan_16x4,
    };
}

pub fn findTxSize(w: u32, h: u32) u8 {
    for (t.tx_width, t.tx_height, 0..) |tw, th, i| if (tw == w and th == h) return @intCast(i);
    unreachable;
}

pub const TileDecoder = struct {
    f: *Frame,
    sd: SymbolDecoder,
    cdf: cdf.Cdfs,
    above: AboveContext,
    left: LeftContext = .{},
    mi_row_start: u32 = 0,
    mi_row_end: u32 = 0,
    mi_col_start: u32 = 0,
    mi_col_end: u32 = 0,
    current_q_index: u8 = 0,
    read_deltas: bool = false,
    delta_lf: [4]i8 = @splat(0),
    ref_sgr_xqd: [3][2]i8 = undefined,
    ref_lr_wiener: [3][2][3]i8 = undefined,
    /// BlockDecoded, offset by one row and column.
    block_decoded: [3][34 * 34]bool = undefined,
    b: Block = undefined,
    mvs: mvpred.State = .{},
    /// TxTypes of the current superblock.
    tx_types: [32 * 32]u8 = undefined,
    color_map: [2][64 * 64]u8 = undefined,
    levels: [level_stride * 37]u8 = @splat(0),
    dequant: [32 * 32]i32 = @splat(0),
    pred: inter.Scratch = undefined,

    /// Decodes one tile whose data is `data`; `row` and `col` are its tile coordinates.
    pub fn decode(self: *TileDecoder, f: *Frame, data: []const u8, row: usize, col: usize) Error!void {
        const ti = &f.hdr.tile_info;
        self.f = f;
        self.mi_row_start = ti.mi_row_starts[row];
        self.mi_row_end = ti.mi_row_starts[row + 1];
        self.mi_col_start = ti.mi_col_starts[col];
        self.mi_col_end = ti.mi_col_starts[col + 1];
        self.current_q_index = f.hdr.quant.base_q_idx;
        self.sd = SymbolDecoder.init(data, f.hdr.disable_cdf_update);
        self.cdf = f.cdfs.*;
        self.above.clear();
        self.delta_lf = @splat(0);
        self.ref_sgr_xqd = @splat(t.sgrproj_xqd_mid);
        self.ref_lr_wiener = @splat(@splat(t.wiener_taps_mid));

        const sb_size: u8 = if (f.seq.use_128x128_superblock) block_128x128 else block_64x64;
        const sb4: u32 = t.num_4x4_blocks_wide[sb_size];
        var r = self.mi_row_start;
        while (r < self.mi_row_end) : (r += sb4) {
            self.left = .{};
            var c = self.mi_col_start;
            while (c < self.mi_col_end) : (c += sb4) {
                self.read_deltas = f.hdr.delta_q_present;
                self.clearCdef(r, c, sb4);
                self.clearBlockDecodedFlags(r, c, sb4);
                self.readLr(r, c, sb4);
                try self.decodePartition(r, c, sb_size);
                // Checked here and not only at the end, so that a short tile costs little.
                if (self.sd.overrun()) return error.InvalidBitstream;
            }
        }
    }

    pub fn isInside(self: *const TileDecoder, r: i64, c: i64) bool {
        return c >= self.mi_col_start and c < self.mi_col_end and r >= self.mi_row_start and r < self.mi_row_end;
    }

    // ---- superblock level --------------------------------------------------------------------

    fn clearCdef(self: *TileDecoder, r: u32, c: u32, sb4: u32) void {
        const f = self.f;
        const n = sb4 / 16;
        for (0..n) |i| for (0..n) |j| {
            const y = (r >> 4) + i;
            const x = (c >> 4) + j;
            if (x < f.cdef_stride and y * f.cdef_stride + x < f.cdef_idx.len) f.cdef_idx[y * f.cdef_stride + x] = -1;
        };
    }

    fn clearBlockDecodedFlags(self: *TileDecoder, r: u32, c: u32, sb4: u32) void {
        const f = self.f;
        for (self.block_decoded[0..f.num_planes], 0..) |*flags, plane| {
            const sx: u5 = if (plane > 0) f.ss_x else 0;
            const sy: u5 = if (plane > 0) f.ss_y else 0;
            const w = (self.mi_col_end - c) >> sx;
            const h = (self.mi_row_end - r) >> sy;
            @memset(flags, false);
            for (0..(sb4 >> sx) + 2) |x| flags[x] = x == 0 or x - 1 < w;
            for (1..(sb4 >> sy) + 2) |y| flags[y * 34] = y - 1 < h;
            flags[((sb4 >> sy) + 1) * 34] = false;
        }
    }

    fn readCdef(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        if (b.skip or f.hdr.coded_lossless or !f.seq.enable_cdef or f.hdr.allow_intrabc) return;
        const r = b.mi_row >> 4;
        const c = b.mi_col >> 4;
        const at = &f.cdef_idx[r * f.cdef_stride + c];
        if (at.* != -1) return;
        const v: i8 = @intCast(self.sd.literal(f.hdr.cdef.bits));
        const rows = f.cdef_idx.len / f.cdef_stride;
        var y = r;
        while (y < r + @max(b.bh4 / 16, 1) and y < rows) : (y += 1) {
            var x = c;
            while (x < c + @max(b.bw4 / 16, 1) and x < f.cdef_stride) : (x += 1) f.cdef_idx[y * f.cdef_stride + x] = v;
        }
    }

    fn readLr(self: *TileDecoder, r: u32, c: u32, sb4: u32) void {
        const f = self.f;
        if (f.hdr.allow_intrabc) return;
        for (0..f.num_planes) |plane| {
            if (f.hdr.lr.type[plane] == .none) continue;
            const sx: u5 = if (plane > 0) f.ss_x else 0;
            const sy: u5 = if (plane > 0) f.ss_y else 0;
            const unit = @as(u32, 1) << f.hdr.lr.size_log2[plane];
            const row_start = (r * (@as(u32, 4) >> sy) + unit - 1) / unit;
            const row_end = @min(f.lr_rows[plane], ((r + sb4) * (@as(u32, 4) >> sy) + unit - 1) / unit);
            var num = @as(u32, 4) >> sx;
            var den = unit;
            if (f.hdr.size.useSuperres()) {
                num *= f.hdr.size.superres_denom;
                den *= 8;
            }
            const col_start = (c * num + den - 1) / den;
            const col_end = @min(f.lr_cols[plane], ((c + sb4) * num + den - 1) / den);
            var ur = row_start;
            while (ur < row_end) : (ur += 1) {
                var uc = col_start;
                while (uc < col_end) : (uc += 1) self.readLrUnit(plane, &f.lr_units[plane][ur * f.lr_cols[plane] + uc]);
            }
        }
    }

    fn readLrUnit(self: *TileDecoder, plane: usize, unit: *frame.LrUnit) void {
        const sd = &self.sd;
        unit.type = switch (self.f.hdr.lr.type[plane]) {
            .wiener => if (sd.flag(&self.cdf.use_wiener)) .wiener else .none,
            .sgrproj => if (sd.flag(&self.cdf.use_sgrproj)) .sgrproj else .none,
            else => @fromBackingInt(@intCast(sd.symbol(&self.cdf.restoration_type))),
        };
        switch (unit.type) {
            .wiener => for (&unit.wiener, &self.ref_lr_wiener[plane]) |*coefs, *refs| {
                coefs[0] = 0;
                for (@intFromBool(plane > 0)..3) |j| {
                    const v = sd.signedSubexpWithRef(t.wiener_taps_min[j], @as(i32, t.wiener_taps_max[j]) + 1, @intCast(t.wiener_taps_k[j]), refs[j]);
                    coefs[j] = @intCast(v);
                    refs[j] = @intCast(v);
                }
            },
            .sgrproj => {
                unit.sgr_set = @intCast(sd.literal(4));
                const refs = &self.ref_sgr_xqd[plane];
                for (0..2) |i| {
                    const lo: i32 = t.sgrproj_xqd_min[i];
                    const hi: i32 = t.sgrproj_xqd_max[i];
                    var v: i32 = 0;
                    if (t.sgr_params[unit.sgr_set][i * 2] != 0) {
                        v = sd.signedSubexpWithRef(lo, hi + 1, 4, refs[i]);
                    } else if (i == 1) {
                        v = std.math.clamp(128 - @as(i32, refs[0]), lo, hi);
                    }
                    unit.sgr_xqd[i] = @intCast(v);
                    refs[i] = @intCast(v);
                }
            },
            else => {},
        }
    }

    // ---- partition ---------------------------------------------------------------------------

    fn decodePartition(self: *TileDecoder, r: u32, c: u32, size: u8) Error!void {
        const f = self.f;
        if (r >= f.mi_rows or c >= f.mi_cols) return;
        const num4 = t.num_4x4_blocks_wide[size];
        const half: u32 = num4 >> 1;
        const quarter = half >> 1;
        const has_rows = r + half < f.mi_rows;
        const has_cols = c + half < f.mi_cols;
        const partition: u8 = if (size < block_8x8)
            0
        else if (!has_rows and !has_cols) 3 else self.readPartition(r, c, size, has_rows, has_cols);
        const sub = t.partition_subsize[partition][size];
        const split = t.partition_subsize[3][size];
        if (sub == block_invalid) return error.InvalidBitstream;
        // Unusual chroma shapes, possible only with 4:2:2, are forbidden.
        if (f.num_planes > 1 and t.subsampled_size[sub][f.ss_x][f.ss_y] == block_invalid) return error.InvalidBitstream;
        switch (partition) {
            0 => try self.decodeBlock(r, c, sub),
            1 => {
                try self.decodeBlock(r, c, sub);
                if (has_rows) try self.decodeBlock(r + half, c, sub);
            },
            2 => {
                try self.decodeBlock(r, c, sub);
                if (has_cols) try self.decodeBlock(r, c + half, sub);
            },
            3 => {
                try self.decodePartition(r, c, sub);
                try self.decodePartition(r, c + half, sub);
                try self.decodePartition(r + half, c, sub);
                try self.decodePartition(r + half, c + half, sub);
            },
            4 => {
                try self.decodeBlock(r, c, split);
                try self.decodeBlock(r, c + half, split);
                try self.decodeBlock(r + half, c, sub);
            },
            5 => {
                try self.decodeBlock(r, c, sub);
                try self.decodeBlock(r + half, c, split);
                try self.decodeBlock(r + half, c + half, split);
            },
            6 => {
                try self.decodeBlock(r, c, split);
                try self.decodeBlock(r + half, c, split);
                try self.decodeBlock(r, c + half, sub);
            },
            7 => {
                try self.decodeBlock(r, c, sub);
                try self.decodeBlock(r, c + half, split);
                try self.decodeBlock(r + half, c + half, split);
            },
            8 => for (0..4) |i| {
                const rr = r + quarter * @as(u32, @intCast(i));
                if (rr < f.mi_rows) try self.decodeBlock(rr, c, sub);
            },
            else => for (0..4) |i| {
                const cc = c + quarter * @as(u32, @intCast(i));
                if (cc < f.mi_cols) try self.decodeBlock(r, cc, sub);
            },
        }
    }

    fn readPartition(self: *TileDecoder, r: u32, c: u32, size: u8, has_rows: bool, has_cols: bool) u8 {
        const f = self.f;
        const bsl = t.mi_width_log2[size];
        const above = r > self.mi_row_start and t.mi_width_log2[f.miAt(r - 1, c).size] < bsl;
        const left = c > self.mi_col_start and t.mi_height_log2[f.miAt(r, c - 1).size] < bsl;
        const ctx = @as(usize, @intFromBool(left)) * 2 + @intFromBool(above);
        const k = &self.cdf;
        if (has_rows and has_cols) return switch (bsl) {
            1 => self.sd.symbol(&k.partition_w8[ctx]),
            2 => self.sd.symbol(&k.partition_w16[ctx]),
            3 => self.sd.symbol(&k.partition_w32[ctx]),
            4 => self.sd.symbol(&k.partition_w64[ctx]),
            else => self.sd.symbol(&k.partition_w128[ctx]),
        };
        const p: []const u16 = switch (bsl) {
            1 => &k.partition_w8[ctx],
            2 => &k.partition_w16[ctx],
            3 => &k.partition_w32[ctx],
            4 => &k.partition_w64[ctx],
            else => &k.partition_w128[ctx],
        };
        // Partition types that count towards a split when only split or horz (vert) can be coded.
        const for_horz = [_]u8{ 2, 3, 4, 6, 7, 9 };
        const for_vert = [_]u8{ 1, 3, 4, 5, 6, 8 };
        var psum: u32 = 0;
        for (if (has_cols) for_horz else for_vert) |v| {
            // 8x8 blocks have only the four basic types, 128x128 blocks no 4:1 ones.
            if (bsl == 1 and v > 3) continue;
            if (size == block_128x128 and v >= 8) continue;
            psum += p[v] - p[v - 1];
        }
        const split = self.sd.boolWith(32768 - psum);
        if (split) return 3;
        return if (has_cols) 1 else 2;
    }

    // ---- block -------------------------------------------------------------------------------

    fn decodeBlock(self: *TileDecoder, r: u32, c: u32, size: u8) Error!void {
        const f = self.f;
        const bw4: u32 = t.num_4x4_blocks_wide[size];
        const bh4: u32 = t.num_4x4_blocks_high[size];
        const sx = f.ss_x == 1;
        const sy = f.ss_y == 1;
        const has_chroma = f.num_planes > 1 and
            !(bh4 == 1 and sy and r & 1 == 0) and !(bw4 == 1 and sx and c & 1 == 0);
        const avail_u = r > self.mi_row_start;
        const avail_l = c > self.mi_col_start;
        self.b = .{
            .mi_row = r,
            .mi_col = c,
            .size = size,
            .bw4 = bw4,
            .bh4 = bh4,
            .has_chroma = has_chroma,
            .avail_u = avail_u,
            .avail_l = avail_l,
            .avail_u_chroma = has_chroma and (if (sy and bh4 == 1) r >= self.mi_row_start + 2 else avail_u),
            .avail_l_chroma = has_chroma and (if (sx and bw4 == 1) c >= self.mi_col_start + 2 else avail_l),
        };
        const b = &self.b;
        if (f.hdr.isIntra()) try self.intraFrameModeInfo() else try self.interFrameModeInfo();
        self.paletteTokens();
        self.readBlockTxSize();
        if (b.skip) self.resetBlockContext();
        self.storeModeInfo();
        b.qindex = f.hdr.qindexFrom(b.segment_id, if (f.hdr.delta_q_present) self.current_q_index else f.hdr.quant.base_q_idx);
        if (b.is_inter) try inter.predictBlock(self);
        try self.residual();
    }

    fn storeModeInfo(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        const info: ModeInfo = .{
            .mv = b.mv,
            .ref_frame = b.ref_frame,
            .size = b.size,
            .y_mode = b.y_mode,
            .uv_mode = b.uv_mode,
            .segment_id = b.segment_id,
            .interp_filter = b.interp_filter,
            .palette_size = b.palette_size,
            .delta_lf = self.delta_lf,
            .is_inter = b.is_inter,
            .skip = b.skip,
            .skip_mode = b.skip_mode,
            .comp_group_idx = b.comp_group_idx,
            .compound_idx = b.compound_idx,
        };
        const rows = @min(b.bh4, f.mi_rows - b.mi_row);
        const cols = @min(b.bw4, f.mi_cols - b.mi_col);
        for (b.mi_row..b.mi_row + rows) |r| {
            const at = r * f.mi_cols + b.mi_col;
            // A block without chroma leaves the UV mode of its neighbours' shared block alone.
            if (b.ref_frame[0] == intra_frame and b.has_chroma) {
                @memset(f.mi[at..][0..cols], info);
            } else for (f.mi[at..][0..cols]) |*m| {
                const uv = m.uv_mode;
                m.* = info;
                m.uv_mode = uv;
            }
            @memset(f.pic.segment_ids[at..][0..cols], b.segment_id);
        }
        for (0..2) |plane| {
            if (b.palette_size[plane] == 0) continue;
            const x = b.mi_col - self.mi_col_start;
            @memset(self.above.palette[plane][x..][0..cols], b.palette_colors[plane]);
            for (0..b.bh4) |i| self.left.palette[plane][(b.mi_row + i) & 31] = b.palette_colors[plane];
        }
    }

    fn resetBlockContext(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        const planes: usize = if (b.has_chroma) 3 else 1;
        for (0..planes) |plane| {
            const sx: u5 = if (plane > 0) f.ss_x else 0;
            const sy: u5 = if (plane > 0) f.ss_y else 0;
            const x0 = (b.mi_col - self.mi_col_start) >> sx;
            const x1 = (b.mi_col - self.mi_col_start + b.bw4) >> sx;
            @memset(self.above.level[plane][x0..x1], 0);
            @memset(self.above.dc[plane][x0..x1], 0);
            const y0 = (b.mi_row & 31) >> sy;
            const y1 = ((b.mi_row & 31) + b.bh4) >> sy;
            @memset(self.left.level[plane][y0..y1], 0);
            @memset(self.left.dc[plane][y0..y1], 0);
        }
    }

    // ---- mode info ---------------------------------------------------------------------------

    pub fn aboveMi(self: *const TileDecoder) *const ModeInfo {
        return self.f.miAt(self.b.mi_row - 1, self.b.mi_col);
    }

    pub fn leftMi(self: *const TileDecoder) *const ModeInfo {
        return self.f.miAt(self.b.mi_row, self.b.mi_col - 1);
    }

    fn intraFrameModeInfo(self: *TileDecoder) Error!void {
        const f = self.f;
        const b = &self.b;
        const pre_skip = f.hdr.seg.seg_id_pre_skip;
        if (pre_skip) try self.intraSegmentId();
        self.readSkip();
        if (!pre_skip) try self.intraSegmentId();
        self.readCdef();
        self.readDeltaQindex();
        self.readDeltaLf();
        self.read_deltas = false;
        b.use_intrabc = f.hdr.allow_intrabc and self.sd.flag(&self.cdf.intrabc);
        if (b.use_intrabc) {
            b.is_inter = true;
            b.y_mode = intra.dc_pred;
            b.uv_mode = intra.dc_pred;
            b.interp_filter = @splat(header.bilinear);
            mvpred.findMvStack(self);
            try self.assignMv();
        } else {
            const above = t.intra_mode_context[if (b.avail_u) self.aboveMi().y_mode else intra.dc_pred];
            const left = t.intra_mode_context[if (b.avail_l) self.leftMi().y_mode else intra.dc_pred];
            b.y_mode = self.sd.symbol(&self.cdf.intra_frame_y_mode[above][left]);
            self.intraModeRest();
        }
    }

    /// The part intra_frame_mode_info( ) and intra_block_mode_info( ) share after the luma mode.
    fn intraModeRest(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        const sd = &self.sd;
        b.angle_delta_y = self.angleInfo(b.y_mode);
        if (b.has_chroma) {
            const cfl_allowed = if (b.lossless)
                t.subsampled_size[b.size][f.ss_x][f.ss_y] == 0
            else
                @max(b.bw4, b.bh4) <= 8;
            b.uv_mode = if (cfl_allowed)
                sd.symbol(&self.cdf.uv_mode_cfl_allowed[b.y_mode])
            else
                sd.symbol(&self.cdf.uv_mode_cfl_not_allowed[b.y_mode]);
            if (b.uv_mode == intra.uv_cfl_pred) self.readCflAlphas();
            b.angle_delta_uv = self.angleInfo(b.uv_mode);
        }
        if (b.size >= block_8x8 and b.bw4 <= 16 and b.bh4 <= 16 and f.hdr.allow_screen_content_tools)
            self.paletteModeInfo();
        if (f.seq.enable_filter_intra and b.y_mode == intra.dc_pred and b.palette_size[0] == 0 and
            @max(b.bw4, b.bh4) <= 8)
        {
            b.use_filter_intra = sd.flag(&self.cdf.filter_intra[b.size]);
            if (b.use_filter_intra) b.filter_intra_mode = sd.symbol(&self.cdf.filter_intra_mode);
        }
    }

    fn angleInfo(self: *TileDecoder, mode: u8) i32 {
        if (self.b.size < block_8x8 or !intra.isDirectional(mode)) return 0;
        return @as(i32, self.sd.symbol(&self.cdf.angle_delta[mode - intra.v_pred])) - 3;
    }

    fn readCflAlphas(self: *TileDecoder) void {
        const signs = self.sd.symbol(&self.cdf.cfl_sign);
        const sign = [2]u8{ (signs + 1) / 3, (signs + 1) % 3 };
        for (&self.b.cfl_alpha, 0..) |*alpha, i| {
            alpha.* = 0;
            if (sign[i] == 0) continue;
            const ctx = (sign[i] - 1) * 3 + sign[1 - i];
            const v = @as(i32, self.sd.symbol(&self.cdf.cfl_alpha[ctx])) + 1;
            alpha.* = if (sign[i] == 1) -v else v;
        }
    }

    fn intraSegmentId(self: *TileDecoder) Error!void {
        if (self.f.hdr.seg.enabled) try self.readSegmentId();
        self.b.lossless = self.f.hdr.lossless[self.b.segment_id];
    }

    fn readSegmentId(self: *TileDecoder) Error!void {
        const f = self.f;
        const b = &self.b;
        const ids = f.pic.segment_ids;
        const at = @as(usize, b.mi_row) * f.mi_cols + b.mi_col;
        const prev_ul: i32 = if (b.avail_u and b.avail_l) ids[at - f.mi_cols - 1] else -1;
        const prev_u: i32 = if (b.avail_u) ids[at - f.mi_cols] else -1;
        const prev_l: i32 = if (b.avail_l) ids[at - 1] else -1;
        const pred: i32 = if (prev_u == -1)
            @max(prev_l, 0)
        else if (prev_l == -1) prev_u else if (prev_ul == prev_u) prev_u else prev_l;
        if (b.skip) {
            b.segment_id = @intCast(pred);
            return;
        }
        const ctx: usize = if (prev_ul < 0)
            0
        else if (prev_ul == prev_u and prev_ul == prev_l)
            2
        else if (prev_ul == prev_u or prev_ul == prev_l or prev_u == prev_l) 1 else 0;
        const diff: i32 = self.sd.symbol(&self.cdf.segment_id[ctx]);
        const last: i32 = f.hdr.seg.last_active_seg_id;
        const v = negDeinterleave(diff, pred, last + 1);
        if (v < 0 or v > last) return error.InvalidBitstream;
        b.segment_id = @intCast(v);
    }

    fn negDeinterleave(diff: i32, ref: i32, max: i32) i32 {
        if (ref == 0) return diff;
        if (ref >= max - 1) return max - diff - 1;
        const near = if (2 * ref < max) 2 * ref else 2 * (max - ref - 1);
        if (diff <= near) return if (diff & 1 != 0) ref + ((diff + 1) >> 1) else ref - (diff >> 1);
        return if (2 * ref < max) diff else max - (diff + 1);
    }

    fn segFeature(self: *const TileDecoder, feature: usize) bool {
        return self.f.hdr.seg.featureActive(self.b.segment_id, feature);
    }

    fn readSkip(self: *TileDecoder) void {
        const b = &self.b;
        if (self.f.hdr.seg.seg_id_pre_skip and self.segFeature(header.seg_lvl_skip)) {
            b.skip = true;
            return;
        }
        var ctx: usize = 0;
        if (b.avail_u) ctx += @intFromBool(self.aboveMi().skip);
        if (b.avail_l) ctx += @intFromBool(self.leftMi().skip);
        b.skip = self.sd.flag(&self.cdf.skip[ctx]);
    }

    fn readSkipMode(self: *TileDecoder) void {
        const b = &self.b;
        if (self.segFeature(header.seg_lvl_skip) or self.segFeature(header.seg_lvl_ref_frame) or
            self.segFeature(header.seg_lvl_globalmv) or !self.f.hdr.skip_mode_present or
            b.bw4 < 2 or b.bh4 < 2) return;
        var ctx: usize = 0;
        if (b.avail_u) ctx += @intFromBool(self.aboveMi().skip_mode);
        if (b.avail_l) ctx += @intFromBool(self.leftMi().skip_mode);
        b.skip_mode = self.sd.flag(&self.cdf.skip_mode[ctx]);
    }

    fn wholeSkippedSuperblock(self: *const TileDecoder) bool {
        const sb: u8 = if (self.f.seq.use_128x128_superblock) block_128x128 else block_64x64;
        return self.b.size == sb and self.b.skip;
    }

    /// The magnitude shared by delta_q_abs and delta_lf_abs, with its sign.
    fn readDelta(self: *TileDecoder, k: *[5]u16) i32 {
        const sd = &self.sd;
        var v: i32 = sd.symbol(k);
        if (v == 3) {
            const n = sd.literal(3) + 1;
            v = @as(i32, @intCast(sd.literal(n))) + (@as(i32, 1) << @intCast(n)) + 1;
        }
        if (v != 0 and sd.boolean() == 1) v = -v;
        return v;
    }

    fn readDeltaQindex(self: *TileDecoder) void {
        if (self.wholeSkippedSuperblock() or !self.read_deltas) return;
        const d = self.readDelta(&self.cdf.delta_q);
        if (d == 0) return;
        const q = @as(i32, self.current_q_index) + (d << self.f.hdr.delta_q_res);
        self.current_q_index = @intCast(std.math.clamp(q, 1, 255));
    }

    fn readDeltaLf(self: *TileDecoder) void {
        const h = self.f.hdr;
        if (self.wholeSkippedSuperblock() or !self.read_deltas or !h.delta_lf_present) return;
        const count: usize = if (!h.delta_lf_multi) 1 else if (self.f.num_planes > 1) 4 else 2;
        for (0..count) |i| {
            const d = self.readDelta(if (h.delta_lf_multi) &self.cdf.delta_lf_multi[i] else &self.cdf.delta_lf);
            const v = @as(i32, self.delta_lf[i]) + (d << h.delta_lf_res);
            self.delta_lf[i] = @intCast(std.math.clamp(v, -63, 63));
        }
    }

    // ---- palette -----------------------------------------------------------------------------

    fn paletteCache(self: *const TileDecoder, plane: usize, cache: *[16]u16) usize {
        const b = &self.b;
        var above: []const u16 = &.{};
        var left: []const u16 = &.{};
        if (b.mi_row % 16 != 0 and b.avail_u)
            above = self.above.palette[plane][b.mi_col - self.mi_col_start][0..self.aboveMi().palette_size[plane]];
        if (b.avail_l) left = self.left.palette[plane][b.mi_row & 31][0..self.leftMi().palette_size[plane]];
        var n: usize = 0;
        while (above.len > 0 or left.len > 0) {
            var v: u16 = undefined;
            if (above.len == 0 or (left.len > 0 and left[0] < above[0])) {
                v = left[0];
                left = left[1..];
            } else {
                v = above[0];
                above = above[1..];
                if (left.len > 0 and left[0] == v) left = left[1..];
            }
            if (n == 0 or v != cache[n - 1]) {
                cache[n] = v;
                n += 1;
            }
        }
        return n;
    }

    /// The luma and U palettes share their coding, apart from the smallest step between colours.
    fn readPaletteColors(self: *TileDecoder, plane: usize, n: usize) void {
        const sd = &self.sd;
        const bd: u5 = self.f.bit_depth;
        const min_step: u32 = if (plane == 0) 1 else 0;
        const colors = self.b.palette_colors[plane][0..n];
        var cache: [16]u16 = undefined;
        const cache_n = self.paletteCache(plane, &cache);
        var idx: usize = 0;
        for (cache[0..cache_n]) |v| {
            if (idx >= n) break;
            if (sd.boolean() == 1) {
                colors[idx] = v;
                idx += 1;
            }
        }
        if (idx < n) {
            colors[idx] = @intCast(sd.literal(bd));
            idx += 1;
        }
        if (idx < n) {
            var nbits = bd - 3 + sd.literal(2);
            while (idx < n) : (idx += 1) {
                const delta = sd.literal(nbits) + min_step;
                const max = (@as(u32, 1) << bd) - 1;
                const v = @min(colors[idx - 1] + delta, max);
                colors[idx] = @intCast(v);
                const range = (max + 1) - v - min_step;
                nbits = @min(nbits, if (range < 2) 0 else std.math.log2_int_ceil(u32, range));
            }
        }
        std.mem.sort(u16, colors, {}, std.sort.asc(u16));
    }

    fn paletteModeInfo(self: *TileDecoder) void {
        const b = &self.b;
        const sd = &self.sd;
        const k = &self.cdf;
        const bsize_ctx = t.mi_width_log2[b.size] + t.mi_height_log2[b.size] - 2;
        if (b.y_mode == intra.dc_pred) {
            var ctx: usize = 0;
            if (b.avail_u and self.aboveMi().palette_size[0] > 0) ctx += 1;
            if (b.avail_l and self.leftMi().palette_size[0] > 0) ctx += 1;
            if (sd.flag(&k.palette_y_mode[bsize_ctx][ctx])) {
                b.palette_size[0] = sd.symbol(&k.palette_y_size[bsize_ctx]) + 2;
                self.readPaletteColors(0, b.palette_size[0]);
            }
        }
        if (b.has_chroma and b.uv_mode == intra.dc_pred) {
            if (sd.flag(&k.palette_uv_mode[@intFromBool(b.palette_size[0] > 0)])) {
                const n = sd.symbol(&k.palette_uv_size[bsize_ctx]) + 2;
                b.palette_size[1] = n;
                self.readPaletteColors(1, n);
                const bd: u5 = self.f.bit_depth;
                const v = b.palette_colors[2][0..n];
                if (sd.boolean() == 1) {
                    const max_val = @as(i32, 1) << bd;
                    const nbits = bd - 4 + sd.literal(2);
                    v[0] = @intCast(sd.literal(bd));
                    for (1..n) |i| {
                        var delta: i32 = @intCast(sd.literal(nbits));
                        if (delta != 0 and sd.boolean() == 1) delta = -delta;
                        var val = @as(i32, v[i - 1]) + delta;
                        if (val < 0) val += max_val;
                        if (val >= max_val) val -= max_val;
                        v[i] = @intCast(std.math.clamp(val, 0, max_val - 1));
                    }
                } else {
                    for (v) |*e| e.* = @intCast(sd.literal(bd));
                }
            }
        }
    }

    fn paletteTokens(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        var bw = b.bw4 * 4;
        var bh = b.bh4 * 4;
        var sw = @min(bw, (f.mi_cols - b.mi_col) * 4);
        var sh = @min(bh, (f.mi_rows - b.mi_row) * 4);
        if (b.palette_size[0] > 0) self.readColorMap(0, bw, bh, sw, sh);
        if (b.palette_size[1] > 0) {
            bw >>= f.ss_x;
            bh >>= f.ss_y;
            sw >>= f.ss_x;
            sh >>= f.ss_y;
            if (bw < 4) {
                bw += 2;
                sw += 2;
            }
            if (bh < 4) {
                bh += 2;
                sh += 2;
            }
            self.readColorMap(1, bw, bh, sw, sh);
        }
    }

    fn readColorMap(self: *TileDecoder, plane: usize, bw: usize, bh: usize, sw: usize, sh: usize) void {
        const n = self.b.palette_size[plane];
        const map = &self.color_map[plane];
        const k = if (plane == 0) &self.cdf.palette_y_color else &self.cdf.palette_uv_color;
        map[0] = @intCast(self.sd.nonSymmetric(n));
        for (1..sh + sw - 1) |i| {
            var j = @min(i, sw - 1) + 1;
            const end = (i + 1) -| sh;
            while (j > end) {
                j -= 1;
                const r = i - j;
                var order: [8]u8 = undefined;
                const ctx = paletteColorContext(map, r, j, n, &order);
                const idx = switch (n) {
                    2 => self.sd.symbol(&k.size2[ctx]),
                    3 => self.sd.symbol(&k.size3[ctx]),
                    4 => self.sd.symbol(&k.size4[ctx]),
                    5 => self.sd.symbol(&k.size5[ctx]),
                    6 => self.sd.symbol(&k.size6[ctx]),
                    7 => self.sd.symbol(&k.size7[ctx]),
                    else => self.sd.symbol(&k.size8[ctx]),
                };
                map[r * 64 + j] = order[idx];
            }
        }
        for (0..sh) |i| @memset(map[i * 64 + sw .. i * 64 + bw], map[i * 64 + sw - 1]);
        for (sh..bh) |i| @memcpy(map[i * 64 ..][0..bw], map[(sh - 1) * 64 ..][0..bw]);
    }

    fn paletteColorContext(map: *const [64 * 64]u8, r: usize, c: usize, n: usize, order: *[8]u8) usize {
        var scores: [8]u8 = @splat(0);
        order.* = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const at = r * 64 + c;
        if (c > 0) scores[map[at - 1]] += 2;
        if (r > 0 and c > 0) scores[map[at - 65]] += 1;
        if (r > 0) scores[map[at - 64]] += 2;
        var hash: usize = 0;
        for (0..3) |i| {
            var max_idx = i;
            for (i + 1..@max(n, i + 1)) |j| if (scores[j] > scores[max_idx]) {
                max_idx = j;
            };
            if (max_idx != i) {
                const s = scores[max_idx];
                const o = order[max_idx];
                var m = max_idx;
                while (m > i) : (m -= 1) {
                    scores[m] = scores[m - 1];
                    order[m] = order[m - 1];
                }
                scores[i] = s;
                order[i] = o;
            }
            hash += @as(usize, scores[i]) * t.palette_color_hash_multipliers[i];
        }
        // Hashes of real neighbourhoods never hit the table's -1 entries.
        return @intCast(@max(t.palette_color_context[hash], 0));
    }

    // ---- transform size ----------------------------------------------------------------------

    fn interTxAt(self: *const TileDecoder, r: u32, c: u32) u8 {
        return self.f.inter_tx[@as(usize, r) * self.f.mi_cols + c];
    }

    fn aboveTxWidth(self: *const TileDecoder, r: u32, c: u32) u32 {
        if (r == self.b.mi_row) {
            if (!self.b.avail_u) return 64;
            const m = self.f.miAt(r - 1, c);
            if (m.skip and m.is_inter) return blockWidth(m.size);
        }
        return t.tx_width[self.interTxAt(r - 1, c)];
    }

    fn leftTxHeight(self: *const TileDecoder, r: u32, c: u32) u32 {
        if (c == self.b.mi_col) {
            if (!self.b.avail_l) return 64;
            const m = self.f.miAt(r, c - 1);
            if (m.skip and m.is_inter) return blockHeight(m.size);
        }
        return t.tx_height[self.interTxAt(r, c - 1)];
    }

    fn fillInterTx(self: *TileDecoder, r: u32, c: u32, h4: u32, w4: u32, tx: u8) void {
        const f = self.f;
        const cols = @min(w4, f.mi_cols - c);
        for (r..@min(r + h4, f.mi_rows)) |y| @memset(f.inter_tx[y * f.mi_cols + c ..][0..cols], tx);
    }

    fn readBlockTxSize(self: *TileDecoder) void {
        const f = self.f;
        const b = &self.b;
        if (f.hdr.tx_mode == .select and b.size > 0 and b.is_inter and !b.skip and !b.lossless) {
            const max_tx = t.max_tx_size_rect[b.size];
            const w4 = t.tx_width[max_tx] / 4;
            const h4 = t.tx_height[max_tx] / 4;
            var r = b.mi_row;
            while (r < b.mi_row + b.bh4) : (r += h4) {
                var c = b.mi_col;
                while (c < b.mi_col + b.bw4) : (c += w4) self.readVarTxSize(r, c, max_tx, 0);
            }
        } else {
            self.readTxSize(!b.skip or !b.is_inter);
            self.fillInterTx(b.mi_row, b.mi_col, b.bh4, b.bw4, b.tx_size);
        }
    }

    fn readVarTxSize(self: *TileDecoder, r: u32, c: u32, tx: u8, depth: u32) void {
        const f = self.f;
        const b = &self.b;
        if (r >= f.mi_rows or c >= f.mi_cols) return;
        const w4 = t.tx_width[tx] / 4;
        const h4 = t.tx_height[tx] / 4;
        if (tx != tx_4x4 and depth < 2) {
            const above: usize = @intFromBool(self.aboveTxWidth(r, c) < t.tx_width[tx]);
            const left: usize = @intFromBool(self.leftTxHeight(r, c) < t.tx_height[tx]);
            const size = @min(64, @max(blockWidth(b.size), blockHeight(b.size)));
            const max_tx: usize = std.math.log2_int(u32, size) - 2;
            const differs: usize = @intFromBool(t.tx_size_sqr_up[tx] != max_tx);
            const ctx = differs * 3 + (4 - max_tx) * 6 + above + left;
            if (self.sd.flag(&self.cdf.txfm_split[ctx])) {
                const sub = t.split_tx_size[tx];
                const step_w = t.tx_width[sub] / 4;
                const step_h = t.tx_height[sub] / 4;
                var i: u32 = 0;
                while (i < h4) : (i += step_h) {
                    var j: u32 = 0;
                    while (j < w4) : (j += step_w) self.readVarTxSize(r + i, c + j, sub, depth + 1);
                }
                return;
            }
        }
        self.fillInterTx(r, c, h4, w4, tx);
        b.tx_size = tx;
    }

    fn readTxSize(self: *TileDecoder, allow_select: bool) void {
        const b = &self.b;
        if (b.lossless) {
            b.tx_size = tx_4x4;
            return;
        }
        const max_tx = t.max_tx_size_rect[b.size];
        b.tx_size = max_tx;
        if (b.size == 0 or !allow_select or self.f.hdr.tx_mode != .select) return;
        var above_w: u32 = 0;
        var left_h: u32 = 0;
        if (b.avail_u) {
            const m = self.aboveMi();
            above_w = if (m.is_inter) blockWidth(m.size) else self.aboveTxWidth(b.mi_row, b.mi_col);
        }
        if (b.avail_l) {
            const m = self.leftMi();
            left_h = if (m.is_inter) blockHeight(m.size) else self.leftTxHeight(b.mi_row, b.mi_col);
        }
        const ctx = @as(usize, @intFromBool(above_w >= t.tx_width[max_tx])) + @intFromBool(left_h >= t.tx_height[max_tx]);
        const depth = switch (t.max_tx_depth[b.size]) {
            4 => self.sd.symbol(&self.cdf.tx_64x64[ctx]),
            3 => self.sd.symbol(&self.cdf.tx_32x32[ctx]),
            2 => self.sd.symbol(&self.cdf.tx_16x16[ctx]),
            else => self.sd.symbol(&self.cdf.tx_8x8[ctx]),
        };
        for (0..depth) |_| b.tx_size = t.split_tx_size[b.tx_size];
    }

    // ---- inter mode info ---------------------------------------------------------------------

    fn interFrameModeInfo(self: *TileDecoder) Error!void {
        const f = self.f;
        const b = &self.b;
        if (b.avail_l) b.left_ref = self.leftMi().ref_frame;
        if (b.avail_u) b.above_ref = self.aboveMi().ref_frame;
        try self.interSegmentId(true);
        self.readSkipMode();
        if (b.skip_mode) b.skip = true else self.readSkip();
        if (!f.hdr.seg.seg_id_pre_skip) try self.interSegmentId(false);
        b.lossless = f.hdr.lossless[b.segment_id];
        self.readCdef();
        self.readDeltaQindex();
        self.readDeltaLf();
        self.read_deltas = false;
        self.readIsInter();
        if (b.is_inter) {
            try self.interBlockModeInfo();
        } else {
            b.y_mode = self.sd.symbol(&self.cdf.y_mode[t.size_group[b.size]]);
            self.intraModeRest();
        }
    }

    fn setSegPred(self: *TileDecoder, v: u8) void {
        const b = &self.b;
        const cols = @min(b.bw4, self.f.mi_cols - b.mi_col);
        @memset(self.above.seg_pred[b.mi_col - self.mi_col_start ..][0..cols], v);
        @memset(self.left.seg_pred[b.mi_row & 31 ..][0..b.bh4], v);
    }

    fn interSegmentId(self: *TileDecoder, pre_skip: bool) Error!void {
        const f = self.f;
        const b = &self.b;
        const seg = &f.hdr.seg;
        if (!seg.enabled) return;
        var predicted: u8 = 7;
        if (f.prev_segment_ids) |ids| {
            for (b.mi_row..@min(b.mi_row + b.bh4, f.mi_rows)) |r|
                for (ids[r * f.mi_cols + b.mi_col ..][0..@min(b.bw4, f.mi_cols - b.mi_col)]) |v| {
                    predicted = @min(predicted, v);
                };
        } else predicted = 0;
        if (!seg.update_map) {
            b.segment_id = predicted;
            return;
        }
        if (pre_skip and !seg.seg_id_pre_skip) {
            b.segment_id = 0;
            return;
        }
        if (!pre_skip and b.skip) {
            self.setSegPred(0);
            return self.readSegmentId();
        }
        if (seg.temporal_update) {
            const ctx = self.left.seg_pred[b.mi_row & 31] + self.above.seg_pred[b.mi_col - self.mi_col_start];
            const hit = self.sd.flag(&self.cdf.segment_id_predicted[ctx]);
            if (hit) b.segment_id = predicted else try self.readSegmentId();
            self.setSegPred(@intFromBool(hit));
        } else try self.readSegmentId();
    }

    fn readIsInter(self: *TileDecoder) void {
        const b = &self.b;
        if (b.skip_mode) {
            b.is_inter = true;
        } else if (self.segFeature(header.seg_lvl_ref_frame)) {
            b.is_inter = self.f.hdr.seg.params.feature_data[b.segment_id][header.seg_lvl_ref_frame] != intra_frame;
        } else if (self.segFeature(header.seg_lvl_globalmv)) {
            b.is_inter = true;
        } else {
            const li = b.leftIntra();
            const ai = b.aboveIntra();
            const ctx: usize = if (b.avail_u and b.avail_l)
                (if (li and ai) 3 else @intFromBool(li or ai))
            else if (b.avail_u) 2 * @as(usize, @intFromBool(ai)) else if (b.avail_l) 2 * @as(usize, @intFromBool(li)) else 0;
            b.is_inter = self.sd.flag(&self.cdf.is_inter[ctx]);
        }
    }

    fn hasNearmv(mode: u8) bool {
        return mode == nearmv or mode == near_nearmv or mode == near_newmv or mode == new_nearmv;
    }

    fn interBlockModeInfo(self: *TileDecoder) Error!void {
        const f = self.f;
        const b = &self.b;
        const sd = &self.sd;
        const k = &self.cdf;
        self.readRefFrames();
        const compound = b.isCompound();
        mvpred.findMvStack(self);
        const m = &self.mvs;
        if (b.skip_mode) {
            b.y_mode = nearest_nearestmv;
        } else if (self.segFeature(header.seg_lvl_skip) or self.segFeature(header.seg_lvl_globalmv)) {
            b.y_mode = globalmv;
        } else if (compound) {
            const ctx = t.compound_mode_ctx_map[m.ref_mv_context >> 1][@min(m.new_mv_context, 4)];
            b.y_mode = nearest_nearestmv + sd.symbol(&k.compound_mode[ctx]);
        } else if (!sd.flag(&k.new_mv[m.new_mv_context])) {
            b.y_mode = newmv;
        } else if (!sd.flag(&k.zero_mv[m.zero_mv_context])) {
            b.y_mode = globalmv;
        } else {
            b.y_mode = if (sd.flag(&k.ref_mv[m.ref_mv_context])) nearmv else nearestmv;
        }
        m.ref_mv_idx = 0;
        const first: usize = if (b.y_mode == newmv or b.y_mode == new_newmv) 0 else if (hasNearmv(b.y_mode)) 1 else 2;
        if (first < 2) {
            m.ref_mv_idx = first;
            for (first..first + 2) |idx| {
                if (m.num_found <= idx + 1) continue;
                if (!sd.flag(&k.drl_mode[m.drl_ctx[idx]])) {
                    m.ref_mv_idx = idx;
                    break;
                }
                m.ref_mv_idx = idx + 1;
            }
        }
        try self.assignMv();
        self.readInterintraMode(compound);
        self.readMotionMode(compound);
        self.readCompoundType(compound);
        if (f.hdr.interpolation_filter == header.switchable) {
            const dirs: usize = if (f.seq.enable_dual_filter) 2 else 1;
            for (0..dirs) |dir| {
                b.interp_filter[dir] = if (self.needsInterpFilter())
                    sd.symbol(&k.interp_filter[self.interpFilterCtx(dir)])
                else
                    header.eighttap;
            }
            if (dirs == 1) b.interp_filter[1] = b.interp_filter[0];
        } else {
            b.interp_filter = @splat(f.hdr.interpolation_filter);
        }
    }

    fn needsInterpFilter(self: *const TileDecoder) bool {
        const b = &self.b;
        const gm = &self.f.hdr.gm_params;
        if (b.skip_mode or b.motion_mode == .local_warp) return false;
        const large = @min(b.bw4, b.bh4) >= 2;
        if (large and b.y_mode == globalmv) return gm[@intCast(b.ref_frame[0])].type == .translation;
        if (large and b.y_mode == global_globalmv)
            return gm[@intCast(b.ref_frame[0])].type == .translation or gm[@intCast(b.ref_frame[1])].type == .translation;
        return true;
    }

    fn interpFilterCtx(self: *const TileDecoder, dir: usize) usize {
        const b = &self.b;
        const base = ((dir & 1) * 2 + @intFromBool(b.ref_frame[1] > intra_frame)) * 4;
        var left: usize = 3;
        var above: usize = 3;
        if (b.avail_l) {
            const m = self.leftMi();
            if (m.ref_frame[0] == b.ref_frame[0] or m.ref_frame[1] == b.ref_frame[0]) left = m.interp_filter[dir];
        }
        if (b.avail_u) {
            const m = self.aboveMi();
            if (m.ref_frame[0] == b.ref_frame[0] or m.ref_frame[1] == b.ref_frame[0]) above = m.interp_filter[dir];
        }
        return base + if (left == above) left else if (left == 3) above else if (above == 3) left else 3;
    }

    // Reference frame contexts.

    fn countRefs(self: *const TileDecoder, comptime which: []const i8) i32 {
        const b = &self.b;
        var n: i32 = 0;
        inline for (which) |r| {
            if (b.avail_u) n += @as(i32, @intFromBool(b.above_ref[0] == r)) + @intFromBool(b.above_ref[1] == r);
            if (b.avail_l) n += @as(i32, @intFromBool(b.left_ref[0] == r)) + @intFromBool(b.left_ref[1] == r);
        }
        return n;
    }

    fn refCtx(self: *const TileDecoder, comptime a: []const i8, comptime c: []const i8) usize {
        const x = self.countRefs(a);
        const y = self.countRefs(c);
        return if (x < y) 0 else if (x == y) 1 else 2;
    }

    fn checkBackward(ref: i8) bool {
        return ref >= header.bwdref_frame and ref <= header.altref_frame;
    }

    fn compModeCtx(self: *const TileDecoder) usize {
        const b = &self.b;
        const as = b.aboveSingle();
        const ls = b.leftSingle();
        const ab = checkBackward(b.above_ref[0]);
        const lb = checkBackward(b.left_ref[0]);
        if (b.avail_u and b.avail_l) {
            if (as and ls) return @intFromBool(ab != lb);
            if (as) return 2 + @as(usize, @intFromBool(ab or b.aboveIntra()));
            if (ls) return 2 + @as(usize, @intFromBool(lb or b.leftIntra()));
            return 4;
        }
        if (b.avail_u) return if (as) @intFromBool(ab) else 3;
        if (b.avail_l) return if (ls) @intFromBool(lb) else 3;
        return 1;
    }

    fn compRefTypeCtx(self: *const TileDecoder) usize {
        const b = &self.b;
        const same = struct {
            fn dir(x: i8, y: i8) bool {
                return (x >= header.bwdref_frame) == (y >= header.bwdref_frame);
            }
        }.dir;
        const above_comp = b.avail_u and !b.aboveIntra() and !b.aboveSingle();
        const left_comp = b.avail_l and !b.leftIntra() and !b.leftSingle();
        const above_uni = above_comp and same(b.above_ref[0], b.above_ref[1]);
        const left_uni = left_comp and same(b.left_ref[0], b.left_ref[1]);
        if (b.avail_u and !b.aboveIntra() and b.avail_l and !b.leftIntra()) {
            const samedir: usize = @intFromBool(same(b.above_ref[0], b.left_ref[0]));
            if (!above_comp and !left_comp) return 1 + 2 * samedir;
            if (!above_comp) return if (!left_uni) 1 else 3 + samedir;
            if (!left_comp) return if (!above_uni) 1 else 3 + samedir;
            if (!above_uni and !left_uni) return 0;
            if (!above_uni or !left_uni) return 2;
            const a = b.above_ref[0] == header.bwdref_frame;
            const l = b.left_ref[0] == header.bwdref_frame;
            return 3 + @as(usize, @intFromBool(a == l));
        }
        if (b.avail_u and b.avail_l) {
            if (above_comp) return 1 + 2 * @as(usize, @intFromBool(above_uni));
            if (left_comp) return 1 + 2 * @as(usize, @intFromBool(left_uni));
            return 2;
        }
        if (above_comp) return 4 * @as(usize, @intFromBool(above_uni));
        if (left_comp) return 4 * @as(usize, @intFromBool(left_uni));
        return 2;
    }

    fn readRefFrames(self: *TileDecoder) void {
        const b = &self.b;
        const h = self.f.hdr;
        const sd = &self.sd;
        const k = &self.cdf;
        if (b.skip_mode) {
            b.ref_frame = .{ @intCast(h.skip_mode_frame[0]), @intCast(h.skip_mode_frame[1]) };
            return;
        }
        b.ref_frame[1] = none;
        if (self.segFeature(header.seg_lvl_ref_frame)) {
            b.ref_frame[0] = @intCast(h.seg.params.feature_data[b.segment_id][header.seg_lvl_ref_frame]);
            return;
        }
        if (self.segFeature(header.seg_lvl_skip) or self.segFeature(header.seg_lvl_globalmv)) {
            b.ref_frame[0] = header.last_frame;
            return;
        }
        // Names: L LAST, L2, L3, G GOLDEN, B BWDREF, A2, A ALTREF.
        const L = header.last_frame;
        const L2 = header.last2_frame;
        const L3 = header.last3_frame;
        const G = header.golden_frame;
        const B = header.bwdref_frame;
        const A2 = header.altref2_frame;
        const A = header.altref_frame;
        const fwd_bwd = self.refCtx(&.{ L, L2, L3, G }, &.{ B, A2, A });
        const l12_l3g = self.refCtx(&.{ L, L2 }, &.{ L3, G });
        const l_l2 = self.refCtx(&.{L}, &.{L2});
        const l3_g = self.refCtx(&.{L3}, &.{G});
        const ba2_a = self.refCtx(&.{ B, A2 }, &.{A});
        const b_a2 = self.refCtx(&.{B}, &.{A2});
        const compound = h.reference_select and @min(b.bw4, b.bh4) >= 2 and sd.flag(&k.comp_mode[self.compModeCtx()]);
        if (compound) {
            if (!sd.flag(&k.comp_ref_type[self.compRefTypeCtx()])) {
                if (sd.flag(&k.uni_comp_ref[fwd_bwd][0])) {
                    b.ref_frame = .{ B, A };
                } else if (sd.flag(&k.uni_comp_ref[self.refCtx(&.{L2}, &.{ L3, G })][1])) {
                    b.ref_frame = .{ L, if (sd.flag(&k.uni_comp_ref[l3_g][2])) G else L3 };
                } else {
                    b.ref_frame = .{ L, L2 };
                }
                return;
            }
            if (!sd.flag(&k.comp_ref[l12_l3g][0])) {
                b.ref_frame[0] = if (sd.flag(&k.comp_ref[l_l2][1])) L2 else L;
            } else {
                b.ref_frame[0] = if (sd.flag(&k.comp_ref[l3_g][2])) G else L3;
            }
            if (!sd.flag(&k.comp_bwd_ref[ba2_a][0])) {
                b.ref_frame[1] = if (sd.flag(&k.comp_bwd_ref[b_a2][1])) A2 else B;
            } else b.ref_frame[1] = A;
            return;
        }
        if (sd.flag(&k.single_ref[fwd_bwd][0])) {
            if (!sd.flag(&k.single_ref[ba2_a][1])) {
                b.ref_frame[0] = if (sd.flag(&k.single_ref[b_a2][5])) A2 else B;
            } else b.ref_frame[0] = A;
        } else if (sd.flag(&k.single_ref[l12_l3g][2])) {
            b.ref_frame[0] = if (sd.flag(&k.single_ref[l3_g][4])) G else L3;
        } else {
            b.ref_frame[0] = if (sd.flag(&k.single_ref[l_l2][3])) L2 else L;
        }
    }

    // Motion vectors.

    /// get_mode( refList ).
    fn componentMode(mode: u8, list: usize) u8 {
        if (mode < nearest_nearestmv) return mode;
        return switch (mode) {
            nearest_nearestmv => nearestmv,
            near_nearmv => nearmv,
            nearest_newmv => if (list == 0) nearestmv else newmv,
            new_nearestmv => if (list == 0) newmv else nearestmv,
            near_newmv => if (list == 0) nearmv else newmv,
            new_nearmv => if (list == 0) newmv else nearmv,
            global_globalmv => globalmv,
            else => newmv,
        };
    }

    fn assignMv(self: *TileDecoder) Error!void {
        const b = &self.b;
        const m = &self.mvs;
        const lists: usize = if (b.isCompound()) 2 else 1;
        for (0..lists) |i| {
            const mode = if (b.use_intrabc) newmv else componentMode(b.y_mode, i);
            var pred: Mv = undefined;
            if (b.use_intrabc) {
                pred = m.stack[0][0];
                if (pred.eql(.{})) pred = m.stack[1][0];
                if (pred.eql(.{})) {
                    const sb4: i32 = if (self.f.seq.use_128x128_superblock) 32 else 16;
                    if (@as(i32, @intCast(b.mi_row)) - sb4 < self.mi_row_start) {
                        pred.col = @intCast(-(sb4 * 4 + 256) * 8);
                    } else {
                        pred.row = @intCast(-(sb4 * 4 * 8));
                    }
                }
            } else if (mode == globalmv) {
                pred = m.global[i];
            } else {
                const pos = if (mode == nearestmv or (mode == newmv and m.num_found <= 1)) 0 else m.ref_mv_idx;
                pred = m.stack[pos][i];
            }
            var row: i32 = pred.row;
            var col: i32 = pred.col;
            if (mode == newmv) {
                const k = &self.cdf.mv[@intFromBool(b.use_intrabc)];
                const joint = self.sd.symbol(&k.joint);
                if (joint >= 2) row += self.readMvComponent(k, 0);
                if (joint & 1 != 0) col += self.readMvComponent(k, 1);
            }
            if (@abs(row) >= 1 << 14 or @abs(col) >= 1 << 14) return error.InvalidBitstream;
            b.mv[i] = .{ .row = @intCast(row), .col = @intCast(col) };
        }
        if (b.use_intrabc and !self.intrabcValid()) return error.InvalidBitstream;
    }

    fn readMvComponent(self: *TileDecoder, k: *cdf.MvCdfs, comp: usize) i32 {
        const sd = &self.sd;
        const h = self.f.hdr;
        const sign = sd.flag(&k.sign[comp]);
        const class = sd.symbol(&k.class[comp]);
        var mag: i32 = undefined;
        if (class == 0) {
            const int = sd.symbol(&k.class0_bit[comp]);
            const fr: i32 = if (h.force_integer_mv) 3 else sd.symbol(&k.class0_fr[comp][int]);
            const hp: i32 = if (h.allow_high_precision_mv) sd.symbol(&k.class0_hp[comp]) else 1;
            mag = ((@as(i32, int) << 3) | (fr << 1) | hp) + 1;
        } else {
            var d: i32 = 0;
            for (0..class) |i| d |= @as(i32, sd.symbol(&k.bits[comp][i])) << @intCast(i);
            const fr: i32 = if (h.force_integer_mv) 3 else sd.symbol(&k.fr[comp]);
            const hp: i32 = if (h.allow_high_precision_mv) sd.symbol(&k.hp[comp]) else 1;
            mag = (@as(i32, 2) << @intCast(class + 2)) + ((d << 3) | (fr << 1) | hp) + 1;
        }
        return if (sign) -mag else mag;
    }

    /// The intra block copy part of is_mv_valid( ): the source must be decoded and far enough away.
    fn intrabcValid(self: *const TileDecoder) bool {
        const f = self.f;
        const b = &self.b;
        const mv = b.mv[0];
        if (mv.row & 7 != 0 or mv.col & 7 != 0) return false;
        const bw: i32 = @intCast(b.bw4 * 4);
        const bh: i32 = @intCast(b.bh4 * 4);
        const row: i32 = @intCast(b.mi_row * 4);
        const col: i32 = @intCast(b.mi_col * 4);
        var top = row + (mv.row >> 3);
        var left = col + (mv.col >> 3);
        const bottom = top + bh;
        const right = left + bw;
        if (b.has_chroma) {
            if (bw < 8 and f.ss_x == 1) left -= 4;
            if (bh < 8 and f.ss_y == 1) top -= 4;
        }
        if (top < self.mi_row_start * 4 or left < self.mi_col_start * 4 or
            bottom > self.mi_row_end * 4 or right > self.mi_col_end * 4) return false;
        const sb_log2: u5 = if (f.seq.use_128x128_superblock) 7 else 6;
        const active_sb_row = row >> sb_log2;
        const active_col = col >> 6;
        const src_sb_row = (bottom - 1) >> sb_log2;
        const src_col = (right - 1) >> 6;
        const per_row: i32 = @intCast(((self.mi_col_end - self.mi_col_start - 1) >> 4) + 1);
        if (src_sb_row * per_row + src_col >= active_sb_row * per_row + active_col - 4) return false;
        const gradient: i32 = if (f.seq.use_128x128_superblock) 6 else 5;
        const wf = gradient * (active_sb_row - src_sb_row);
        return !(src_sb_row > active_sb_row or src_col >= active_col - 4 + wf);
    }

    // Compound and motion modes.

    fn readInterintraMode(self: *TileDecoder, compound: bool) void {
        const b = &self.b;
        const sd = &self.sd;
        const k = &self.cdf;
        if (b.skip_mode or !self.f.seq.enable_interintra_compound or compound or
            b.size < block_8x8 or b.size > block_32x32) return;
        const ctx = t.size_group[b.size] - 1;
        b.interintra = sd.flag(&k.inter_intra[ctx]);
        if (!b.interintra) return;
        b.interintra_mode = sd.symbol(&k.inter_intra_mode[ctx]);
        b.ref_frame[1] = intra_frame;
        b.wedge_interintra = sd.flag(&k.wedge_inter_intra[b.size]);
        if (b.wedge_interintra) b.wedge_index = sd.symbol(&k.wedge_index[b.size]);
    }

    fn readMotionMode(self: *TileDecoder, compound: bool) void {
        const f = self.f;
        const b = &self.b;
        const h = f.hdr;
        if (b.skip_mode or !h.is_motion_mode_switchable or @min(b.bw4, b.bh4) < 2) return;
        const gm_type = h.gm_params[@intCast(b.ref_frame[0])].type;
        if (!h.force_integer_mv and (b.y_mode == globalmv or b.y_mode == global_globalmv) and
            (gm_type == .rotzoom or gm_type == .affine)) return;
        if (compound or b.ref_frame[1] == intra_frame or !mvpred.hasOverlappableCandidates(self)) return;
        mvpred.findWarpSamples(self);
        if (h.force_integer_mv or b.num_samples == 0 or !h.allow_warped_motion or inter.isScaled(f, b.ref_frame[0])) {
            b.motion_mode = if (self.sd.flag(&self.cdf.use_obmc[b.size])) .obmc else .simple;
        } else {
            b.motion_mode = @fromBackingInt(@intCast(self.sd.symbol(&self.cdf.motion_mode[b.size])));
        }
    }

    fn readCompoundType(self: *TileDecoder, compound: bool) void {
        const f = self.f;
        const b = &self.b;
        const sd = &self.sd;
        const k = &self.cdf;
        b.comp_group_idx = 0;
        b.compound_idx = 1;
        b.compound_type = .average;
        if (b.skip_mode) return;
        if (!compound) {
            if (b.interintra) b.compound_type = if (b.wedge_interintra) .wedge else .intra;
            return;
        }
        if (f.seq.enable_masked_compound) {
            var ctx: usize = 0;
            if (b.avail_u) {
                if (!b.aboveSingle()) ctx += self.aboveMi().comp_group_idx else if (b.above_ref[0] == header.altref_frame) ctx += 3;
            }
            if (b.avail_l) {
                if (!b.leftSingle()) ctx += self.leftMi().comp_group_idx else if (b.left_ref[0] == header.altref_frame) ctx += 3;
            }
            b.comp_group_idx = sd.symbol(&k.comp_group_idx[@min(5, ctx)]);
        }
        if (b.comp_group_idx == 0) {
            if (f.seq.enable_jnt_comp) {
                const h = f.hdr;
                const fwd = @abs(f.seq.relativeDist(h.order_hints[@intCast(b.ref_frame[0])], h.order_hint));
                const bck = @abs(f.seq.relativeDist(h.order_hints[@intCast(b.ref_frame[1])], h.order_hint));
                var ctx: usize = if (fwd == bck) 3 else 0;
                if (b.avail_u) {
                    if (!b.aboveSingle()) ctx += self.aboveMi().compound_idx else if (b.above_ref[0] == header.altref_frame) ctx += 1;
                }
                if (b.avail_l) {
                    if (!b.leftSingle()) ctx += self.leftMi().compound_idx else if (b.left_ref[0] == header.altref_frame) ctx += 1;
                }
                b.compound_idx = sd.symbol(&k.compound_idx[ctx]);
                if (b.compound_idx == 0) b.compound_type = .distance;
            }
        } else if (t.wedge_bits[b.size] == 0) {
            b.compound_type = .diffwtd;
        } else {
            b.compound_type = @fromBackingInt(@intCast(sd.symbol(&k.compound_type[b.size])));
        }
        if (b.compound_type == .wedge) {
            b.wedge_index = sd.symbol(&k.wedge_index[b.size]);
            b.wedge_sign = sd.boolean();
        } else if (b.compound_type == .diffwtd) {
            b.mask_type = sd.boolean();
        }
    }

    // ---- residual ----------------------------------------------------------------------------

    fn uvTxSize(self: *const TileDecoder) u8 {
        const uv = t.max_tx_size_rect[t.subsampled_size[self.b.size][self.f.ss_x][self.f.ss_y]];
        const w = t.tx_width[uv];
        const h = t.tx_height[uv];
        if (w != 64 and h != 64) return uv;
        if (w == 16) return 9; // TX_16X32
        if (h == 16) return 10; // TX_32X16
        return tx_32x32;
    }

    fn residual(self: *TileDecoder) Error!void {
        const f = self.f;
        const b = &self.b;
        const w_chunks = @max(1, b.bw4 >> 4);
        const h_chunks = @max(1, b.bh4 >> 4);
        const chunk_size = if (w_chunks > 1 or h_chunks > 1) block_64x64 else b.size;
        const planes: usize = if (b.has_chroma) 3 else 1;
        for (0..h_chunks) |cy| for (0..w_chunks) |cx| for (0..planes) |plane| {
            const sx: u1 = if (plane > 0) f.ss_x else 0;
            const sy: u1 = if (plane > 0) f.ss_y else 0;
            const tx = if (b.lossless) tx_4x4 else if (plane == 0) b.tx_size else self.uvTxSize();
            const plane_size = t.subsampled_size[chunk_size][sx][sy];
            const num_w = t.num_4x4_blocks_wide[plane_size];
            const num_h = t.num_4x4_blocks_high[plane_size];
            if (b.is_inter and !b.lossless and plane == 0) {
                try self.transformTree((b.mi_col + cx * 16) * 4, (b.mi_row + cy * 16) * 4, @as(usize, num_w) * 4, @as(usize, num_h) * 4);
                continue;
            }
            const step_x = t.tx_width[tx] >> 2;
            const step_y = t.tx_height[tx] >> 2;
            var y: usize = 0;
            while (y < num_h) : (y += step_y) {
                var x: usize = 0;
                while (x < num_w) : (x += step_x) {
                    try self.transformBlock(plane, (b.mi_col >> sx) * 4, (b.mi_row >> sy) * 4, tx, x + ((cx * 16) >> sx), y + ((cy * 16) >> sy));
                }
            }
        };
    }

    fn transformTree(self: *TileDecoder, x: usize, y: usize, w: usize, h: usize) Error!void {
        const f = self.f;
        if (x >= f.mi_cols * 4 or y >= f.mi_rows * 4) return;
        const tx = self.interTxAt(@intCast(y >> 2), @intCast(x >> 2));
        if (w <= t.tx_width[tx] and h <= t.tx_height[tx]) {
            return self.transformBlock(0, x, y, findTxSize(@intCast(w), @intCast(h)), 0, 0);
        }
        const hw = if (w >= h) w / 2 else w;
        const hh = if (h >= w) h / 2 else h;
        var j: usize = 0;
        while (j < h) : (j += hh) {
            var i: usize = 0;
            while (i < w) : (i += hw) try self.transformTree(x + i, y + j, hw, hh);
        }
    }

    fn transformBlock(self: *TileDecoder, plane: usize, base_x: usize, base_y: usize, tx: u8, x: usize, y: usize) Error!void {
        const f = self.f;
        const b = &self.b;
        const start_x = base_x + 4 * x;
        const start_y = base_y + 4 * y;
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const row = (start_y << sy) >> 2;
        const col = (start_x << sx) >> 2;
        const sb_mask: usize = if (f.seq.use_128x128_superblock) 31 else 15;
        const sub_row = (row & sb_mask) >> sy;
        const sub_col = (col & sb_mask) >> sx;
        const step_x: usize = t.tx_width[tx] >> 2;
        const step_y: usize = t.tx_height[tx] >> 2;
        const max_x = (@as(usize, f.mi_cols) * 4) >> sx;
        const max_y = (@as(usize, f.mi_rows) * 4) >> sy;
        if (start_x >= max_x or start_y >= max_y) return;
        const p = &f.planes[plane];
        const pos = start_y * p.stride + start_x;
        const decoded = &self.block_decoded[plane];
        if (!b.is_inter) {
            if (b.palette_size[@intFromBool(plane > 0)] > 0) {
                const map = self.color_map[@intFromBool(plane > 0)][y * 4 * 64 + x * 4 ..];
                intra.palette(p.data[pos..], p.stride, step_x * 4, step_y * 4, map, &b.palette_colors[plane]);
            } else {
                const is_cfl = plane > 0 and b.uv_mode == intra.uv_cfl_pred;
                const mode = if (plane == 0) b.y_mode else if (is_cfl) intra.dc_pred else b.uv_mode;
                const log2w: u3 = @intCast(t.tx_width_log2[tx]);
                const log2h: u3 = @intCast(t.tx_height_log2[tx]);
                self.predictIntra(plane, start_x, start_y, .{
                    .left = (if (plane == 0) b.avail_l else b.avail_l_chroma) or x > 0,
                    .above = (if (plane == 0) b.avail_u else b.avail_u_chroma) or y > 0,
                    .above_right = decoded[sub_row * 34 + sub_col + step_x + 1],
                    .below_left = decoded[(sub_row + step_y + 1) * 34 + sub_col],
                }, mode, log2w, log2h);
                if (is_cfl) intra.chromaFromLuma(p.data, p.stride, f.planes[0].data, f.planes[0].stride, .{
                    .x = start_x,
                    .y = start_y,
                    .log2w = log2w,
                    .log2h = log2h,
                    .ss_x = f.ss_x,
                    .ss_y = f.ss_y,
                    .max_luma_w = b.max_luma_w,
                    .max_luma_h = b.max_luma_h,
                    .alpha = b.cfl_alpha[plane - 1],
                    .bit_depth = f.bit_depth,
                });
            }
            if (plane == 0) {
                b.max_luma_w = start_x + step_x * 4;
                b.max_luma_h = start_y + step_y * 4;
            }
        }
        if (!b.skip) try self.coeffs(plane, start_x, start_y, tx);
        const lf = f.lf_tx[@intFromBool(plane > 0)];
        if (plane < 2) {
            const cols = @min(step_x, (max_x - start_x + 3) >> 2);
            for (0..@min(step_y, (max_y - start_y + 3) >> 2)) |i|
                @memset(lf[((row >> sy) + i) * f.mi_cols + (col >> sx) ..][0..cols], tx);
        }
        for (0..step_y) |i| @memset(decoded[(sub_row + i + 1) * 34 + sub_col + 1 ..][0..step_x], true);
    }

    pub const Available = struct { left: bool, above: bool, above_right: bool, below_left: bool };

    pub fn predictIntra(self: *TileDecoder, plane: usize, x: usize, y: usize, have: Available, mode: u8, log2w: u3, log2h: u3) void {
        const f = self.f;
        const b = &self.b;
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const p = &f.planes[plane];
        const directional = intra.isDirectional(mode);
        intra.predict(p.data, p.stride, .{
            .x = x,
            .y = y,
            .max_x = ((@as(usize, f.mi_cols) * 4) >> sx) - 1,
            .max_y = ((@as(usize, f.mi_rows) * 4) >> sy) - 1,
            .log2w = log2w,
            .log2h = log2h,
            .have_left = have.left,
            .have_above = have.above,
            .have_above_right = have.above_right,
            .have_below_left = have.below_left,
            .mode = mode,
            .filter_mode = if (plane == 0 and b.use_filter_intra) b.filter_intra_mode else null,
            .angle_delta = if (plane == 0) b.angle_delta_y else b.angle_delta_uv,
            .enable_edge_filter = f.seq.enable_intra_edge_filter,
            .smooth_neighbour = directional and f.seq.enable_intra_edge_filter and self.smoothNeighbour(plane),
            .bit_depth = f.bit_depth,
        });
    }

    /// get_filter_type( plane ).
    fn smoothNeighbour(self: *const TileDecoder, plane: usize) bool {
        const f = self.f;
        const b = &self.b;
        const chroma = plane > 0;
        if (if (chroma) b.avail_u_chroma else b.avail_u) {
            var r = b.mi_row - 1;
            var c = b.mi_col;
            if (chroma) {
                if (f.ss_x == 1 and c & 1 == 0) c += 1;
                if (f.ss_y == 1 and b.mi_row & 1 == 1) r -= 1;
            }
            if (isSmooth(f.miAt(r, c), chroma)) return true;
        }
        if (if (chroma) b.avail_l_chroma else b.avail_l) {
            var r = b.mi_row;
            var c = b.mi_col - 1;
            if (chroma) {
                if (f.ss_x == 1 and b.mi_col & 1 == 1) c -= 1;
                if (f.ss_y == 1 and r & 1 == 0) r += 1;
            }
            if (isSmooth(f.miAt(r, c), chroma)) return true;
        }
        return false;
    }

    fn isSmooth(m: *const ModeInfo, chroma: bool) bool {
        if (!chroma) return intra.isSmooth(m.y_mode);
        return m.ref_frame[0] <= intra_frame and intra.isSmooth(m.uv_mode);
    }

    // ---- coefficients ------------------------------------------------------------------------

    fn txSet(self: *const TileDecoder, tx: u8) u8 {
        const sqr = t.tx_size_sqr[tx];
        const up = t.tx_size_sqr_up[tx];
        if (up > tx_32x32) return 0;
        const reduced = self.f.hdr.reduced_tx_set;
        if (self.b.is_inter) {
            if (reduced or up == tx_32x32) return 3;
            return if (sqr == tx_16x16) 2 else 1;
        }
        if (up == tx_32x32) return 0;
        return if (reduced or sqr == tx_16x16) 2 else 1;
    }

    fn setTxTypes(self: *TileDecoder, x4: usize, y4: usize, tx: u8, tx_type: u8) void {
        for (0..t.tx_height[tx] >> 2) |i|
            @memset(self.tx_types[((y4 + i) & 31) * 32 + (x4 & 31) ..][0 .. t.tx_width[tx] >> 2], tx_type);
    }

    fn readTxType(self: *TileDecoder, tx: u8) u8 {
        const f = self.f;
        const b = &self.b;
        const k = &self.cdf;
        const set = self.txSet(tx);
        if (set == 0 or f.hdr.segmentQindex(b.segment_id) == 0) return transform.dct_dct;
        const sqr = t.tx_size_sqr[tx];
        if (b.is_inter) return switch (set) {
            1 => t.tx_type_inter_inv_set1[self.sd.symbol(&k.inter_tx_type_set1[sqr])],
            2 => t.tx_type_inter_inv_set2[self.sd.symbol(&k.inter_tx_type_set2)],
            else => t.tx_type_inter_inv_set3[self.sd.symbol(&k.inter_tx_type_set3[sqr])],
        };
        const dir = if (b.use_filter_intra) t.filter_intra_mode_to_intra_dir[b.filter_intra_mode] else b.y_mode;
        if (set == 1) return t.tx_type_intra_inv_set1[self.sd.symbol(&k.intra_tx_type_set1[sqr][dir])];
        return t.tx_type_intra_inv_set2[self.sd.symbol(&k.intra_tx_type_set2[sqr][dir])];
    }

    /// compute_tx_type( ) for a chroma block, or a luma block whose type is known.
    fn planeTxType(self: *const TileDecoder, plane: usize, tx: u8, x4: usize, y4: usize) u8 {
        const f = self.f;
        const b = &self.b;
        if (b.lossless or t.tx_size_sqr_up[tx] > tx_32x32) return transform.dct_dct;
        if (plane == 0) return self.tx_types[(y4 & 31) * 32 + (x4 & 31)];
        const set = self.txSet(tx);
        if (b.is_inter) {
            const x = @max(b.mi_col, x4 << f.ss_x);
            const y = @max(b.mi_row, y4 << f.ss_y);
            const ty = self.tx_types[(y & 31) * 32 + (x & 31)];
            return if (t.tx_type_in_set_inter[set][ty] == 1) ty else transform.dct_dct;
        }
        const ty = t.mode_to_txfm[b.uv_mode];
        return if (t.tx_type_in_set_intra[set][ty] == 1) ty else transform.dct_dct;
    }

    fn allZeroCtx(self: *const TileDecoder, plane: usize, tx: u8, above: []const u8, left: []const u8, above_dc: []const u8, left_dc: []const u8) usize {
        const f = self.f;
        const w = t.tx_width[tx];
        const h = t.tx_height[tx];
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const size = t.subsampled_size[self.b.size][sx][sy];
        const bw = blockWidth(size);
        const bh = blockHeight(size);
        if (plane == 0) {
            if (bw == w and bh == h) return 0;
            const top = std.mem.max(u8, above);
            const lft = std.mem.max(u8, left);
            const hi = @max(top, lft);
            const lo = @min(top, lft);
            if (hi == 0) return 1;
            if (lo == 0) return 2 + @as(usize, @intFromBool(hi > 3));
            if (hi <= 3) return 4;
            return if (lo <= 3) 5 else 6;
        }
        var a: u8 = 0;
        var l: u8 = 0;
        for (above, above_dc) |x, y| a |= x | y;
        for (left, left_dc) |x, y| l |= x | y;
        const ctx = @as(usize, @intFromBool(a != 0)) + @intFromBool(l != 0) + 7;
        return if (bw * bh > @as(u32, w) * h) ctx + 3 else ctx;
    }

    /// coeffs( ) and, when anything is coded, reconstruct( ).
    fn coeffs(self: *TileDecoder, plane: usize, start_x: usize, start_y: usize, tx: u8) Error!void {
        const f = self.f;
        const b = &self.b;
        const sd = &self.sd;
        const k = &self.cdf.coef;
        const x4 = start_x >> 2;
        const y4 = start_y >> 2;
        const w4: usize = t.tx_width[tx] >> 2;
        const h4: usize = t.tx_height[tx] >> 2;
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const ptype: usize = @intFromBool(plane > 0);
        const sz_ctx = (t.tx_size_sqr[tx] + t.tx_size_sqr_up[tx] + 1) >> 1;
        // Entries outside the picture count for nothing; they are neither read nor written.
        const ax = x4 - (self.mi_col_start >> sx);
        const ly = y4 & (@as(usize, 31) >> sy);
        const vis_w = @min(w4, (f.mi_cols >> sx) - x4);
        const vis_h = @min(h4, (f.mi_rows >> sy) - y4);
        const above = self.above.level[plane][ax..][0..vis_w];
        const above_dc = self.above.dc[plane][ax..][0..vis_w];
        const left = self.left.level[plane][ly..][0..vis_h];
        const left_dc = self.left.dc[plane][ly..][0..vis_h];

        const zero_ctx = self.allZeroCtx(plane, tx, above, left, above_dc, left_dc);
        if (sd.flag(&k.txb_skip[sz_ctx][zero_ctx])) {
            if (plane == 0) self.setTxTypes(x4, y4, tx, transform.dct_dct);
            @memset(above, 0);
            @memset(above_dc, 0);
            @memset(left, 0);
            @memset(left_dc, 0);
            return;
        }
        if (plane == 0) self.setTxTypes(x4, y4, tx, self.readTxType(tx));
        const tx_type = self.planeTxType(plane, tx, x4, y4);
        const class = txClass(tx_type);
        const scan = if (t.tx_size_sqr_up[tx] == tx_64x64) default_scans[tx] else switch (class) {
            .two_d => default_scans[tx],
            .vert => mrowScan(tx),
            .horiz => mcolScan(tx),
        };

        // End of block.
        const cls: usize = @intFromBool(class != .two_d);
        const eob_pt: u32 = 1 + @as(u32, switch (@as(u32, @min(t.tx_width_log2[tx], 5)) + @min(t.tx_height_log2[tx], 5) - 4) {
            0 => sd.symbol(&k.eob_pt_16[ptype][cls]),
            1 => sd.symbol(&k.eob_pt_32[ptype][cls]),
            2 => sd.symbol(&k.eob_pt_64[ptype][cls]),
            3 => sd.symbol(&k.eob_pt_128[ptype][cls]),
            4 => sd.symbol(&k.eob_pt_256[ptype][cls]),
            5 => sd.symbol(&k.eob_pt_512[ptype]),
            else => sd.symbol(&k.eob_pt_1024[ptype]),
        });
        var eob: u32 = if (eob_pt < 2) eob_pt else (@as(u32, 1) << @intCast(eob_pt - 2)) + 1;
        if (eob_pt >= 3) {
            const shift: u5 = @intCast(eob_pt - 3);
            if (sd.flag(&k.eob_extra[sz_ctx][ptype][eob_pt - 3])) eob += @as(u32, 1) << shift;
            eob += sd.literal(shift);
        }

        // Levels, last coefficient first.
        const adj = t.adjusted_tx_size[tx];
        const bwl: u4 = @intCast(t.tx_width_log2[adj]);
        const width = @as(usize, 1) << bwl;
        const height: usize = t.tx_height[adj];
        const levels = &self.levels;
        const base_off = &base_offsets[@backingInt(class)];
        const br_off = &br_offsets[@backingInt(class)];
        const br_sz = @min(sz_ctx, 3);
        const base_cdf = &k.coeff_base[sz_ctx][ptype];
        const br_cdf = &k.coeff_br[br_sz][ptype];
        const ctx_off = &t.coeff_base_ctx_offset[tx];
        var max_row: usize = 0;
        var c: usize = eob;
        while (c > 0) {
            c -= 1;
            const pos: usize = scan[c];
            const row = pos >> bwl;
            const col = pos & (width - 1);
            const at = row * level_stride + col;
            var level: u8 = undefined;
            if (c == eob - 1) {
                const ctx: usize = if (c == 0) 0 else if (c <= (height << bwl) / 8) 1 else if (c <= (height << bwl) / 4) 2 else 3;
                level = 1 + sd.symbol(&k.coeff_base_eob[sz_ctx][ptype][ctx]);
            } else {
                var mag: usize = 0;
                for (base_off) |o| mag += @min(levels[at + o], 3);
                var ctx: usize = @min((mag + 1) >> 1, 4);
                switch (class) {
                    .two_d => ctx = if (pos == 0) 0 else ctx + ctx_off[@min(row, 4)][@min(col, 4)],
                    .vert => ctx += t.coeff_base_pos_ctx_offset[@min(row, 2)],
                    .horiz => ctx += t.coeff_base_pos_ctx_offset[@min(col, 2)],
                }
                level = sd.symbol(&base_cdf[ctx]);
            }
            if (level > 2) {
                var mag: usize = 0;
                for (br_off) |o| mag += levels[at + o];
                mag = @min((mag + 1) >> 1, 6);
                const near = switch (class) {
                    .two_d => row < 2 and col < 2,
                    .horiz => col == 0,
                    .vert => row == 0,
                };
                const ctx = if (pos == 0) mag else if (near) mag + 7 else mag + 14;
                for (0..4) |_| {
                    const br = sd.symbol(&br_cdf[ctx]);
                    level += br;
                    if (br < 3) break;
                }
            }
            levels[at] = level;
            if (level != 0) max_row = @max(max_row, row);
        }

        // Signs, Golomb remainders and dequantisation, in scan order.
        const q = &f.hdr.quant;
        const dc_delta = ([3]i32{ q.delta_q_y_dc, q.delta_q_u_dc, q.delta_q_v_dc })[plane];
        const ac_delta = ([3]i32{ 0, q.delta_q_u_ac, q.delta_q_v_ac })[plane];
        const bdi = (f.bit_depth - 8) >> 1;
        const dc_q: u32 = t.dc_qlookup[bdi][@intCast(std.math.clamp(@as(i32, b.qindex) + dc_delta, 0, 255))];
        const ac_q: u32 = t.ac_qlookup[bdi][@intCast(std.math.clamp(@as(i32, b.qindex) + ac_delta, 0, 255))];
        const qm_level = if (b.lossless) 15 else q.qm[plane];
        const qm: ?[]const u8 = if (q.using_qmatrix and tx_type < transform.idtx and qm_level < 15)
            t.quantizer_matrix[qm_level][ptype][t.qm_offset[tx]..]
        else
            null;
        const dq_shift: u5 = switch (tx) {
            3, 9, 10, 17, 18 => 1,
            4, 11, 12 => 2,
            else => 0,
        };
        const dq_max = (@as(i32, 1) << (7 + @as(u5, f.bit_depth))) - 1;
        const dq = &self.dequant;
        var cul_level: u32 = 0;
        var dc_category: u8 = 0;
        for (scan[0..eob], 0..) |pos, i| {
            const at = @as(usize, pos >> bwl) * level_stride + (pos & (width - 1));
            var level: u32 = levels[at];
            if (level == 0) continue;
            const negative = if (i == 0) sd.flag(&k.dc_sign[ptype][dcSignCtx(above_dc, left_dc)]) else sd.boolean() == 1;
            // From the value before it is cut to 20 bits, which can leave zero.
            if (pos == 0) dc_category = if (negative) 1 else 2;
            if (level > 14) {
                var length: u32 = 1;
                while (sd.boolean() == 0) {
                    length += 1;
                    if (length > 20) return error.InvalidBitstream;
                }
                var x: u32 = 1;
                for (1..length) |_| x = x << 1 | sd.boolean();
                level = (x + 14) & 0xfffff;
            }
            cul_level += level;
            var qv = if (pos == 0) dc_q else ac_q;
            if (qm) |m| qv = (qv * m[pos] + 16) >> 5;
            const mag: i32 = @intCast(((@as(u64, level) * qv) & 0xffffff) >> dq_shift);
            dq[pos] = if (negative) -@min(mag, dq_max + 1) else @min(mag, dq_max);
        }
        @memset(above, @intCast(@min(63, cul_level)));
        @memset(left, @intCast(@min(63, cul_level)));
        @memset(above_dc, dc_category);
        @memset(left_dc, dc_category);

        const rows = max_row + 1;
        const p = &f.planes[plane];
        transform.reconstruct(transform.default_lanes, p.data[start_y * p.stride + start_x ..], p.stride, dq, .{
            .tx_size = tx,
            .tx_type = tx_type,
            .log2w = @intCast(t.tx_width_log2[tx]),
            .log2h = @intCast(t.tx_height_log2[tx]),
            .lossless = b.lossless,
            .bit_depth = f.bit_depth,
            .coef_rows = rows,
        });
        @memset(dq[0 .. rows << bwl], 0);
        for (0..rows) |r| @memset(levels[r * level_stride ..][0..width], 0);
    }

    fn dcSignCtx(above: []const u8, left: []const u8) usize {
        var sum: i32 = 0;
        for ([_][]const u8{ above, left }) |s| for (s) |v| {
            if (v == 1) sum -= 1 else if (v == 2) sum += 1;
        };
        return if (sum < 0) 1 else if (sum > 0) 2 else 0;
    }
};
