//! Motion vector prediction (AV1 spec section 7.10), the motion field projected from reference
//! frames (7.9) and the motion vectors saved for later frames (7.19).

const std = @import("std");
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");
const tile = @import("tile.zig");
const TileDecoder = tile.TileDecoder;
const Frame = frame.Frame;
const Mv = frame.Mv;

const max_stack = 8;
const ref_cat_level = 640;

/// Output of find_mv_stack( ), with the contexts it derives.
pub const State = struct {
    num_found: usize = 0,
    new_mv_count: u32 = 0,
    found_match: bool = false,
    stack: [max_stack + 1][2]Mv = @splat(@splat(.{})),
    weight: [max_stack + 1]u32 = @splat(0),
    global: [2]Mv = @splat(.{}),
    drl_ctx: [max_stack + 1]u8 = @splat(0),
    new_mv_context: usize = 0,
    ref_mv_context: usize = 0,
    zero_mv_context: usize = 0,
    ref_mv_idx: usize = 0,

    fn takeMatch(self: *State) bool {
        defer self.found_match = false;
        return self.found_match;
    }

    fn add(self: *State, mvs: [2]Mv, compound: bool, weight: u32) void {
        for (self.stack[0..self.num_found], self.weight[0..self.num_found]) |s, *w| {
            if (s[0].eql(mvs[0]) and (!compound or s[1].eql(mvs[1]))) {
                w.* += weight;
                return;
            }
        }
        if (self.num_found >= max_stack) return;
        self.stack[self.num_found] = mvs;
        self.weight[self.num_found] = weight;
        self.num_found += 1;
    }

    /// The specification's bubble sort: stable, by descending weight.
    fn sort(self: *State, start: usize, end_: usize) void {
        var end = end_;
        while (end > start) {
            var new_end = start;
            var i = start + 1;
            while (i < end) : (i += 1) {
                if (self.weight[i - 1] < self.weight[i]) {
                    std.mem.swap(u32, &self.weight[i - 1], &self.weight[i]);
                    std.mem.swap([2]Mv, &self.stack[i - 1], &self.stack[i]);
                    new_end = i;
                }
            }
            end = new_end;
        }
    }
};

/// lower_mv_precision( ).
fn lowerPrecision(h: *const header.FrameHeader, mv: Mv) Mv {
    if (h.allow_high_precision_mv) return mv;
    const f = struct {
        fn one(force_integer: bool, v: i16) i16 {
            if (force_integer) {
                const a = ((@as(i32, @intCast(@abs(v))) + 3) >> 3) << 3;
                return @intCast(std.math.clamp(if (v > 0) a else -a, -32768, 32767));
            }
            if (v & 1 == 0) return v;
            return if (v > 0) v - 1 else v + 1;
        }
    }.one;
    return .{ .row = f(h.force_integer_mv, mv.row), .col = f(h.force_integer_mv, mv.col) };
}

fn round2Signed(v: i64, bits: u6) i64 {
    const r = @as(i64, 1) << (bits - 1);
    return if (v < 0) -((-v + r) >> bits) else (v + r) >> bits;
}

fn toMv(row: i64, col: i64) Mv {
    // A valid motion vector is below 1 << 14; anything larger is refused when it is used.
    return .{ .row = @intCast(std.math.clamp(row, -32767, 32767)), .col = @intCast(std.math.clamp(col, -32767, 32767)) };
}

fn setupGlobalMv(d: *const TileDecoder, list: usize) Mv {
    const h = d.f.hdr;
    const b = &d.b;
    const ref = b.ref_frame[list];
    if (ref <= header.intra_frame) return .{};
    const gm = &h.gm_params[@intCast(ref)];
    const m = gm.m;
    const mv: Mv = switch (gm.type) {
        .identity => .{},
        .translation => toMv(m[0] >> 13, m[1] >> 13),
        else => blk: {
            const x: i64 = @as(i64, b.mi_col) * 4 + b.bw4 * 2 - 1;
            const y: i64 = @as(i64, b.mi_row) * 4 + b.bh4 * 2 - 1;
            const xc = (m[2] - (1 << 16)) * x + m[3] * y + m[0];
            const yc = m[4] * x + (m[5] - (1 << 16)) * y + m[1];
            if (h.allow_high_precision_mv) break :blk toMv(round2Signed(yc, 13), round2Signed(xc, 13));
            break :blk toMv(round2Signed(yc, 14) * 2, round2Signed(xc, 14) * 2);
        },
    };
    return lowerPrecision(h, mv);
}

fn hasNewmv(mode: u8) bool {
    return switch (mode) {
        tile.newmv, tile.new_newmv, tile.near_newmv, tile.new_nearmv, tile.nearest_newmv, tile.new_nearestmv => true,
        else => false,
    };
}

fn nonTranslational(ty: header.WarpType) bool {
    return ty == .rotzoom or ty == .affine;
}

/// add_ref_mv_candidate( ).
fn addCandidate(d: *TileDecoder, row: usize, col: usize, weight: u32) void {
    const b = &d.b;
    const s = &d.mvs;
    const h = d.f.hdr;
    const m = d.f.miAt(row, col);
    if (!m.is_inter) return;
    if (b.isCompound()) {
        if (m.ref_frame[0] != b.ref_frame[0] or m.ref_frame[1] != b.ref_frame[1]) return;
        var mvs = m.mv;
        for (&mvs, 0..) |*mv, i| {
            if (m.y_mode == tile.global_globalmv and nonTranslational(h.gm_params[@intCast(b.ref_frame[i])].type)) mv.* = s.global[i];
            mv.* = lowerPrecision(h, mv.*);
        }
        s.found_match = true;
        s.add(mvs, true, weight);
        if (hasNewmv(m.y_mode)) s.new_mv_count += 1;
        return;
    }
    for (0..2) |list| {
        if (m.ref_frame[list] != b.ref_frame[0]) continue;
        const large = @min(t.num_4x4_blocks_wide[m.size], t.num_4x4_blocks_high[m.size]) >= 2;
        const global = (m.y_mode == tile.globalmv or m.y_mode == tile.global_globalmv) and large and
            nonTranslational(h.gm_params[@intCast(b.ref_frame[0])].type);
        const mv = lowerPrecision(h, if (global) s.global[0] else m.mv[list]);
        if (hasNewmv(m.y_mode)) s.new_mv_count += 1;
        s.found_match = true;
        s.add(.{ mv, .{} }, false, weight);
    }
}

fn scanRow(d: *TileDecoder, delta_row_: i32) void {
    const b = &d.b;
    const f = d.f;
    var delta_row = delta_row_;
    var delta_col: u32 = 0;
    const end4 = @min(@min(b.bw4, f.mi_cols - b.mi_col), 16);
    const far = delta_row < -1;
    if (far) {
        delta_row += @intCast(b.mi_row & 1);
        delta_col = 1 - (b.mi_col & 1);
    }
    const row = @as(i64, b.mi_row) + delta_row;
    var i: u32 = 0;
    while (i < end4) {
        const col = b.mi_col + delta_col + i;
        if (!d.isInside(row, col)) break;
        var len: u32 = @min(b.bw4, t.num_4x4_blocks_wide[f.miAt(@intCast(row), col).size]);
        // The specification tests the adjusted offset, which is still below -1 here.
        if (delta_row < -1) len = @max(2, len);
        if (b.bw4 >= 16) len = @max(4, len);
        addCandidate(d, @intCast(row), col, len * 2);
        i += len;
    }
}

fn scanCol(d: *TileDecoder, delta_col_: i32) void {
    const b = &d.b;
    const f = d.f;
    var delta_col = delta_col_;
    var delta_row: u32 = 0;
    const end4 = @min(@min(b.bh4, f.mi_rows - b.mi_row), 16);
    if (delta_col < -1) {
        delta_row = 1 - (b.mi_row & 1);
        delta_col += @intCast(b.mi_col & 1);
    }
    const col = @as(i64, b.mi_col) + delta_col;
    var i: u32 = 0;
    while (i < end4) {
        const row = b.mi_row + delta_row + i;
        if (!d.isInside(row, col)) break;
        var len: u32 = @min(b.bh4, t.num_4x4_blocks_high[f.miAt(row, @intCast(col)).size]);
        if (delta_col < -1) len = @max(2, len);
        if (b.bh4 >= 16) len = @max(4, len);
        addCandidate(d, row, @intCast(col), len * 2);
        i += len;
    }
}

fn scanPoint(d: *TileDecoder, delta_row: i32, delta_col: i32) void {
    const row = @as(i64, d.b.mi_row) + delta_row;
    const col = @as(i64, d.b.mi_col) + delta_col;
    if (!d.isInside(row, col)) return;
    if (d.f.miAt(@intCast(row), @intCast(col)).ref_frame[0] == frame.unwritten) return;
    addCandidate(d, @intCast(row), @intCast(col), 4);
}

fn addTemporal(d: *TileDecoder, delta_row: i32, delta_col: i32) void {
    const b = &d.b;
    const f = d.f;
    const s = &d.mvs;
    const row = (@as(i64, b.mi_row) + delta_row) | 1;
    const col = (@as(i64, b.mi_col) + delta_col) | 1;
    if (!d.isInside(row, col)) return;
    const at = @as(usize, @intCast(row >> 1)) * (f.mi_cols >> 1) + @as(usize, @intCast(col >> 1));
    const here = delta_row == 0 and delta_col == 0;
    if (here) s.zero_mv_context = 1;
    const lists: usize = if (b.isCompound()) 2 else 1;
    var mvs: [2]Mv = @splat(.{});
    for (mvs[0..lists], 0..) |*mv, i| {
        mv.* = f.motion_field[@intCast(b.ref_frame[i])][at];
        if (mv.row == -32768) return;
    }
    var far = false;
    for (mvs[0..lists], 0..) |*mv, i| {
        mv.* = lowerPrecision(f.hdr, mv.*);
        if (@abs(@as(i32, mv.row) - s.global[i].row) >= 16 or @abs(@as(i32, mv.col) - s.global[i].col) >= 16) far = true;
    }
    if (here) s.zero_mv_context = @intFromBool(far);
    s.add(mvs, lists == 2, 2);
}

fn temporalScan(d: *TileDecoder) void {
    const b = &d.b;
    const bw4: i32 = @intCast(b.bw4);
    const bh4: i32 = @intCast(b.bh4);
    const step_w: i32 = if (bw4 >= 16) 4 else 2;
    const step_h: i32 = if (bh4 >= 16) 4 else 2;
    var dr: i32 = 0;
    while (dr < @min(bh4, 16)) : (dr += step_h) {
        var dc: i32 = 0;
        while (dc < @min(bw4, 16)) : (dc += step_w) addTemporal(d, dr, dc);
    }
    if (bh4 < 2 or bh4 >= 16 or bw4 < 2 or bw4 >= 16) return;
    for ([3][2]i32{ .{ bh4, -2 }, .{ bh4, bw4 }, .{ bh4 - 2, bw4 } }) |p| {
        // check_sb_border( )
        const row = @as(i32, @intCast(b.mi_row & 15)) + p[0];
        const col = @as(i32, @intCast(b.mi_col & 15)) + p[1];
        if (row >= 0 and row < 16 and col >= 0 and col < 16) addTemporal(d, p[0], p[1]);
    }
}

const Extra = struct {
    id: [2][2]Mv = undefined,
    id_count: [2]usize = @splat(0),
    diff: [2][2]Mv = undefined,
    diff_count: [2]usize = @splat(0),
};

fn addExtra(d: *TileDecoder, row: usize, col: usize, e: *Extra) void {
    const b = &d.b;
    const s = &d.mvs;
    const bias = &d.f.hdr.ref_frame_sign_bias;
    const m = d.f.miAt(row, col);
    for (0..2) |cand| {
        const ref = m.ref_frame[cand];
        if (ref <= header.intra_frame) continue;
        const flipped = m.mv[cand].neg();
        if (b.isCompound()) {
            for (0..2) |list| {
                const mv = if (bias[@intCast(ref)] != bias[@intCast(b.ref_frame[list])]) flipped else m.mv[cand];
                if (ref == b.ref_frame[list] and e.id_count[list] < 2) {
                    e.id[list][e.id_count[list]] = m.mv[cand];
                    e.id_count[list] += 1;
                } else if (e.diff_count[list] < 2) {
                    e.diff[list][e.diff_count[list]] = mv;
                    e.diff_count[list] += 1;
                }
            }
        } else {
            // Intra block copy has no sign bias; its candidates are never inter blocks.
            const mv = if (bias[@intCast(ref)] != bias[@intCast(@max(b.ref_frame[0], 0))]) flipped else m.mv[cand];
            for (s.stack[0..s.num_found]) |c| {
                if (c[0].eql(mv)) break;
            } else {
                s.stack[s.num_found][0] = mv;
                s.weight[s.num_found] = 2;
                s.num_found += 1;
            }
        }
    }
}

fn extraSearch(d: *TileDecoder) void {
    const b = &d.b;
    const f = d.f;
    const s = &d.mvs;
    var e: Extra = .{};
    const w4 = @min(@min(16, b.bw4), f.mi_cols - b.mi_col);
    const h4 = @min(@min(16, b.bh4), f.mi_rows - b.mi_row);
    const n = @min(w4, h4);
    for (0..2) |pass| {
        var i: u32 = 0;
        while (i < n and s.num_found < 2) {
            if (if (pass == 0) !b.avail_u else !b.avail_l) break;
            const row = if (pass == 0) b.mi_row - 1 else b.mi_row + i;
            const col = if (pass == 0) b.mi_col + i else b.mi_col - 1;
            if (!d.isInside(row, col)) break;
            addExtra(d, row, col, &e);
            const size = f.miAt(row, col).size;
            i += if (pass == 0) t.num_4x4_blocks_wide[size] else t.num_4x4_blocks_high[size];
        }
    }
    if (!b.isCompound()) {
        for (s.num_found..@max(s.num_found, 2)) |i| s.stack[i][0] = s.global[0];
        return;
    }
    var combined: [2][2]Mv = undefined;
    for (0..2) |list| {
        var n_comb: usize = 0;
        for (e.id[list][0..e.id_count[list]]) |mv| {
            combined[n_comb][list] = mv;
            n_comb += 1;
        }
        for (e.diff[list][0..e.diff_count[list]]) |mv| {
            if (n_comb >= 2) break;
            combined[n_comb][list] = mv;
            n_comb += 1;
        }
        while (n_comb < 2) : (n_comb += 1) combined[n_comb][list] = s.global[list];
    }
    if (s.num_found == 1) {
        const same = combined[0][0].eql(s.stack[0][0]) and combined[0][1].eql(s.stack[0][1]);
        s.stack[1] = combined[@intFromBool(same)];
        s.weight[1] = 2;
    } else {
        s.stack[0] = combined[0];
        s.stack[1] = combined[1];
        s.weight[0] = 2;
        s.weight[1] = 2;
    }
    s.num_found = 2;
}

fn clampMv(d: *const TileDecoder, mv: Mv) Mv {
    const b = &d.b;
    const f = d.f;
    const one = struct {
        fn clamp(v: i16, pos: u32, len: u32, total: u32) i16 {
            const border = 128 + @as(i32, @intCast(len)) * 32;
            const lo = -@as(i32, @intCast(pos)) * 32 - border;
            const hi = (@as(i32, @intCast(total)) - @as(i32, @intCast(len)) - @as(i32, @intCast(pos))) * 32 + border;
            return @intCast(std.math.clamp(@as(i32, v), lo, hi));
        }
    }.clamp;
    return .{ .row = one(mv.row, b.mi_row, b.bh4, f.mi_rows), .col = one(mv.col, b.mi_col, b.bw4, f.mi_cols) };
}

/// find_mv_stack( ), for the block in `d.b`.
pub fn findMvStack(d: *TileDecoder) void {
    const b = &d.b;
    const s = &d.mvs;
    const compound = b.isCompound();
    s.num_found = 0;
    s.new_mv_count = 0;
    s.found_match = false;
    s.global[0] = setupGlobalMv(d, 0);
    s.global[1] = if (compound) setupGlobalMv(d, 1) else .{};

    scanRow(d, -1);
    var above = s.takeMatch();
    scanCol(d, -1);
    var left = s.takeMatch();
    if (@max(b.bw4, b.bh4) <= 16) scanPoint(d, -1, @intCast(b.bw4));
    above = s.takeMatch() or above;
    const close = @as(u32, @intFromBool(above)) + @intFromBool(left);
    const num_nearest = s.num_found;
    const num_new = s.new_mv_count;
    for (s.weight[0..num_nearest]) |*w| w.* += ref_cat_level;
    s.zero_mv_context = 0;
    if (d.f.hdr.use_ref_frame_mvs) temporalScan(d);
    scanPoint(d, -1, -1);
    above = s.takeMatch() or above;
    scanRow(d, -3);
    above = s.takeMatch() or above;
    scanCol(d, -3);
    left = s.takeMatch() or left;
    if (b.bh4 > 1) scanRow(d, -5);
    above = s.takeMatch() or above;
    if (b.bw4 > 1) scanCol(d, -5);
    left = s.takeMatch() or left;
    const total = @as(u32, @intFromBool(above)) + @intFromBool(left);
    s.sort(0, num_nearest);
    s.sort(num_nearest, s.num_found);
    if (s.num_found < 2) extraSearch(d);

    // Contexts, then clamping.
    for (0..s.num_found) |i| {
        s.drl_ctx[i] = 0;
        if (i + 1 >= s.num_found) continue;
        if (s.weight[i] < ref_cat_level) {
            s.drl_ctx[i] = 2;
        } else if (s.weight[i + 1] < ref_cat_level) {
            s.drl_ctx[i] = 1;
        }
    }
    for (s.stack[0..s.num_found]) |*mvs| {
        mvs[0] = clampMv(d, mvs[0]);
        if (compound) mvs[1] = clampMv(d, mvs[1]);
    }
    const any_new: usize = @min(num_new, 1);
    switch (close) {
        0 => {
            s.new_mv_context = @min(total, 1);
            s.ref_mv_context = total;
        },
        1 => {
            s.new_mv_context = 3 - any_new;
            s.ref_mv_context = 2 + total;
        },
        else => {
            s.new_mv_context = 5 - any_new;
            s.ref_mv_context = 5;
        },
    }
}

/// has_overlappable_candidates( ).
pub fn hasOverlappableCandidates(d: *const TileDecoder) bool {
    const f = d.f;
    const b = &d.b;
    if (b.avail_u) {
        var x = b.mi_col;
        while (x < @min(f.mi_cols, b.mi_col + b.bw4)) : (x += 2)
            if (f.miAt(b.mi_row - 1, x | 1).ref_frame[0] > header.intra_frame) return true;
    }
    if (b.avail_l) {
        var y = b.mi_row;
        while (y < @min(f.mi_rows, b.mi_row + b.bh4)) : (y += 2)
            if (f.miAt(y | 1, b.mi_col - 1).ref_frame[0] > header.intra_frame) return true;
    }
    return false;
}

/// find_warp_samples( ).
pub fn findWarpSamples(d: *TileDecoder) void {
    const f = d.f;
    const b = &d.b;
    var scanned: u32 = 0;
    b.num_samples = 0;
    var top_left = true;
    var top_right = true;
    if (b.avail_u) {
        const w: u32 = t.num_4x4_blocks_wide[f.miAt(b.mi_row - 1, b.mi_col).size];
        if (b.bw4 <= w) {
            const off = b.mi_col & (w - 1);
            if (off > 0) top_left = false;
            if (w - off > b.bw4) top_right = false;
            addSample(d, -1, 0, &scanned);
        } else {
            var i: u32 = 0;
            while (i < @min(b.bw4, f.mi_cols - b.mi_col)) {
                const step = @min(b.bw4, t.num_4x4_blocks_wide[f.miAt(b.mi_row - 1, b.mi_col + i).size]);
                addSample(d, -1, @intCast(i), &scanned);
                i += step;
            }
        }
    }
    if (b.avail_l) {
        const h: u32 = t.num_4x4_blocks_high[f.miAt(b.mi_row, b.mi_col - 1).size];
        if (b.bh4 <= h) {
            if (b.mi_row & (h - 1) > 0) top_left = false;
            addSample(d, 0, -1, &scanned);
        } else {
            var i: u32 = 0;
            while (i < @min(b.bh4, f.mi_rows - b.mi_row)) {
                const step = @min(b.bh4, t.num_4x4_blocks_high[f.miAt(b.mi_row + i, b.mi_col - 1).size]);
                addSample(d, @intCast(i), -1, &scanned);
                i += step;
            }
        }
    }
    if (top_left) addSample(d, -1, -1, &scanned);
    if (top_right and @max(b.bw4, b.bh4) <= 16) addSample(d, -1, @intCast(b.bw4), &scanned);
    if (b.num_samples == 0 and scanned > 0) b.num_samples = 1;
}

fn addSample(d: *TileDecoder, delta_row: i32, delta_col: i32, scanned: *u32) void {
    const b = &d.b;
    if (scanned.* >= 8) return;
    const row = @as(i64, b.mi_row) + delta_row;
    const col = @as(i64, b.mi_col) + delta_col;
    if (!d.isInside(row, col)) return;
    const m = d.f.miAt(@intCast(row), @intCast(col));
    if (m.ref_frame[0] != b.ref_frame[0] or m.ref_frame[1] != frame.none) return;
    const w4: i32 = t.num_4x4_blocks_wide[m.size];
    const h4: i32 = t.num_4x4_blocks_high[m.size];
    const mid_y = (@as(i32, @intCast(row)) & ~(h4 - 1)) * 4 + h4 * 2 - 1;
    const mid_x = (@as(i32, @intCast(col)) & ~(w4 - 1)) * 4 + w4 * 2 - 1;
    const threshold = std.math.clamp(@max(b.bw4, b.bh4) * 4, 16, 112);
    const diff = @abs(@as(i32, m.mv[0].row) - b.mv[0].row) + @abs(@as(i32, m.mv[0].col) - b.mv[0].col);
    const valid = diff <= threshold;
    scanned.* += 1;
    if (!valid and scanned.* > 1) return;
    b.cand_list[b.num_samples] = .{ mid_y * 8, mid_x * 8, mid_y * 8 + m.mv[0].row, mid_x * 8 + m.mv[0].col };
    if (valid) b.num_samples += 1;
}

// ---- motion field ----------------------------------------------------------------------------

/// get_mv_projection( ).
fn projectMv(mv: Mv, numerator: i32, denominator: i32) Mv {
    const den = @min(31, denominator);
    const num = std.math.clamp(numerator, -31, 31);
    const factor = @as(i64, num) * t.div_mult[@intCast(den)];
    const lim = (1 << 14) - 1;
    return .{
        .row = @intCast(std.math.clamp(round2Signed(mv.row * factor, 14), -lim, lim)),
        .col = @intCast(std.math.clamp(round2Signed(mv.col * factor, 14), -lim, lim)),
    };
}

/// project( ): the new position in 8x8 units, or null when it lands too far away.
fn projectPos(v8: usize, delta: i32, dst_sign: i32, max8: usize, max_off8: i32) ?usize {
    const v: i32 = @intCast(v8);
    const base = v & ~@as(i32, 7);
    const off = if (delta >= 0) delta >> 6 else -((-delta) >> 6);
    const p = v + dst_sign * off;
    if (p < 0 or p >= max8 or p < base - max_off8 or p >= base + 8 + max_off8) return null;
    return @intCast(p);
}

fn projectFrom(f: *Frame, src: usize, dst_sign: i32) bool {
    const pic = f.ref_pics[src] orelse return false;
    const meta = &pic.meta;
    if (meta.size.mi_rows != f.mi_rows or meta.size.mi_cols != f.mi_cols) return false;
    if (meta.frame_type == .key or meta.frame_type == .intra_only) return false;
    const h = f.hdr;
    const w8 = f.mi_cols >> 1;
    const h8 = f.mi_rows >> 1;
    const ref_to_cur = f.seq.relativeDist(h.order_hints[src], h.order_hint);
    if (@abs(ref_to_cur) > 31) return true;
    var ref_offset: [8]i32 = @splat(0);
    var ref_to_dst: [8]i32 = @splat(0);
    for (1..8) |r| {
        ref_offset[r] = f.seq.relativeDist(h.order_hints[src], meta.order_hints[r]);
        ref_to_dst[r] = f.seq.relativeDist(h.order_hint, h.order_hints[r]);
    }
    for (0..h8) |y8| for (0..w8) |x8| {
        const saved = pic.mvs[y8 * w8 + x8];
        if (saved.ref_frame <= header.intra_frame) continue;
        const off = ref_offset[@intCast(saved.ref_frame)];
        if (off <= 0 or off > 31) continue;
        const proj = projectMv(saved.mv, ref_to_cur * dst_sign, off);
        const py = projectPos(y8, proj.row, dst_sign, h8, 0) orelse continue;
        const px = projectPos(x8, proj.col, dst_sign, w8, 8) orelse continue;
        for (1..8) |dst| f.motion_field[dst][py * w8 + px] = projectMv(saved.mv, ref_to_dst[dst], off);
    };
    return true;
}

/// motion_field_estimation( ).
pub fn estimateMotionField(f: *Frame) void {
    const h = f.hdr;
    for (f.motion_field[1..]) |m| @memset(m, Mv.invalid);
    const hints = &h.order_hints;
    const last_alt = if (f.ref_pics[header.last_frame]) |p| p.meta.order_hints[header.altref_frame] else 0;
    if (last_alt != hints[header.golden_frame]) _ = projectFrom(f, header.last_frame, -1);
    var stamp: i32 = 1;
    const ahead = struct {
        fn call(fr: *const Frame, r: usize) bool {
            return fr.seq.relativeDist(fr.hdr.order_hints[r], fr.hdr.order_hint) > 0;
        }
    }.call;
    if (ahead(f, header.bwdref_frame) and projectFrom(f, header.bwdref_frame, 1)) stamp -= 1;
    if (ahead(f, header.altref2_frame) and projectFrom(f, header.altref2_frame, 1)) stamp -= 1;
    if (ahead(f, header.altref_frame) and stamp >= 0 and projectFrom(f, header.altref_frame, 1)) stamp -= 1;
    if (stamp >= 0) _ = projectFrom(f, header.last2_frame, -1);
}

/// Motion field motion vector storage: what later frames can project, one entry per 8x8 block.
pub fn saveMotionVectors(f: *Frame) void {
    const h = f.hdr;
    const w8 = f.mi_cols >> 1;
    var behind: [8]bool = @splat(false);
    if (!h.isIntra()) for (1..8) |r| {
        behind[r] = f.seq.relativeDist(h.order_hints[r], h.order_hint) < 0;
    };
    for (0..f.mi_rows >> 1) |y8| for (f.pic.mvs[y8 * w8 ..][0..w8], 0..) |*out, x8| {
        const m = f.miAt(y8 * 2 + 1, x8 * 2 + 1);
        out.* = .{};
        for (m.ref_frame, m.mv) |r, mv| {
            if (r <= header.intra_frame or !behind[@intCast(r)]) continue;
            if (@abs(@as(i32, mv.row)) > 4095 or @abs(@as(i32, mv.col)) > 4095) continue;
            out.* = .{ .mv = mv, .ref_frame = r };
        }
    };
}
