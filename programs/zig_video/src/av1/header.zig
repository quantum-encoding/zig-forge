//! Sequence header and frame header parsing (AV1 spec sections 5.5 and 5.9), with the reference
//! frame state those headers read and update. Field names follow the specification's.
//!
//! The parser enforces every conformance requirement a later stage relies on for memory safety;
//! a header that breaks one is `error.InvalidBitstream`.

const std = @import("std");
const bits = @import("bits.zig");
const BitReader = bits.BitReader;

pub const Error = bits.Error || error{Unsupported};

pub const num_ref_frames = 8;
pub const refs_per_frame = 7;
pub const total_refs_per_frame = 8;
pub const max_segments = 8;
pub const seg_lvl_max = 8;
pub const max_tile_cols = 64;
pub const max_tile_rows = 64;
pub const primary_ref_none = 7;
pub const warpedmodel_prec_bits = 16;

pub const intra_frame = 0;
pub const last_frame = 1;
pub const last2_frame = 2;
pub const last3_frame = 3;
pub const golden_frame = 4;
pub const bwdref_frame = 5;
pub const altref2_frame = 6;
pub const altref_frame = 7;

pub const seg_lvl_alt_q = 0;
pub const seg_lvl_alt_lf_y_v = 1;
pub const seg_lvl_ref_frame = 5;
pub const seg_lvl_skip = 6;
pub const seg_lvl_globalmv = 7;

pub const FrameType = enum(u2) { key = 0, inter = 1, intra_only = 2, @"switch" = 3 };
pub const TxMode = enum { only_4x4, largest, select };
pub const RestorationType = enum(u2) { none, wiener, sgrproj, switchable };
pub const WarpType = enum(u2) { identity, translation, rotzoom, affine };

/// interpolation_filter values.
pub const eighttap = 0;
pub const eighttap_smooth = 1;
pub const eighttap_sharp = 2;
pub const bilinear = 3;
pub const switchable = 4;

pub const OperatingPoint = struct {
    idc: u12 = 0,
    seq_level_idx: u5 = 0,
    seq_tier: u1 = 0,
    decoder_model_present: bool = false,
    initial_display_delay_minus_1: ?u4 = null,
};

pub const TimingInfo = struct {
    num_units_in_display_tick: u32,
    time_scale: u32,
    equal_picture_interval: bool,
    num_ticks_per_picture_minus_1: u32,
};

pub const ColorConfig = struct {
    bit_depth: u4 = 8,
    mono_chrome: bool = false,
    color_primaries: u8 = 2,
    transfer_characteristics: u8 = 2,
    matrix_coefficients: u8 = 2,
    full_range: bool = false,
    subsampling_x: u1 = 1,
    subsampling_y: u1 = 1,
    chroma_sample_position: u2 = 0,
    separate_uv_delta_q: bool = false,

    pub fn numPlanes(self: ColorConfig) usize {
        return if (self.mono_chrome) 1 else 3;
    }
};

pub const SequenceHeader = struct {
    seq_profile: u3 = 0,
    still_picture: bool = false,
    reduced_still_picture_header: bool = false,
    timing_info: ?TimingInfo = null,
    decoder_model_info_present: bool = false,
    buffer_delay_length_minus_1: u5 = 0,
    buffer_removal_time_length_minus_1: u5 = 0,
    frame_presentation_time_length_minus_1: u5 = 0,
    operating_points_cnt: u6 = 1,
    operating_points: [32]OperatingPoint = @splat(.{}),
    frame_width_bits: u5 = 1,
    frame_height_bits: u5 = 1,
    max_frame_width: u32 = 1,
    max_frame_height: u32 = 1,
    frame_id_numbers_present: bool = false,
    delta_frame_id_length: u5 = 0,
    frame_id_length: u5 = 0,
    use_128x128_superblock: bool = false,
    enable_filter_intra: bool = false,
    enable_intra_edge_filter: bool = false,
    enable_interintra_compound: bool = false,
    enable_masked_compound: bool = false,
    enable_warped_motion: bool = false,
    enable_dual_filter: bool = false,
    enable_order_hint: bool = false,
    enable_jnt_comp: bool = false,
    enable_ref_frame_mvs: bool = false,
    /// 0, 1, or 2 for SELECT_SCREEN_CONTENT_TOOLS.
    seq_force_screen_content_tools: u2 = 2,
    /// 0, 1, or 2 for SELECT_INTEGER_MV.
    seq_force_integer_mv: u2 = 2,
    order_hint_bits: u4 = 0,
    enable_superres: bool = false,
    enable_cdef: bool = false,
    enable_restoration: bool = false,
    color: ColorConfig = .{},
    film_grain_params_present: bool = false,

    /// Whether `b` may follow `a` inside one coded video sequence: only the operating points'
    /// decoder model parameters, which are not kept, may differ (section 7.5).
    pub fn sameSequence(a: *const SequenceHeader, b: *const SequenceHeader) bool {
        return std.meta.eql(a.*, b.*);
    }

    pub fn parse(payload: []const u8) Error!SequenceHeader {
        var r = BitReader.init(payload);
        var s: SequenceHeader = .{};
        s.seq_profile = try r.int(u3, 3);
        if (s.seq_profile > 2) return error.InvalidBitstream;
        s.still_picture = try r.flag();
        s.reduced_still_picture_header = try r.flag();
        if (s.reduced_still_picture_header and !s.still_picture) return error.InvalidBitstream;
        if (s.reduced_still_picture_header) {
            s.operating_points[0].seq_level_idx = try r.int(u5, 5);
        } else {
            if (try r.flag()) {
                var t: TimingInfo = .{
                    .num_units_in_display_tick = try r.f(32),
                    .time_scale = try r.f(32),
                    .equal_picture_interval = try r.flag(),
                    .num_ticks_per_picture_minus_1 = 0,
                };
                if (t.equal_picture_interval) t.num_ticks_per_picture_minus_1 = try r.uvlc();
                s.timing_info = t;
                s.decoder_model_info_present = try r.flag();
                if (s.decoder_model_info_present) {
                    s.buffer_delay_length_minus_1 = try r.int(u5, 5);
                    _ = try r.f(32); // num_units_in_decoding_tick
                    s.buffer_removal_time_length_minus_1 = try r.int(u5, 5);
                    s.frame_presentation_time_length_minus_1 = try r.int(u5, 5);
                }
            }
            const initial_display_delay_present = try r.flag();
            s.operating_points_cnt = @as(u6, try r.int(u5, 5)) + 1;
            for (s.operating_points[0..s.operating_points_cnt]) |*op| {
                op.idc = try r.int(u12, 12);
                op.seq_level_idx = try r.int(u5, 5);
                if (op.seq_level_idx > 7) op.seq_tier = try r.bit();
                if (s.decoder_model_info_present) {
                    op.decoder_model_present = try r.flag();
                    if (op.decoder_model_present) {
                        const n = @as(u6, s.buffer_delay_length_minus_1) + 1;
                        _ = try r.f(n); // decoder_buffer_delay
                        _ = try r.f(n); // encoder_buffer_delay
                        _ = try r.flag(); // low_delay_mode_flag
                    }
                }
                if (initial_display_delay_present) {
                    if (try r.flag()) op.initial_display_delay_minus_1 = try r.int(u4, 4);
                }
            }
        }
        s.frame_width_bits = @as(u5, try r.int(u4, 4)) + 1;
        s.frame_height_bits = @as(u5, try r.int(u4, 4)) + 1;
        s.max_frame_width = try r.f(s.frame_width_bits) + 1;
        s.max_frame_height = try r.f(s.frame_height_bits) + 1;
        if (!s.reduced_still_picture_header) s.frame_id_numbers_present = try r.flag();
        if (s.frame_id_numbers_present) {
            s.delta_frame_id_length = @as(u5, try r.int(u4, 4)) + 2;
            s.frame_id_length = @as(u5, try r.int(u3, 3)) + s.delta_frame_id_length + 1;
            if (s.frame_id_length > 16) return error.InvalidBitstream;
        }
        s.use_128x128_superblock = try r.flag();
        s.enable_filter_intra = try r.flag();
        s.enable_intra_edge_filter = try r.flag();
        if (!s.reduced_still_picture_header) {
            s.enable_interintra_compound = try r.flag();
            s.enable_masked_compound = try r.flag();
            s.enable_warped_motion = try r.flag();
            s.enable_dual_filter = try r.flag();
            s.enable_order_hint = try r.flag();
            if (s.enable_order_hint) {
                s.enable_jnt_comp = try r.flag();
                s.enable_ref_frame_mvs = try r.flag();
            }
            if (!try r.flag()) s.seq_force_screen_content_tools = try r.bit();
            if (s.seq_force_screen_content_tools > 0) {
                if (!try r.flag()) s.seq_force_integer_mv = try r.bit();
            }
            if (s.enable_order_hint) s.order_hint_bits = @as(u4, try r.int(u3, 3)) + 1;
        }
        s.enable_superres = try r.flag();
        s.enable_cdef = try r.flag();
        s.enable_restoration = try r.flag();
        s.color = try parseColorConfig(&r, s.seq_profile);
        s.film_grain_params_present = try r.flag();
        try r.trailingBits();
        return s;
    }

    fn parseColorConfig(r: *BitReader, profile: u3) Error!ColorConfig {
        var c: ColorConfig = .{};
        const high_bitdepth = try r.flag();
        if (profile == 2 and high_bitdepth) {
            c.bit_depth = if (try r.flag()) 12 else 10;
        } else {
            c.bit_depth = if (high_bitdepth) 10 else 8;
        }
        if (profile != 1) c.mono_chrome = try r.flag();
        if (try r.flag()) {
            c.color_primaries = try r.int(u8, 8);
            c.transfer_characteristics = try r.int(u8, 8);
            c.matrix_coefficients = try r.int(u8, 8);
        }
        if (c.mono_chrome) {
            c.full_range = try r.flag();
            return c;
        }
        if (c.color_primaries == 1 and c.transfer_characteristics == 13 and c.matrix_coefficients == 0) {
            c.full_range = true;
            c.subsampling_x = 0;
            c.subsampling_y = 0;
            // sRGB identity needs 4:4:4, which profile 0 (and 2 below 12 bits) cannot carry.
            if (profile == 0 or (profile == 2 and c.bit_depth != 12)) return error.InvalidBitstream;
        } else {
            c.full_range = try r.flag();
            switch (profile) {
                0 => {},
                1 => {
                    c.subsampling_x = 0;
                    c.subsampling_y = 0;
                },
                else => if (c.bit_depth == 12) {
                    c.subsampling_x = try r.bit();
                    c.subsampling_y = if (c.subsampling_x == 1) try r.bit() else 0;
                } else {
                    c.subsampling_x = 1;
                    c.subsampling_y = 0;
                },
            }
            if (c.subsampling_x == 1 and c.subsampling_y == 1) c.chroma_sample_position = try r.int(u2, 2);
        }
        c.separate_uv_delta_q = try r.flag();
        return c;
    }

    /// get_relative_dist( a, b ).
    pub fn relativeDist(self: *const SequenceHeader, a: u32, b: u32) i32 {
        if (!self.enable_order_hint) return 0;
        const diff = @as(i32, @intCast(a)) - @as(i32, @intCast(b));
        const m = @as(i32, 1) << @intCast(self.order_hint_bits - 1);
        return (diff & (m - 1)) - (diff & m);
    }
};

pub const Segmentation = struct {
    enabled: bool = false,
    update_map: bool = false,
    temporal_update: bool = false,
    params: SegmentationParams = .{},
    seg_id_pre_skip: bool = false,
    last_active_seg_id: u3 = 0,

    pub fn featureActive(self: *const Segmentation, segment_id: usize, feature: usize) bool {
        return self.enabled and self.params.feature_enabled[segment_id][feature];
    }
};

pub const SegmentationParams = struct {
    feature_enabled: [max_segments][seg_lvl_max]bool = @splat(@splat(false)),
    feature_data: [max_segments][seg_lvl_max]i16 = @splat(@splat(0)),
};

pub const LoopFilterDeltas = struct {
    ref: [total_refs_per_frame]i8 = .{ 1, 0, 0, 0, -1, 0, -1, -1 },
    mode: [2]i8 = .{ 0, 0 },
};

pub const LoopFilter = struct {
    level: [4]u6 = @splat(0),
    sharpness: u3 = 0,
    delta_enabled: bool = true,
    deltas: LoopFilterDeltas = .{},
};

pub const TileInfo = struct {
    mi_col_starts: [max_tile_cols + 1]u32 = @splat(0),
    mi_row_starts: [max_tile_rows + 1]u32 = @splat(0),
    cols: u32 = 1,
    rows: u32 = 1,
    cols_log2: u4 = 0,
    rows_log2: u4 = 0,
    context_update_tile_id: u32 = 0,
    size_bytes: u3 = 4,
};

pub const Quantization = struct {
    base_q_idx: u8 = 0,
    delta_q_y_dc: i32 = 0,
    delta_q_u_dc: i32 = 0,
    delta_q_u_ac: i32 = 0,
    delta_q_v_dc: i32 = 0,
    delta_q_v_ac: i32 = 0,
    using_qmatrix: bool = false,
    qm: [3]u4 = @splat(15),
};

pub const Cdef = struct {
    damping: u3 = 3,
    bits: u2 = 0,
    y_pri: [8]u4 = @splat(0),
    y_sec: [8]u3 = @splat(0),
    uv_pri: [8]u4 = @splat(0),
    uv_sec: [8]u3 = @splat(0),
};

pub const LoopRestoration = struct {
    type: [3]RestorationType = @splat(.none),
    uses_lr: bool = false,
    /// log2 of the restoration unit size per plane.
    size_log2: [3]u4 = @splat(8),
};

pub const WarpParams = struct {
    type: WarpType = .identity,
    m: [6]i32 = .{ 0, 0, 1 << warpedmodel_prec_bits, 0, 0, 1 << warpedmodel_prec_bits },
};

pub const GrainPoint = struct { value: u8, scaling: u8 };

pub const FilmGrain = struct {
    apply_grain: bool = false,
    grain_seed: u16 = 0,
    update_grain: bool = false,
    num_y_points: u4 = 0,
    y_points: [14]GrainPoint = @splat(.{ .value = 0, .scaling = 0 }),
    chroma_scaling_from_luma: bool = false,
    num_cb_points: u4 = 0,
    cb_points: [10]GrainPoint = @splat(.{ .value = 0, .scaling = 0 }),
    num_cr_points: u4 = 0,
    cr_points: [10]GrainPoint = @splat(.{ .value = 0, .scaling = 0 }),
    grain_scaling_minus_8: u2 = 0,
    ar_coeff_lag: u2 = 0,
    /// Stored with the 128 offset removed.
    ar_coeffs_y: [24]i16 = @splat(0),
    ar_coeffs_cb: [25]i16 = @splat(0),
    ar_coeffs_cr: [25]i16 = @splat(0),
    ar_coeff_shift_minus_6: u2 = 0,
    grain_scale_shift: u2 = 0,
    cb_mult: u8 = 0,
    cb_luma_mult: u8 = 0,
    cb_offset: u9 = 0,
    cr_mult: u8 = 0,
    cr_luma_mult: u8 = 0,
    cr_offset: u9 = 0,
    overlap_flag: bool = false,
    clip_to_restricted_range: bool = false,
};

pub const FrameSize = struct {
    /// Width after super-resolution, the width of the output.
    upscaled_width: u32 = 0,
    /// Coded width.
    frame_width: u32 = 0,
    frame_height: u32 = 0,
    render_width: u32 = 0,
    render_height: u32 = 0,
    superres_denom: u5 = 8,
    mi_cols: u32 = 0,
    mi_rows: u32 = 0,

    /// By width: a denominator that narrows nothing is no super-resolution.
    pub fn useSuperres(self: FrameSize) bool {
        return self.frame_width != self.upscaled_width;
    }
};

/// What a reference slot remembers about the frame stored in it, apart from samples, motion
/// vectors, segment ids and CDFs, which the decoder keeps beside it (section 7.20).
pub const RefMeta = struct {
    valid: bool = false,
    frame_id: u16 = 0,
    size: FrameSize = .{},
    frame_type: FrameType = .key,
    showable_frame: bool = false,
    bit_depth: u4 = 8,
    subsampling_x: u1 = 1,
    subsampling_y: u1 = 1,
    mono_chrome: bool = false,
    order_hint: u32 = 0,
    order_hints: [total_refs_per_frame]u32 = @splat(0),
    gm_params: [total_refs_per_frame]WarpParams = @splat(.{}),
    lf_deltas: LoopFilterDeltas = .{},
    seg_params: SegmentationParams = .{},
    film_grain: FilmGrain = .{},
};

pub const FrameHeader = struct {
    show_existing_frame: bool = false,
    frame_to_show_map_idx: u3 = 0,
    frame_type: FrameType = .key,
    show_frame: bool = true,
    showable_frame: bool = false,
    error_resilient_mode: bool = true,
    disable_cdf_update: bool = false,
    allow_screen_content_tools: bool = false,
    force_integer_mv: bool = false,
    current_frame_id: u16 = 0,
    order_hint: u32 = 0,
    primary_ref_frame: u3 = primary_ref_none,
    refresh_frame_flags: u8 = 0,
    /// Slots whose signalled order hint does not match what is stored (frames were lost); the
    /// decoder must put a neutral frame there before decoding this one.
    missing_refs: u8 = 0,
    size: FrameSize = .{},
    allow_intrabc: bool = false,
    ref_frame_idx: [refs_per_frame]u3 = @splat(0),
    allow_high_precision_mv: bool = false,
    interpolation_filter: u3 = eighttap,
    is_motion_mode_switchable: bool = false,
    use_ref_frame_mvs: bool = false,
    order_hints: [total_refs_per_frame]u32 = @splat(0),
    ref_frame_sign_bias: [total_refs_per_frame]bool = @splat(false),
    disable_frame_end_update_cdf: bool = false,
    tile_info: TileInfo = .{},
    quant: Quantization = .{},
    seg: Segmentation = .{},
    delta_q_present: bool = false,
    delta_q_res: u2 = 0,
    delta_lf_present: bool = false,
    delta_lf_res: u2 = 0,
    delta_lf_multi: bool = false,
    coded_lossless: bool = false,
    all_lossless: bool = false,
    lossless: [max_segments]bool = @splat(false),
    lf: LoopFilter = .{},
    cdef: Cdef = .{},
    lr: LoopRestoration = .{},
    tx_mode: TxMode = .only_4x4,
    reference_select: bool = false,
    skip_mode_present: bool = false,
    skip_mode_frame: [2]u3 = @splat(0),
    allow_warped_motion: bool = false,
    reduced_tx_set: bool = false,
    gm_params: [total_refs_per_frame]WarpParams = @splat(.{}),
    film_grain: FilmGrain = .{},

    pub fn isIntra(self: *const FrameHeader) bool {
        return self.frame_type == .key or self.frame_type == .intra_only;
    }

    /// get_qindex( ignoreDeltaQ = 1, segmentId ) with the frame's base index.
    pub fn segmentQindex(self: *const FrameHeader, segment_id: usize) u8 {
        return self.qindexFrom(segment_id, self.quant.base_q_idx);
    }

    pub fn qindexFrom(self: *const FrameHeader, segment_id: usize, base: u8) u8 {
        if (!self.seg.featureActive(segment_id, seg_lvl_alt_q)) return base;
        const q = @as(i32, base) + self.seg.params.feature_data[segment_id][seg_lvl_alt_q];
        return @intCast(std.math.clamp(q, 0, 255));
    }

    /// The reference metadata this frame leaves behind in the slots it refreshes.
    pub fn refMeta(self: *const FrameHeader, seq: *const SequenceHeader) RefMeta {
        return .{
            .valid = true,
            .frame_id = self.current_frame_id,
            .size = self.size,
            .frame_type = self.frame_type,
            .showable_frame = self.showable_frame,
            .bit_depth = seq.color.bit_depth,
            .subsampling_x = seq.color.subsampling_x,
            .subsampling_y = seq.color.subsampling_y,
            .mono_chrome = seq.color.mono_chrome,
            .order_hint = self.order_hint,
            .order_hints = self.order_hints,
            .gm_params = self.gm_params,
            .lf_deltas = self.lf.deltas,
            .seg_params = self.seg.params,
            .film_grain = self.film_grain,
        };
    }
};

pub const Layer = struct { temporal_id: u3 = 0, spatial_id: u2 = 0 };

/// Parses uncompressed_header( ). `refs` is updated the way the header prescribes (slots marked
/// invalid). `prev_frame_id` is the previous frame's current_frame_id. On success the reader sits
/// right after the header.
pub fn parseFrameHeader(
    r: *BitReader,
    seq: *const SequenceHeader,
    refs: *[num_ref_frames]RefMeta,
    layer: Layer,
) Error!FrameHeader {
    var p: Parser = .{ .r = r, .seq = seq, .refs = refs, .layer = layer, .h = .{} };
    try p.uncompressedHeader();
    return p.h;
}

const Parser = struct {
    r: *BitReader,
    seq: *const SequenceHeader,
    refs: *[num_ref_frames]RefMeta,
    layer: Layer,
    h: FrameHeader,
    frame_size_override: bool = false,
    prev_gm: [total_refs_per_frame]WarpParams = @splat(.{}),

    fn temporalPointInfo(p: *Parser) Error!void {
        _ = try p.r.f(@as(u6, p.seq.frame_presentation_time_length_minus_1) + 1);
    }

    fn uncompressedHeader(p: *Parser) Error!void {
        const r = p.r;
        const seq = p.seq;
        const h = &p.h;
        const has_point_info = seq.decoder_model_info_present and
            !(if (seq.timing_info) |t| t.equal_picture_interval else false);

        if (!seq.reduced_still_picture_header) {
            h.show_existing_frame = try r.flag();
            if (h.show_existing_frame) {
                h.frame_to_show_map_idx = try r.int(u3, 3);
                if (has_point_info) try p.temporalPointInfo();
                const ref = &p.refs[h.frame_to_show_map_idx];
                if (seq.frame_id_numbers_present) {
                    const id = try r.f(seq.frame_id_length);
                    if (id != ref.frame_id) return error.InvalidBitstream;
                }
                if (!ref.valid or !ref.showable_frame) return error.InvalidBitstream;
                h.frame_type = ref.frame_type;
                h.refresh_frame_flags = if (h.frame_type == .key) 0xff else 0;
                h.current_frame_id = ref.frame_id;
                h.size = ref.size;
                h.order_hint = ref.order_hint;
                h.order_hints = ref.order_hints;
                h.gm_params = ref.gm_params;
                h.lf.deltas = ref.lf_deltas;
                h.seg.params = ref.seg_params;
                h.film_grain = ref.film_grain;
                h.showable_frame = false;
                return;
            }
            h.frame_type = @fromBackingInt(@intCast(try r.int(u2, 2)));
            h.show_frame = try r.flag();
            if (h.show_frame and has_point_info) try p.temporalPointInfo();
            h.showable_frame = if (h.show_frame) h.frame_type != .key else try r.flag();
            h.error_resilient_mode = if (h.frame_type == .@"switch" or (h.frame_type == .key and h.show_frame))
                true
            else
                try r.flag();
        }
        const intra = h.isIntra();
        if (h.frame_type == .key and h.show_frame) {
            for (p.refs) |*ref| {
                ref.valid = false;
                ref.order_hint = 0;
            }
        }
        h.disable_cdf_update = try r.flag();
        h.allow_screen_content_tools = if (seq.seq_force_screen_content_tools == 2)
            try r.flag()
        else
            seq.seq_force_screen_content_tools == 1;
        if (h.allow_screen_content_tools) {
            h.force_integer_mv = if (seq.seq_force_integer_mv == 2) try r.flag() else seq.seq_force_integer_mv == 1;
        }
        if (intra) h.force_integer_mv = true;
        if (seq.frame_id_numbers_present) {
            h.current_frame_id = try r.int(u16, seq.frame_id_length);
            p.markRefFrames();
        }
        p.frame_size_override = if (h.frame_type == .@"switch")
            true
        else if (seq.reduced_still_picture_header) false else try r.flag();
        h.order_hint = try r.f(seq.order_hint_bits);
        if (!intra and !h.error_resilient_mode) h.primary_ref_frame = try r.int(u3, 3);
        if (seq.decoder_model_info_present and try r.flag()) {
            for (seq.operating_points[0..seq.operating_points_cnt]) |op| {
                if (!op.decoder_model_present) continue;
                const in_t = (op.idc >> p.layer.temporal_id) & 1 == 1;
                const in_s = (op.idc >> (@as(u4, p.layer.spatial_id) + 8)) & 1 == 1;
                if (op.idc == 0 or (in_t and in_s))
                    _ = try r.f(@as(u6, seq.buffer_removal_time_length_minus_1) + 1);
            }
        }
        h.refresh_frame_flags = if (h.frame_type == .@"switch" or (h.frame_type == .key and h.show_frame))
            0xff
        else
            try r.int(u8, 8);
        if (h.frame_type == .intra_only and h.refresh_frame_flags == 0xff) return error.InvalidBitstream;
        if ((!intra or h.refresh_frame_flags != 0xff) and h.error_resilient_mode and seq.enable_order_hint) {
            for (p.refs, 0..) |*ref, i| {
                const hint = try r.f(seq.order_hint_bits);
                if (hint != ref.order_hint or !ref.valid) {
                    h.missing_refs |= @as(u8, 1) << @intCast(i);
                    p.neutralRef(ref, hint);
                }
            }
        }
        if (intra) {
            try p.frameSize();
            try p.renderSize();
            if (h.allow_screen_content_tools and h.size.upscaled_width == h.size.frame_width)
                h.allow_intrabc = try r.flag();
        } else {
            try p.interRefs();
        }
        h.disable_frame_end_update_cdf = if (seq.reduced_still_picture_header or h.disable_cdf_update)
            true
        else
            try r.flag();
        if (h.primary_ref_frame != primary_ref_none) {
            const prev = &p.refs[h.ref_frame_idx[h.primary_ref_frame]];
            p.prev_gm = prev.gm_params;
            h.lf.deltas = prev.lf_deltas;
            h.seg.params = prev.seg_params;
        }
        try p.tileInfo();
        try p.quantizationParams();
        try p.segmentationParams();
        if (h.quant.base_q_idx > 0) h.delta_q_present = try r.flag();
        if (h.delta_q_present) {
            h.delta_q_res = try r.int(u2, 2);
            if (!h.allow_intrabc) h.delta_lf_present = try r.flag();
            if (h.delta_lf_present) {
                h.delta_lf_res = try r.int(u2, 2);
                h.delta_lf_multi = try r.flag();
            }
        }
        h.coded_lossless = true;
        const q = &h.quant;
        for (&h.lossless, 0..) |*lossless, i| {
            lossless.* = h.segmentQindex(i) == 0 and q.delta_q_y_dc == 0 and q.delta_q_u_ac == 0 and
                q.delta_q_u_dc == 0 and q.delta_q_v_ac == 0 and q.delta_q_v_dc == 0;
            if (!lossless.*) h.coded_lossless = false;
        }
        if (h.coded_lossless and h.delta_q_present) return error.InvalidBitstream;
        h.all_lossless = h.coded_lossless and h.size.frame_width == h.size.upscaled_width;
        try p.loopFilterParams();
        try p.cdefParams();
        try p.lrParams();
        if (!h.coded_lossless) h.tx_mode = if (try r.flag()) .select else .largest;
        if (!intra) h.reference_select = try r.flag();
        try p.skipModeParams();
        if (!intra and !h.error_resilient_mode and seq.enable_warped_motion) h.allow_warped_motion = try r.flag();
        h.reduced_tx_set = try r.flag();
        if (!intra) try p.globalMotionParams();
        try p.filmGrainParams();
    }

    fn neutralRef(p: *Parser, ref: *RefMeta, hint: u32) void {
        const c = p.seq.color;
        const w = p.seq.max_frame_width;
        const ht = p.seq.max_frame_height;
        ref.* = .{
            .valid = true,
            .size = .{
                .upscaled_width = w,
                .frame_width = w,
                .frame_height = ht,
                .render_width = w,
                .render_height = ht,
                .mi_cols = 2 * ((w + 7) >> 3),
                .mi_rows = 2 * ((ht + 7) >> 3),
            },
            .frame_type = .inter,
            .bit_depth = c.bit_depth,
            .subsampling_x = c.subsampling_x,
            .subsampling_y = c.subsampling_y,
            .mono_chrome = c.mono_chrome,
            .order_hint = hint,
        };
    }

    fn markRefFrames(p: *Parser) void {
        const cur: i64 = p.h.current_frame_id;
        const diff = @as(i64, 1) << @intCast(p.seq.delta_frame_id_length);
        const all = @as(i64, 1) << @intCast(p.seq.frame_id_length);
        for (p.refs) |*ref| {
            const id: i64 = ref.frame_id;
            if (cur > diff) {
                if (id > cur or id < cur - diff) ref.valid = false;
            } else {
                if (id > cur and id < all + cur - diff) ref.valid = false;
            }
        }
    }

    fn frameSize(p: *Parser) Error!void {
        const s = &p.h.size;
        if (p.frame_size_override) {
            s.frame_width = try p.r.f(p.seq.frame_width_bits) + 1;
            s.frame_height = try p.r.f(p.seq.frame_height_bits) + 1;
            if (s.frame_width > p.seq.max_frame_width or s.frame_height > p.seq.max_frame_height)
                return error.InvalidBitstream;
        } else {
            s.frame_width = p.seq.max_frame_width;
            s.frame_height = p.seq.max_frame_height;
        }
        try p.superresParams();
    }

    fn renderSize(p: *Parser) Error!void {
        const s = &p.h.size;
        if (try p.r.flag()) {
            s.render_width = try p.r.f(16) + 1;
            s.render_height = try p.r.f(16) + 1;
        } else {
            s.render_width = s.upscaled_width;
            s.render_height = s.frame_height;
        }
    }

    /// superres_params( ) followed by compute_image_size( ).
    fn superresParams(p: *Parser) Error!void {
        const s = &p.h.size;
        s.superres_denom = 8;
        if (p.seq.enable_superres and try p.r.flag()) s.superres_denom = @as(u5, try p.r.int(u3, 3)) + 9;
        s.upscaled_width = s.frame_width;
        // The specification has no lower bound. libaom and dav1d do, and so do libaom's streams:
        // super-resolution narrows no frame below 16 samples.
        s.frame_width = @max((s.upscaled_width * 8 + s.superres_denom / 2) / s.superres_denom, @min(16, s.upscaled_width));
        s.mi_cols = 2 * ((s.frame_width + 7) >> 3);
        s.mi_rows = 2 * ((s.frame_height + 7) >> 3);
    }

    fn interRefs(p: *Parser) Error!void {
        const r = p.r;
        const seq = p.seq;
        const h = &p.h;
        var short_signaling = false;
        if (seq.enable_order_hint) {
            short_signaling = try r.flag();
            if (short_signaling) {
                const last = try r.int(u3, 3);
                const gold = try r.int(u3, 3);
                try p.setFrameRefs(last, gold);
            }
        }
        for (&h.ref_frame_idx) |*idx| {
            if (!short_signaling) idx.* = try r.int(u3, 3);
            const ref = &p.refs[idx.*];
            if (seq.frame_id_numbers_present) {
                const delta = try r.f(seq.delta_frame_id_length) + 1;
                const all = @as(u32, 1) << seq.frame_id_length;
                const expected = (@as(u32, h.current_frame_id) + all - delta) % all;
                if (expected != ref.frame_id) return error.InvalidBitstream;
            }
            if (!ref.valid) return error.InvalidBitstream;
            const c = seq.color;
            if (ref.bit_depth != c.bit_depth or ref.subsampling_x != c.subsampling_x or
                ref.subsampling_y != c.subsampling_y or ref.mono_chrome != c.mono_chrome)
                return error.InvalidBitstream;
        }
        if (p.frame_size_override and !h.error_resilient_mode) {
            try p.frameSizeWithRefs();
        } else {
            try p.frameSize();
            try p.renderSize();
        }
        for (h.ref_frame_idx) |idx| {
            const rs = p.refs[idx].size;
            const s = h.size;
            if (2 * s.frame_width < rs.upscaled_width or 2 * s.frame_height < rs.frame_height or
                s.frame_width > 16 * rs.upscaled_width or s.frame_height > 16 * rs.frame_height)
                return error.InvalidBitstream;
        }
        if (!h.force_integer_mv) h.allow_high_precision_mv = try r.flag();
        h.interpolation_filter = if (try r.flag()) switchable else try r.int(u3, 2);
        h.is_motion_mode_switchable = try r.flag();
        if (!h.error_resilient_mode and seq.enable_ref_frame_mvs) h.use_ref_frame_mvs = try r.flag();
        for (h.ref_frame_idx, last_frame..) |idx, ref_frame| {
            const hint = p.refs[idx].order_hint;
            h.order_hints[ref_frame] = hint;
            h.ref_frame_sign_bias[ref_frame] = seq.relativeDist(hint, h.order_hint) > 0;
        }
    }

    fn frameSizeWithRefs(p: *Parser) Error!void {
        for (p.h.ref_frame_idx) |idx| {
            if (try p.r.flag()) {
                const rs = p.refs[idx].size;
                const s = &p.h.size;
                s.frame_width = rs.upscaled_width;
                s.frame_height = rs.frame_height;
                s.render_width = rs.render_width;
                s.render_height = rs.render_height;
                return p.superresParams();
            }
        }
        try p.frameSize();
        try p.renderSize();
    }

    /// Section 7.8.
    fn setFrameRefs(p: *Parser, last: u3, gold: u3) Error!void {
        const h = &p.h;
        const cur = @as(i32, 1) << @intCast(p.seq.order_hint_bits - 1);
        var idx: [refs_per_frame]?u3 = @splat(null);
        var used: [num_ref_frames]bool = @splat(false);
        var shifted: [num_ref_frames]i32 = undefined;
        for (&shifted, p.refs) |*s, *ref| s.* = cur + p.seq.relativeDist(ref.order_hint, h.order_hint);
        idx[0] = last;
        idx[golden_frame - last_frame] = gold;
        used[last] = true;
        used[gold] = true;
        if (shifted[last] >= cur or shifted[gold] >= cur) return error.InvalidBitstream;

        const Find = enum { latest_backward, earliest_backward, latest_forward };
        const find = struct {
            fn call(how: Find, hints: *const [num_ref_frames]i32, taken: *[num_ref_frames]bool, c: i32) ?u3 {
                var best: ?u3 = null;
                for (hints, 0..) |hint, i| {
                    if (taken[i]) continue;
                    if ((hint >= c) != (how != .latest_forward)) continue;
                    if (best) |b| {
                        const better = if (how == .earliest_backward) hint < hints[b] else hint >= hints[b];
                        if (!better) continue;
                    }
                    best = @intCast(i);
                }
                if (best) |b| taken[b] = true;
                return best;
            }
        }.call;
        idx[altref_frame - last_frame] = find(.latest_backward, &shifted, &used, cur);
        idx[bwdref_frame - last_frame] = find(.earliest_backward, &shifted, &used, cur);
        idx[altref2_frame - last_frame] = find(.earliest_backward, &shifted, &used, cur);
        for ([_]u3{ last2_frame, last3_frame, bwdref_frame, altref2_frame, altref_frame }) |ref_frame| {
            const slot = &idx[ref_frame - last_frame];
            if (slot.* == null) slot.* = find(.latest_forward, &shifted, &used, cur);
        }
        var earliest: u3 = 0;
        for (shifted, 0..) |hint, i| if (hint < shifted[earliest]) {
            earliest = @intCast(i);
        };
        for (&h.ref_frame_idx, idx) |*out, v| out.* = v orelse earliest;
    }

    fn tileLog2(blk: u32, target: u32) u4 {
        var k: u4 = 0;
        while ((@as(u64, blk) << k) < target) k += 1;
        return k;
    }

    fn tileInfo(p: *Parser) Error!void {
        const r = p.r;
        const t = &p.h.tile_info;
        const s = p.h.size;
        const sb_shift: u5 = if (p.seq.use_128x128_superblock) 5 else 4;
        const round = (@as(u32, 1) << sb_shift) - 1;
        const sb_cols = (s.mi_cols + round) >> sb_shift;
        const sb_rows = (s.mi_rows + round) >> sb_shift;
        const sb_size_log2 = sb_shift + 2;
        const max_tile_width_sb = @as(u32, 4096) >> sb_size_log2;
        const max_tile_area_sb = @as(u32, 4096 * 2304) >> (2 * sb_size_log2);
        const min_log2_cols = tileLog2(max_tile_width_sb, sb_cols);
        const max_log2_cols = tileLog2(1, @min(sb_cols, max_tile_cols));
        const max_log2_rows = tileLog2(1, @min(sb_rows, max_tile_rows));
        const min_log2_tiles = @max(min_log2_cols, tileLog2(max_tile_area_sb, sb_rows * sb_cols));
        if (try r.flag()) { // uniform_tile_spacing_flag
            t.cols_log2 = min_log2_cols;
            while (t.cols_log2 < max_log2_cols and try r.flag()) t.cols_log2 += 1;
            t.cols = try fillUniform(&t.mi_col_starts, sb_cols, t.cols_log2, sb_shift, s.mi_cols);
            t.rows_log2 = min_log2_tiles -| t.cols_log2;
            while (t.rows_log2 < max_log2_rows and try r.flag()) t.rows_log2 += 1;
            t.rows = try fillUniform(&t.mi_row_starts, sb_rows, t.rows_log2, sb_shift, s.mi_rows);
        } else {
            var widest: u32 = 0;
            t.cols = try p.fillCoded(&t.mi_col_starts, sb_cols, max_tile_width_sb, sb_shift, s.mi_cols, &widest);
            t.cols_log2 = tileLog2(1, t.cols);
            const area = if (min_log2_tiles > 0)
                (sb_rows * sb_cols) >> (@as(u5, min_log2_tiles) + 1)
            else
                sb_rows * sb_cols;
            const max_height = @max(area / widest, 1);
            var tallest: u32 = 0;
            t.rows = try p.fillCoded(&t.mi_row_starts, sb_rows, max_height, sb_shift, s.mi_rows, &tallest);
            t.rows_log2 = tileLog2(1, t.rows);
        }
        if (t.cols_log2 > 0 or t.rows_log2 > 0) {
            t.context_update_tile_id = try r.f(@as(u6, t.rows_log2) + t.cols_log2);
            if (t.context_update_tile_id >= t.cols * t.rows) return error.InvalidBitstream;
            t.size_bytes = @as(u3, try r.int(u2, 2)) + 1;
        }
    }

    fn fillUniform(starts: []u32, sbs: u32, log2: u4, sb_shift: u5, mi_end: u32) Error!u32 {
        const size = (sbs + (@as(u32, 1) << log2) - 1) >> log2;
        var i: u32 = 0;
        var start: u32 = 0;
        while (start < sbs) : (start += size) {
            if (i >= starts.len - 1) return error.InvalidBitstream;
            starts[i] = start << sb_shift;
            i += 1;
        }
        starts[i] = mi_end;
        return i;
    }

    fn fillCoded(p: *Parser, starts: []u32, sbs: u32, max: u32, sb_shift: u5, mi_end: u32, largest: *u32) Error!u32 {
        var i: u32 = 0;
        var start: u32 = 0;
        while (start < sbs) {
            if (i >= starts.len - 1) return error.InvalidBitstream;
            starts[i] = start << sb_shift;
            const size = try p.r.ns(@min(sbs - start, max)) + 1;
            largest.* = @max(largest.*, size);
            start += size;
            i += 1;
        }
        starts[i] = mi_end;
        return i;
    }

    fn deltaQ(p: *Parser) Error!i32 {
        return if (try p.r.flag()) try p.r.su(7) else 0;
    }

    fn quantizationParams(p: *Parser) Error!void {
        const q = &p.h.quant;
        q.base_q_idx = try p.r.int(u8, 8);
        q.delta_q_y_dc = try p.deltaQ();
        if (!p.seq.color.mono_chrome) {
            const diff_uv = p.seq.color.separate_uv_delta_q and try p.r.flag();
            q.delta_q_u_dc = try p.deltaQ();
            q.delta_q_u_ac = try p.deltaQ();
            q.delta_q_v_dc = if (diff_uv) try p.deltaQ() else q.delta_q_u_dc;
            q.delta_q_v_ac = if (diff_uv) try p.deltaQ() else q.delta_q_u_ac;
        }
        q.using_qmatrix = try p.r.flag();
        if (q.using_qmatrix) {
            q.qm[0] = try p.r.int(u4, 4);
            q.qm[1] = try p.r.int(u4, 4);
            q.qm[2] = if (p.seq.color.separate_uv_delta_q) try p.r.int(u4, 4) else q.qm[1];
        }
    }

    fn segmentationParams(p: *Parser) Error!void {
        const r = p.r;
        const s = &p.h.seg;
        const feature_bits = [seg_lvl_max]u6{ 8, 6, 6, 6, 6, 3, 0, 0 };
        const feature_max = [seg_lvl_max]i32{ 255, 63, 63, 63, 63, 7, 0, 0 };
        s.enabled = try r.flag();
        if (s.enabled) {
            var update_data = true;
            if (p.h.primary_ref_frame == primary_ref_none) {
                s.update_map = true;
            } else {
                s.update_map = try r.flag();
                if (s.update_map) s.temporal_update = try r.flag();
                update_data = try r.flag();
            }
            if (update_data) {
                for (&s.params.feature_enabled, &s.params.feature_data) |*enabled, *data| {
                    for (enabled, data, feature_bits, feature_max, 0..) |*e, *d, n, max, j| {
                        e.* = try r.flag();
                        d.* = 0;
                        if (e.*) {
                            const v: i32 = if (j < seg_lvl_ref_frame) try r.su(n + 1) else @intCast(try r.f(n));
                            d.* = @intCast(std.math.clamp(v, if (j < seg_lvl_ref_frame) -max else 0, max));
                        }
                    }
                }
            }
        } else {
            s.params = .{};
        }
        for (s.params.feature_enabled, 0..) |enabled, i| for (enabled, 0..) |e, j| {
            if (!e) continue;
            s.last_active_seg_id = @intCast(i);
            if (j >= seg_lvl_ref_frame) s.seg_id_pre_skip = true;
        };
    }

    fn loopFilterParams(p: *Parser) Error!void {
        const r = p.r;
        const lf = &p.h.lf;
        if (p.h.coded_lossless or p.h.allow_intrabc) {
            lf.deltas = .{};
            return;
        }
        lf.level[0] = try r.int(u6, 6);
        lf.level[1] = try r.int(u6, 6);
        if (!p.seq.color.mono_chrome and (lf.level[0] != 0 or lf.level[1] != 0)) {
            lf.level[2] = try r.int(u6, 6);
            lf.level[3] = try r.int(u6, 6);
        }
        lf.sharpness = try r.int(u3, 3);
        lf.delta_enabled = try r.flag();
        if (lf.delta_enabled and try r.flag()) {
            for (&lf.deltas.ref) |*d| if (try r.flag()) {
                d.* = @intCast(try r.su(7));
            };
            for (&lf.deltas.mode) |*d| if (try r.flag()) {
                d.* = @intCast(try r.su(7));
            };
        }
    }

    fn cdefParams(p: *Parser) Error!void {
        const r = p.r;
        const c = &p.h.cdef;
        if (p.h.coded_lossless or p.h.allow_intrabc or !p.seq.enable_cdef) return;
        c.damping = @as(u3, try r.int(u2, 2)) + 3;
        c.bits = try r.int(u2, 2);
        for (0..@as(usize, 1) << c.bits) |i| {
            c.y_pri[i] = try r.int(u4, 4);
            c.y_sec[i] = try r.int(u3, 2);
            if (c.y_sec[i] == 3) c.y_sec[i] = 4;
            if (!p.seq.color.mono_chrome) {
                c.uv_pri[i] = try r.int(u4, 4);
                c.uv_sec[i] = try r.int(u3, 2);
                if (c.uv_sec[i] == 3) c.uv_sec[i] = 4;
            }
        }
    }

    fn lrParams(p: *Parser) Error!void {
        const r = p.r;
        const lr = &p.h.lr;
        const c = p.seq.color;
        if (p.h.all_lossless or p.h.allow_intrabc or !p.seq.enable_restoration) return;
        const remap = [4]RestorationType{ .none, .switchable, .wiener, .sgrproj };
        var uses_chroma = false;
        for (lr.type[0..c.numPlanes()], 0..) |*t, i| {
            t.* = remap[try r.f(2)];
            if (t.* != .none) {
                lr.uses_lr = true;
                if (i > 0) uses_chroma = true;
            }
        }
        if (!lr.uses_lr) return;
        var shift: u4 = try r.int(u4, 1);
        if (p.seq.use_128x128_superblock) {
            shift += 1;
        } else if (shift != 0) {
            shift += try r.int(u4, 1);
        }
        lr.size_log2[0] = 6 + shift;
        var uv_shift: u4 = 0;
        if (c.subsampling_x == 1 and c.subsampling_y == 1 and uses_chroma) uv_shift = try r.int(u4, 1);
        lr.size_log2[1] = lr.size_log2[0] - uv_shift;
        lr.size_log2[2] = lr.size_log2[1];
    }

    fn skipModeParams(p: *Parser) Error!void {
        const h = &p.h;
        const seq = p.seq;
        if (h.isIntra() or !h.reference_select or !seq.enable_order_hint) return;
        var forward: ?u3 = null;
        var backward: ?u3 = null;
        var forward_hint: u32 = 0;
        var backward_hint: u32 = 0;
        for (0..refs_per_frame) |i| {
            const hint = h.order_hints[last_frame + i];
            const dist = seq.relativeDist(hint, h.order_hint);
            if (dist < 0) {
                if (forward == null or seq.relativeDist(hint, forward_hint) > 0) {
                    forward = @intCast(i);
                    forward_hint = hint;
                }
            } else if (dist > 0) {
                if (backward == null or seq.relativeDist(hint, backward_hint) < 0) {
                    backward = @intCast(i);
                    backward_hint = hint;
                }
            }
        }
        const fwd = forward orelse return;
        const other = backward orelse blk: {
            var second: ?u3 = null;
            var second_hint: u32 = 0;
            for (0..refs_per_frame) |i| {
                const hint = h.order_hints[last_frame + i];
                if (seq.relativeDist(hint, forward_hint) < 0 and
                    (second == null or seq.relativeDist(hint, second_hint) > 0))
                {
                    second = @intCast(i);
                    second_hint = hint;
                }
            }
            break :blk second orelse return;
        };
        h.skip_mode_frame = .{ last_frame + @min(fwd, other), last_frame + @max(fwd, other) };
        h.skip_mode_present = try p.r.flag();
    }

    fn globalMotionParams(p: *Parser) Error!void {
        const r = p.r;
        for (last_frame..altref_frame + 1) |ref| {
            const g = &p.h.gm_params[ref];
            if (try r.flag()) {
                g.type = if (try r.flag()) .rotzoom else if (try r.flag()) .translation else .affine;
            }
            const t = g.type;
            if (t == .rotzoom or t == .affine) {
                try p.globalParam(t, ref, 2);
                try p.globalParam(t, ref, 3);
                if (t == .affine) {
                    try p.globalParam(t, ref, 4);
                    try p.globalParam(t, ref, 5);
                } else {
                    g.m[4] = -g.m[3];
                    g.m[5] = g.m[2];
                }
            }
            if (t != .identity) {
                try p.globalParam(t, ref, 0);
                try p.globalParam(t, ref, 1);
            }
        }
    }

    fn globalParam(p: *Parser, t: WarpType, ref: usize, idx: usize) Error!void {
        var abs_bits: u5 = 12;
        var prec_bits: u5 = 15;
        if (idx < 2) {
            if (t == .translation) {
                const low: u5 = @intFromBool(!p.h.allow_high_precision_mv);
                abs_bits = 9 - low;
                prec_bits = 3 - low;
            } else {
                prec_bits = 6;
            }
        }
        const prec_diff = warpedmodel_prec_bits - prec_bits;
        const diagonal = idx % 3 == 2;
        const round: i32 = if (diagonal) 1 << warpedmodel_prec_bits else 0;
        const sub: i32 = if (diagonal) @as(i32, 1) << prec_bits else 0;
        const mx = @as(i32, 1) << abs_bits;
        const ref_v = (p.prev_gm[ref].m[idx] >> prec_diff) - sub;
        // decode_signed_subexp_with_ref( -mx, mx + 1, r )
        const v = try p.unsignedSubexpWithRef(2 * mx + 1, ref_v + mx);
        p.h.gm_params[ref].m[idx] = ((v - mx) << prec_diff) + round;
    }

    fn unsignedSubexpWithRef(p: *Parser, mx: i32, r: i32) Error!i32 {
        const v: i32 = @intCast(try p.subexp(@intCast(mx)));
        const out = if ((r << 1) <= mx) inverseRecenter(r, v) else mx - 1 - inverseRecenter(mx - 1 - r, v);
        // Always holds for a reference value a previous header produced; checked all the same.
        if (out < 0 or out >= mx) return error.InvalidBitstream;
        return out;
    }

    fn subexp(p: *Parser, num_syms: u32) Error!u32 {
        var i: u6 = 0;
        var mk: u32 = 0;
        while (true) {
            const b2: u6 = if (i > 0) 3 + i - 1 else 3;
            const a = @as(u32, 1) << @intCast(b2);
            if (num_syms <= mk + 3 * a) return try p.r.ns(num_syms - mk) + mk;
            if (!try p.r.flag()) return try p.r.f(b2) + mk;
            i += 1;
            mk += a;
        }
    }

    fn inverseRecenter(r: i32, v: i32) i32 {
        if (v > 2 * r) return v;
        return if (v & 1 != 0) r - ((v + 1) >> 1) else r + (v >> 1);
    }

    fn grainPoints(r: *BitReader, points: []GrainPoint) Error!u4 {
        const n = try r.int(u4, 4);
        if (n > points.len) return error.InvalidBitstream;
        for (points[0..n], 0..) |*pt, i| {
            pt.* = .{ .value = try r.int(u8, 8), .scaling = try r.int(u8, 8) };
            if (i > 0 and pt.value <= points[i - 1].value) return error.InvalidBitstream;
        }
        return n;
    }

    fn filmGrainParams(p: *Parser) Error!void {
        const r = p.r;
        const h = &p.h;
        const c = p.seq.color;
        if (!p.seq.film_grain_params_present or (!h.show_frame and !h.showable_frame)) return;
        const g = &h.film_grain;
        g.apply_grain = try r.flag();
        if (!g.apply_grain) return;
        g.grain_seed = try r.int(u16, 16);
        g.update_grain = if (h.frame_type == .inter) try r.flag() else true;
        if (!g.update_grain) {
            const idx = try r.int(u3, 3);
            if (std.mem.indexOfScalar(u3, &h.ref_frame_idx, idx) == null) return error.InvalidBitstream;
            const seed = g.grain_seed;
            g.* = p.refs[idx].film_grain;
            g.grain_seed = seed;
            return;
        }
        g.num_y_points = try grainPoints(r, &g.y_points);
        if (!c.mono_chrome) g.chroma_scaling_from_luma = try r.flag();
        const is_420 = c.subsampling_x == 1 and c.subsampling_y == 1;
        if (!c.mono_chrome and !g.chroma_scaling_from_luma and !(is_420 and g.num_y_points == 0)) {
            g.num_cb_points = try grainPoints(r, &g.cb_points);
            g.num_cr_points = try grainPoints(r, &g.cr_points);
            if (is_420 and (g.num_cb_points == 0) != (g.num_cr_points == 0)) return error.InvalidBitstream;
        }
        g.grain_scaling_minus_8 = try r.int(u2, 2);
        g.ar_coeff_lag = try r.int(u2, 2);
        const lag: usize = g.ar_coeff_lag;
        const num_luma = 2 * lag * (lag + 1);
        const num_chroma = if (g.num_y_points > 0) num_luma + 1 else num_luma;
        if (g.num_y_points > 0) try arCoeffs(r, g.ar_coeffs_y[0..num_luma]);
        if (g.chroma_scaling_from_luma or g.num_cb_points > 0) try arCoeffs(r, g.ar_coeffs_cb[0..num_chroma]);
        if (g.chroma_scaling_from_luma or g.num_cr_points > 0) try arCoeffs(r, g.ar_coeffs_cr[0..num_chroma]);
        g.ar_coeff_shift_minus_6 = try r.int(u2, 2);
        g.grain_scale_shift = try r.int(u2, 2);
        if (g.num_cb_points > 0) {
            g.cb_mult = try r.int(u8, 8);
            g.cb_luma_mult = try r.int(u8, 8);
            g.cb_offset = try r.int(u9, 9);
        }
        if (g.num_cr_points > 0) {
            g.cr_mult = try r.int(u8, 8);
            g.cr_luma_mult = try r.int(u8, 8);
            g.cr_offset = try r.int(u9, 9);
        }
        g.overlap_flag = try r.flag();
        g.clip_to_restricted_range = try r.flag();
    }

    fn arCoeffs(r: *BitReader, out: []i16) Error!void {
        for (out) |*v| v.* = @as(i16, try r.int(u8, 8)) - 128;
    }
};
