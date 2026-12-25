//! The set of adaptive CDF arrays (AV1 spec sections 7.20 and 8.3): defaults, and the counter reset
//! that load_cdfs( ) performs.

const d = @import("cdf_defaults.zig");

fn Of(comptime name: []const u8) type {
    return @TypeOf(@field(d, name));
}

/// CDFs of the motion vector syntax for one MvCtx.
pub const MvCdfs = struct {
    joint: [5]u16 = d.mv_joint,
    class: [2][12]u16 = d.mv_class,
    class0_bit: [2][3]u16 = @splat(d.mv_class0_bit),
    class0_fr: [2][2][5]u16 = d.mv_class0_fr,
    class0_hp: [2][3]u16 = @splat(d.mv_class0_hp),
    sign: [2][3]u16 = @splat(d.mv_sign),
    bits: [2][10][3]u16 = @splat(d.mv_bit),
    fr: [2][5]u16 = d.mv_fr,
    hp: [2][3]u16 = @splat(d.mv_hp),
};

pub const PaletteColorCdfs = struct {
    size2: [5][3]u16,
    size3: [5][4]u16,
    size4: [5][5]u16,
    size5: [5][6]u16,
    size6: [5][7]u16,
    size7: [5][8]u16,
    size8: [5][9]u16,
};

/// The arrays init_coeff_cdfs( ) selects by base_q_idx.
pub const CoefCdfs = struct {
    txb_skip: [5][13][3]u16,
    eob_pt_16: [2][2][6]u16,
    eob_pt_32: [2][2][7]u16,
    eob_pt_64: [2][2][8]u16,
    eob_pt_128: [2][2][9]u16,
    eob_pt_256: [2][2][10]u16,
    eob_pt_512: [2][11]u16,
    eob_pt_1024: [2][12]u16,
    eob_extra: [5][2][9][3]u16,
    dc_sign: [2][3][3]u16,
    coeff_base_eob: [5][2][4][4]u16,
    coeff_base: [5][2][42][5]u16,
    coeff_br: [5][2][21][5]u16,

    pub fn initFor(self: *CoefCdfs, base_q_idx: u8) void {
        const idx: usize = if (base_q_idx <= 20) 0 else if (base_q_idx <= 60) 1 else if (base_q_idx <= 120) 2 else 3;
        inline for (@typeInfo(CoefCdfs).@"struct".field_names) |name| {
            @field(self, name) = @field(d, name)[idx];
        }
    }
};

pub const Cdfs = struct {
    intra_frame_y_mode: Of("intra_frame_y_mode") = d.intra_frame_y_mode,
    y_mode: Of("y_mode") = d.y_mode,
    uv_mode_cfl_not_allowed: Of("uv_mode_cfl_not_allowed") = d.uv_mode_cfl_not_allowed,
    uv_mode_cfl_allowed: Of("uv_mode_cfl_allowed") = d.uv_mode_cfl_allowed,
    angle_delta: Of("angle_delta") = d.angle_delta,
    intrabc: Of("intrabc") = d.intrabc,
    partition_w8: Of("partition_w8") = d.partition_w8,
    partition_w16: Of("partition_w16") = d.partition_w16,
    partition_w32: Of("partition_w32") = d.partition_w32,
    partition_w64: Of("partition_w64") = d.partition_w64,
    partition_w128: Of("partition_w128") = d.partition_w128,
    tx_8x8: Of("tx_8x8") = d.tx_8x8,
    tx_16x16: Of("tx_16x16") = d.tx_16x16,
    tx_32x32: Of("tx_32x32") = d.tx_32x32,
    tx_64x64: Of("tx_64x64") = d.tx_64x64,
    txfm_split: Of("txfm_split") = d.txfm_split,
    filter_intra_mode: Of("filter_intra_mode") = d.filter_intra_mode,
    filter_intra: Of("filter_intra") = d.filter_intra,
    segment_id: Of("segment_id") = d.segment_id,
    segment_id_predicted: Of("segment_id_predicted") = d.segment_id_predicted,
    new_mv: Of("new_mv") = d.new_mv,
    zero_mv: Of("zero_mv") = d.zero_mv,
    ref_mv: Of("ref_mv") = d.ref_mv,
    drl_mode: Of("drl_mode") = d.drl_mode,
    is_inter: Of("is_inter") = d.is_inter,
    comp_mode: Of("comp_mode") = d.comp_mode,
    skip_mode: Of("skip_mode") = d.skip_mode,
    skip: Of("skip") = d.skip,
    comp_ref: Of("comp_ref") = d.comp_ref,
    comp_bwd_ref: Of("comp_bwd_ref") = d.comp_bwd_ref,
    single_ref: Of("single_ref") = d.single_ref,
    compound_mode: Of("compound_mode") = d.compound_mode,
    interp_filter: Of("interp_filter") = d.interp_filter,
    motion_mode: Of("motion_mode") = d.motion_mode,
    /// Indexed by MvCtx; 1 is intra block copy.
    mv: [2]MvCdfs = .{ .{}, .{} },
    palette_y_size: Of("palette_y_size") = d.palette_y_size,
    palette_uv_size: Of("palette_uv_size") = d.palette_uv_size,
    palette_y_color: PaletteColorCdfs = .{
        .size2 = d.palette_size_2_y_color,
        .size3 = d.palette_size_3_y_color,
        .size4 = d.palette_size_4_y_color,
        .size5 = d.palette_size_5_y_color,
        .size6 = d.palette_size_6_y_color,
        .size7 = d.palette_size_7_y_color,
        .size8 = d.palette_size_8_y_color,
    },
    palette_uv_color: PaletteColorCdfs = .{
        .size2 = d.palette_size_2_uv_color,
        .size3 = d.palette_size_3_uv_color,
        .size4 = d.palette_size_4_uv_color,
        .size5 = d.palette_size_5_uv_color,
        .size6 = d.palette_size_6_uv_color,
        .size7 = d.palette_size_7_uv_color,
        .size8 = d.palette_size_8_uv_color,
    },
    palette_y_mode: Of("palette_y_mode") = d.palette_y_mode,
    palette_uv_mode: Of("palette_uv_mode") = d.palette_uv_mode,
    delta_q: Of("delta_q") = d.delta_q,
    delta_lf: Of("delta_lf") = d.delta_lf,
    delta_lf_multi: [4]Of("delta_lf") = @splat(d.delta_lf),
    intra_tx_type_set1: Of("intra_tx_type_set1") = d.intra_tx_type_set1,
    intra_tx_type_set2: Of("intra_tx_type_set2") = d.intra_tx_type_set2,
    inter_tx_type_set1: Of("inter_tx_type_set1") = d.inter_tx_type_set1,
    inter_tx_type_set2: Of("inter_tx_type_set2") = d.inter_tx_type_set2,
    inter_tx_type_set3: Of("inter_tx_type_set3") = d.inter_tx_type_set3,
    compound_idx: Of("compound_idx") = d.compound_idx,
    comp_group_idx: Of("comp_group_idx") = d.comp_group_idx,
    compound_type: Of("compound_type") = d.compound_type,
    inter_intra: Of("inter_intra") = d.inter_intra,
    inter_intra_mode: Of("inter_intra_mode") = d.inter_intra_mode,
    wedge_index: Of("wedge_index") = d.wedge_index,
    wedge_inter_intra: Of("wedge_inter_intra") = d.wedge_inter_intra,
    use_obmc: Of("use_obmc") = d.use_obmc,
    comp_ref_type: Of("comp_ref_type") = d.comp_ref_type,
    uni_comp_ref: Of("uni_comp_ref") = d.uni_comp_ref,
    cfl_sign: Of("cfl_sign") = d.cfl_sign,
    cfl_alpha: Of("cfl_alpha") = d.cfl_alpha,
    use_wiener: Of("use_wiener") = d.use_wiener,
    use_sgrproj: Of("use_sgrproj") = d.use_sgrproj,
    restoration_type: Of("restoration_type") = d.restoration_type,
    coef: CoefCdfs = undefined,

    /// Everything but the coefficient CDFs at its default (init_non_coeff_cdfs).
    pub fn initNonCoef(self: *Cdfs) void {
        const coef = self.coef;
        self.* = .{};
        self.coef = coef;
    }

    /// load_cdfs( ) zeroes the symbol counter at the end of every array.
    pub fn resetCounters(self: *Cdfs) void {
        reset(self);
    }

    fn reset(ptr: anytype) void {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        switch (@typeInfo(T)) {
            .@"struct" => |s| inline for (s.field_names) |name| reset(&@field(ptr, name)),
            .array => |a| if (a.child == u16) {
                ptr[a.len - 1] = 0;
            } else for (ptr) |*e| reset(e),
            else => comptime unreachable,
        }
    }
};
