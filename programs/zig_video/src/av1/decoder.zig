//! The general decoding process (AV1 spec section 7): turns temporal units into pictures.
//!
//! A Decoder survives errors: a bad temporal unit is reported, its frame dropped, and decoding can
//! go on with the next one (frames that need the lost one are refused until a key frame comes).

const std = @import("std");
const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const obu = @import("obu.zig");
const header = @import("header.zig");
const cdf = @import("cdf.zig");
const frame = @import("frame.zig");
const tile = @import("tile.zig");
const mvpred = @import("mvpred.zig");
const deblock = @import("deblock.zig");
const cdef = @import("cdef.zig");
const restore = @import("restore.zig");
const grain = @import("grain.zig");
const Picture = frame.Picture;
const Frame = frame.Frame;

pub const Error = header.Error || tile.Error || Allocator.Error || error{FrameTooLarge};

/// Runs `count` independent jobs, on as many threads as it likes, and returns when all are done.
/// The core has no threads of its own; `threads.zig` supplies a pool where the OS has them.
pub const Executor = struct {
    context: *anyopaque,
    /// Upper bound on the `worker` numbers handed to jobs, at least 1.
    workers: usize,
    runFn: *const fn (context: *anyopaque, count: usize, arg: *anyopaque, job: Job) void,

    pub const Job = *const fn (arg: *anyopaque, worker: usize, index: usize) void;

    var nothing: u8 = 0;
    pub const sequential: Executor = .{ .context = &nothing, .workers = 1, .runFn = runInline };

    fn runInline(_: *anyopaque, count: usize, arg: *anyopaque, job: Job) void {
        for (0..count) |i| job(arg, 0, i);
    }

    fn run(self: Executor, count: usize, arg: *anyopaque, job: Job) void {
        self.runFn(self.context, count, arg, job);
    }
};

pub const Options = struct {
    /// Frames with more luma samples than this are refused before anything is allocated for them.
    /// The default is the largest picture of the highest defined level (6.3).
    max_frame_samples: u64 = 35651584,
    /// Index of the operating point to decode; a stream without it is decoded at
    /// point 0.
    operating_point: u5 = 0,
    /// Output every spatial layer instead of only the highest one in each temporal unit.
    all_layers: bool = false,
    /// Apply film grain to the output. Prediction never sees grain.
    film_grain: bool = true,
    executor: Executor = .sequential,
};

/// A picture ready for display. Valid until the next call to `Decoder.next` or `Decoder.deinit`.
pub const Output = struct {
    planes: frame.Planes,
    width: u32,
    height: u32,
    render_width: u32,
    render_height: u32,
    color: header.ColorConfig,
    frame_type: header.FrameType,
    temporal_id: u3,
    spatial_id: u2,
};

const Queued = struct {
    pic: *Picture,
    layer: header.Layer,
    film_grain: header.FilmGrain,
    color: header.ColorConfig,
    frame_type: header.FrameType,
};

pub const Decoder = struct {
    gpa: Allocator,
    options: Options,
    seq: ?*header.SequenceHeader = null,
    operating_point_idc: u12 = 0,
    refs: [header.num_ref_frames]?*Picture = @splat(null),
    /// What the headers know about the slots; kept apart from the pictures because parsing a
    /// header can invalidate a slot.
    ref_meta: [header.num_ref_frames]header.RefMeta = @splat(.{}),
    /// The frame whose header has been read and whose tiles are still coming in.
    pending: ?Pending = null,
    /// Whether frame headers now repeat the last one (SeenFrameHeader).
    seen_frame_header: bool = false,
    queue: std.ArrayList(Queued) = .empty,
    shown: ?Queued = null,
    grained: frame.Planes = @splat(.{}),
    scratch: Scratch = .{},

    const Pending = struct {
        hdr: *header.FrameHeader,
        layer: header.Layer,
        tiles: std.ArrayList([]const u8) = .empty,
    };

    pub fn init(gpa: Allocator, options: Options) Decoder {
        return .{ .gpa = gpa, .options = options };
    }

    pub fn deinit(self: *Decoder) void {
        self.dropPending();
        for (&self.refs) |*r| if (r.*) |p| p.unref(self.gpa);
        for (self.queue.items) |q| q.pic.unref(self.gpa);
        self.queue.deinit(self.gpa);
        self.releaseShown();
        self.scratch.deinit(self.gpa);
        if (self.seq) |s| self.gpa.destroy(s);
        self.* = undefined;
    }

    fn releaseShown(self: *Decoder) void {
        if (self.shown) |q| q.pic.unref(self.gpa);
        self.shown = null;
        frame.freePlanes(self.gpa, &self.grained);
    }

    fn dropPending(self: *Decoder) void {
        if (self.pending) |*p| {
            p.tiles.deinit(self.gpa);
            self.gpa.destroy(p.hdr);
        }
        self.pending = null;
        self.seen_frame_header = false;
    }

    /// Forgets all reference frames, as at the start of a stream (for seeking).
    pub fn flush(self: *Decoder) void {
        self.dropPending();
        for (&self.refs, &self.ref_meta) |*r, *m| {
            if (r.*) |p| p.unref(self.gpa);
            r.* = null;
            m.* = .{};
        }
        for (self.queue.items) |q| q.pic.unref(self.gpa);
        self.queue.clearRetainingCapacity();
    }

    /// Decodes one temporal unit of OBUs in the low-overhead format. Finished pictures are then
    /// available from `next`. `data` is not kept.
    pub fn decode(self: *Decoder, data: []const u8) Error!void {
        var it: obu.Iterator = .{ .data = data };
        return self.decodeObus(&it);
    }

    /// The same for a temporal_unit( ) of the length-delimited format (Annex B).
    pub fn decodeAnnexB(self: *Decoder, data: []const u8) Error!void {
        var it: obu.AnnexBIterator = .{ .data = data };
        return self.decodeObus(&it);
    }

    fn decodeObus(self: *Decoder, it: anytype) Error!void {
        errdefer self.dropPending();
        const queued = self.queue.items.len;
        while (try it.next()) |o| try self.decodeObu(o, queued);
        // The tile data points into the caller's buffer, so a frame has to end inside its unit.
        if (self.pending != null) return error.InvalidBitstream;
        self.seen_frame_header = false;
    }

    /// The next finished picture, in output order, with film grain applied.
    pub fn next(self: *Decoder) Allocator.Error!?Output {
        self.releaseShown();
        if (self.queue.items.len == 0) return null;
        const q = self.queue.orderedRemove(0);
        self.shown = q;
        var planes = q.pic.planes;
        const size = q.pic.meta.size;
        const c = q.color;
        if (self.options.film_grain and q.film_grain.apply_grain) {
            self.grained = try frame.allocPlanes(self.gpa, size.upscaled_width, size.frame_height, c.subsampling_x, c.subsampling_y, c.numPlanes());
            try grain.apply(self.gpa, &q.pic.planes, &self.grained, &q.film_grain, c);
            planes = self.grained;
        }
        return .{
            .planes = planes,
            .width = size.upscaled_width,
            .height = size.frame_height,
            .render_width = size.render_width,
            .render_height = size.render_height,
            .color = c,
            .frame_type = q.frame_type,
            .temporal_id = q.layer.temporal_id,
            .spatial_id = q.layer.spatial_id,
        };
    }

    fn decodeObu(self: *Decoder, o: obu.Obu, queued: usize) Error!void {
        if (!o.inOperatingPoint(self.operating_point_idc)) return;
        const layer: header.Layer = .{ .temporal_id = o.temporal_id, .spatial_id = o.spatial_id };
        switch (o.type) {
            .temporal_delimiter => {
                if (self.pending != null) return error.InvalidBitstream;
                self.seen_frame_header = false;
            },
            .sequence_header => try self.sequenceHeader(o.payload),
            .frame_header, .redundant_frame_header => {
                if (self.seen_frame_header) return; // frame_header_copy( )
                if (o.type == .redundant_frame_header) return error.InvalidBitstream;
                _ = try self.frameHeader(o.payload, layer, queued);
            },
            .frame => {
                if (self.seen_frame_header) return error.InvalidBitstream;
                var r = bits.BitReader.init(o.payload);
                r.pos = try self.frameHeader(o.payload, layer, queued);
                if (self.pending == null) return error.InvalidBitstream; // show_existing_frame
                try r.byteAlign();
                try self.tileGroup(o.payload[r.pos / 8 ..], queued);
            },
            .tile_group => {
                if (self.pending == null) return error.InvalidBitstream;
                try self.tileGroup(o.payload, queued);
            },
            .tile_list => return error.Unsupported,
            else => {},
        }
    }

    fn sequenceHeader(self: *Decoder, payload: []const u8) Error!void {
        if (self.pending != null) return error.InvalidBitstream;
        const s = try header.SequenceHeader.parse(payload);
        if (s.color.bit_depth > 10) return error.Unsupported;
        if (self.seq == null) self.seq = try self.gpa.create(header.SequenceHeader);
        self.seq.?.* = s;
        const wanted = self.options.operating_point;
        const op = if (wanted < s.operating_points_cnt) wanted else 0;
        self.operating_point_idc = s.operating_points[op].idc;
    }

    /// Returns the number of payload bits the header took.
    fn frameHeader(self: *Decoder, payload: []const u8, layer: header.Layer, queued: usize) Error!usize {
        const seq = self.seq orelse return error.InvalidBitstream;
        var r = bits.BitReader.init(payload);
        // Parsing changes slots as it goes; a header that turns out bad must leave no trace.
        var metas = self.ref_meta;
        const h = try header.parseFrameHeader(&r, seq, &metas, layer);
        if (h.show_existing_frame) {
            const slot = h.frame_to_show_map_idx;
            const pic = self.refs[slot] orelse return error.InvalidBitstream;
            try self.output(pic, h.film_grain, layer, h.frame_type, queued);
            if (h.frame_type == .key) {
                // Reference frame loading, then the update of every slot. A key frame can be shown
                // this way once.
                metas[slot].showable_frame = false;
                const meta = metas[slot];
                for (&self.refs, &self.ref_meta) |*ref, *m| {
                    const old = ref.*;
                    ref.* = pic.ref();
                    if (old) |p| p.unref(self.gpa);
                    m.* = meta;
                }
            }
            return 0;
        }
        const size = h.size;
        if (@as(u64, size.upscaled_width) * size.frame_height > self.options.max_frame_samples) return error.FrameTooLarge;
        for (0..header.num_ref_frames) |i| {
            if (h.missing_refs >> @intCast(i) & 1 == 0) continue;
            const s = metas[i].size;
            if (@as(u64, s.upscaled_width) * s.frame_height > self.options.max_frame_samples) return error.FrameTooLarge;
            const pic = try self.neutralPicture(&metas[i]);
            if (self.refs[i]) |p| p.unref(self.gpa);
            self.refs[i] = pic;
            self.ref_meta[i] = metas[i];
        }
        self.ref_meta = metas;
        const hdr = try self.gpa.create(header.FrameHeader);
        hdr.* = h;
        self.pending = .{ .hdr = hdr, .layer = layer };
        self.seen_frame_header = true;
        return r.pos;
    }

    /// Stands in for a reference that was lost: mid grey, no motion, default probabilities.
    fn neutralPicture(self: *Decoder, meta: *const header.RefMeta) Error!*Picture {
        const pic = try Picture.create(self.gpa, meta.size, self.seq.?);
        for (pic.planes) |p| @memset(p.data, @as(u16, 1) << (meta.bit_depth - 1));
        pic.meta = meta.*;
        pic.cdfs.initNonCoef();
        pic.cdfs.coef.initFor(0);
        return pic;
    }

    fn tileGroup(self: *Decoder, payload: []const u8, queued: usize) Error!void {
        const p = &self.pending.?;
        const ti = &p.hdr.tile_info;
        const count: usize = ti.cols * ti.rows;
        var r = bits.BitReader.init(payload);
        var first: usize = 0;
        var last: usize = count - 1;
        if (count > 1 and try r.flag()) {
            const n = @as(u6, ti.cols_log2) + ti.rows_log2;
            first = try r.f(n);
            last = try r.f(n);
        }
        try r.byteAlign();
        if (first != p.tiles.items.len or last < first or last >= count) return error.InvalidBitstream;
        var data = payload[r.pos / 8 ..];
        for (first..last + 1) |i| {
            var size = data.len;
            if (i != last) {
                if (data.len < ti.size_bytes) return error.EndOfData;
                size = 0;
                for (data[0..ti.size_bytes], 0..) |b, k| size |= @as(usize, b) << @intCast(8 * k);
                size += 1;
                data = data[ti.size_bytes..];
                if (size > data.len) return error.EndOfData;
            }
            if (size == 0) return error.InvalidBitstream;
            try p.tiles.append(self.gpa, data[0..size]);
            data = data[size..];
        }
        if (last == count - 1) {
            try self.decodeFrame(queued);
            self.dropPending();
        }
    }

    fn output(self: *Decoder, pic: *Picture, film_grain: header.FilmGrain, layer: header.Layer, frame_type: header.FrameType, queued: usize) Error!void {
        const q: Queued = .{ .pic = pic, .layer = layer, .film_grain = film_grain, .color = self.seq.?.color, .frame_type = frame_type };
        const items = self.queue.items;
        // One picture per temporal unit is displayed: the highest spatial layer present.
        if (!self.options.all_layers and items.len > queued and layer.spatial_id > items[items.len - 1].layer.spatial_id) {
            const old = items[items.len - 1].pic;
            items[items.len - 1] = q;
            _ = pic.ref();
            old.unref(self.gpa);
            return;
        }
        try self.queue.append(self.gpa, q);
        _ = pic.ref();
    }

    // ---- one frame ---------------------------------------------------------------------------

    fn decodeFrame(self: *Decoder, queued: usize) Error!void {
        const gpa = self.gpa;
        const seq = self.seq.?;
        const p = &self.pending.?;
        const h = p.hdr;
        const color = seq.color;
        const size = h.size;
        const s = &self.scratch;
        const num_planes = color.numPlanes();

        const pic = try Picture.create(gpa, size, seq);
        defer pic.unref(gpa);
        pic.meta = h.refMeta(seq);
        try s.reserve(gpa, h, seq, self.options.executor.workers);

        // CDFs the tiles start from.
        const primary: ?*Picture = if (h.primary_ref_frame == header.primary_ref_none) null else self.refs[h.ref_frame_idx[h.primary_ref_frame]] orelse return error.InvalidBitstream;
        const base = &s.cdfs;
        if (primary) |ref| {
            base.* = ref.cdfs;
            base.resetCounters();
        } else {
            base.initNonCoef();
            base.coef.initFor(h.quant.base_q_idx);
        }
        pic.cdfs = base.*;

        var f: Frame = .{
            .seq = seq,
            .hdr = h,
            .pic = pic,
            .planes = pic.planes,
            .num_planes = num_planes,
            .ss_x = color.subsampling_x,
            .ss_y = color.subsampling_y,
            .bit_depth = color.bit_depth,
            .mi_rows = size.mi_rows,
            .mi_cols = size.mi_cols,
            .mi = s.mi,
            .inter_tx = s.inter_tx,
            .lf_tx = s.lf_tx,
            .cdef_idx = s.cdef_idx,
            .cdef_stride = (size.mi_cols + 15) >> 4,
            .lr_units = s.lr_units,
            .lr_cols = s.lr_cols,
            .lr_rows = s.lr_rows,
            .prev_segment_ids = null,
            .ref_pics = @splat(null),
            .motion_field = s.motion_field,
            .cdfs = base,
        };
        if (!h.isIntra()) {
            for (h.ref_frame_idx, header.last_frame..) |idx, r| f.ref_pics[r] = self.refs[idx] orelse return error.InvalidBitstream;
        }
        if (h.seg.enabled) if (primary) |ref| {
            if (ref.meta.size.mi_cols == size.mi_cols and ref.meta.size.mi_rows == size.mi_rows) f.prev_segment_ids = ref.segment_ids;
        };
        if (h.use_ref_frame_mvs) mvpred.estimateMotionField(&f);

        try self.decodeTiles(&f, p.tiles.items);
        try self.postFilter(&f);

        mvpred.saveMotionVectors(&f);
        if (h.seg.enabled and !h.seg.update_map) {
            if (f.prev_segment_ids) |ids| @memcpy(pic.segment_ids, ids) else @memset(pic.segment_ids, 0);
        }
        if (h.show_frame) try self.output(pic, h.film_grain, p.layer, h.frame_type, queued);
        for (&self.refs, &self.ref_meta, 0..) |*ref, *m, i| {
            if (h.refresh_frame_flags >> @intCast(i) & 1 == 0) continue;
            const old = ref.*;
            ref.* = pic.ref();
            if (old) |o| o.unref(gpa);
            m.* = pic.meta;
        }
    }

    const TileJob = struct {
        f: *Frame,
        tiles: []const []const u8,
        workers: []*tile.TileDecoder,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(arg: *anyopaque, worker: usize, index: usize) void {
            const self: *TileJob = @ptrCast(@alignCast(arg));
            const h = self.f.hdr;
            const d = self.workers[worker];
            const cols = h.tile_info.cols;
            d.decode(self.f, self.tiles[index], index / cols, index % cols) catch {
                self.failed.store(true, .monotonic);
                return;
            };
            if (!h.disable_frame_end_update_cdf and index == h.tile_info.context_update_tile_id) self.f.pic.cdfs = d.cdf;
        }
    };

    fn decodeTiles(self: *Decoder, f: *Frame, tiles: []const []const u8) Error!void {
        var job: TileJob = .{ .f = f, .tiles = tiles, .workers = self.scratch.workers.items };
        self.options.executor.run(tiles.len, &job, TileJob.run);
        if (job.failed.load(.monotonic)) return error.InvalidBitstream;
    }

    /// One 64-row band of a frame level filter.
    const FilterJob = struct {
        f: *Frame,
        kind: enum { vertical_edges, horizontal_edges, cdef, restore },
        deblocked: *const frame.Planes = undefined,
        cdef: *const frame.Planes = undefined,
        dst: *frame.Planes = undefined,

        fn run(arg: *anyopaque, _: usize, index: usize) void {
            const self: *FilterJob = @ptrCast(@alignCast(arg));
            const f = self.f;
            const first = index * 16;
            const last = @min(first + 16, f.mi_rows);
            switch (self.kind) {
                .vertical_edges, .horizontal_edges => for (0..f.num_planes) |plane| {
                    if (plane > 0 and f.hdr.lf.level[1 + plane] == 0) continue;
                    deblock.filterRows(f, plane, @intFromBool(self.kind == .horizontal_edges), first, last);
                },
                .cdef => cdef.filterRows(cdef.default_lanes, f, self.deblocked, self.dst, first, last),
                .restore => restore.restoreStripe(f, index, self.deblocked, self.cdef, self.dst),
            }
        }
    };

    /// decode_frame_wrapup( ): deblocking, CDEF, super-resolution and loop restoration. Leaves the
    /// result in the picture.
    fn postFilter(self: *Decoder, f: *Frame) Error!void {
        const gpa = self.gpa;
        const h = f.hdr;
        const c = f.seq.color;
        const size = h.size;
        const ex = self.options.executor;
        const sb_rows = (f.mi_rows + 15) >> 4;
        if (h.lf.level[0] != 0 or h.lf.level[1] != 0) {
            // All vertical edges come before any horizontal one. Within a pass the edges are
            // independent: no filter reads what another one changes.
            for (0..2) |pass| {
                var job: FilterJob = .{ .f = f, .kind = if (pass == 0) .vertical_edges else .horizontal_edges };
                ex.run(sb_rows, &job, FilterJob.run);
            }
        }
        const use_cdef = f.seq.enable_cdef and !h.coded_lossless and !h.allow_intrabc;
        const superres = size.useSuperres();
        if (!use_cdef and !superres and !h.lr.uses_lr) return;

        const pic = f.pic;
        const width = @max(size.upscaled_width, size.mi_cols * 4);
        const height = size.mi_rows * 4;
        // `deblocked` and `filtered` are the same planes until CDEF writes its own.
        var deblocked = pic.planes;
        var extra: frame.Planes = @splat(.{});
        defer frame.freePlanes(gpa, &extra);
        if (use_cdef) {
            extra = try clone(gpa, &pic.planes, width, height, c);
            deblocked = extra;
            var job: FilterJob = .{ .f = f, .kind = .cdef, .deblocked = &deblocked, .dst = &pic.planes };
            ex.run(sb_rows, &job, FilterJob.run);
        }
        if (superres) {
            var up = try frame.allocPlanes(gpa, width, height, c.subsampling_x, c.subsampling_y, f.num_planes);
            frame.setVisible(&up, size.upscaled_width, size.frame_height, c);
            upscale(f, &pic.planes, &up);
            std.mem.swap(frame.Planes, &pic.planes, &up);
            // `up` now holds the coded-size planes; keep them only if CDEF did not make a copy.
            if (h.lr.uses_lr) {
                errdefer frame.freePlanes(gpa, &up);
                var up_deblocked = try frame.allocPlanes(gpa, width, height, c.subsampling_x, c.subsampling_y, f.num_planes);
                upscale(f, if (use_cdef) &extra else &up, &up_deblocked);
                frame.freePlanes(gpa, &extra);
                extra = up_deblocked;
                deblocked = extra;
            }
            frame.freePlanes(gpa, &up);
        }
        if (h.lr.uses_lr) {
            var restored = try clone(gpa, &pic.planes, width, height, c);
            frame.setVisible(&restored, size.upscaled_width, size.frame_height, c);
            if (extra[0].data.len == 0) deblocked = pic.planes;
            const stripes = (size.frame_height + 8 + 63) / 64;
            var job: FilterJob = .{ .f = f, .kind = .restore, .deblocked = &deblocked, .cdef = &pic.planes, .dst = &restored };
            ex.run(stripes, &job, FilterJob.run);
            std.mem.swap(frame.Planes, &pic.planes, &restored);
            frame.freePlanes(gpa, &restored);
        }
    }

    fn clone(gpa: Allocator, src: *const frame.Planes, width: u32, height: u32, c: header.ColorConfig) Allocator.Error!frame.Planes {
        const out = try frame.allocPlanes(gpa, width, height, c.subsampling_x, c.subsampling_y, c.numPlanes());
        for (&out, src) |*o, *s| @memcpy(o.data, s.data);
        return out;
    }

    fn upscale(f: *const Frame, src: *const frame.Planes, dst: *frame.Planes) void {
        const size = f.hdr.size;
        for (0..f.num_planes) |plane| {
            const sx: u1 = if (plane > 0) f.ss_x else 0;
            const sy: u1 = if (plane > 0) f.ss_y else 0;
            restore.upscalePlane(
                &src[plane],
                &dst[plane],
                (size.frame_width + sx) >> sx,
                (size.mi_cols * 4) >> sx,
                (size.upscaled_width + sx) >> sx,
                (size.frame_height + sy) >> sy,
                f.bit_depth,
            );
        }
    }
};

/// Per-frame arrays, kept between frames of the same size.
const Scratch = struct {
    mi: []frame.ModeInfo = &.{},
    inter_tx: []u8 = &.{},
    lf_tx: [2][]u8 = @splat(&.{}),
    cdef_idx: []i8 = &.{},
    lr_units: [3][]frame.LrUnit = @splat(&.{}),
    lr_cols: [3]u32 = @splat(0),
    lr_rows: [3]u32 = @splat(0),
    motion_field: [header.total_refs_per_frame][]frame.Mv = @splat(&.{}),
    cdfs: cdf.Cdfs = .{},
    workers: std.ArrayList(*tile.TileDecoder) = .empty,
    above_cols: usize = 0,

    fn deinit(self: *Scratch, gpa: Allocator) void {
        gpa.free(self.mi);
        gpa.free(self.inter_tx);
        for (self.lf_tx) |s| gpa.free(s);
        gpa.free(self.cdef_idx);
        for (self.lr_units) |s| gpa.free(s);
        for (self.motion_field) |s| gpa.free(s);
        self.freeWorkers(gpa);
        self.workers.deinit(gpa);
    }

    fn freeWorkers(self: *Scratch, gpa: Allocator) void {
        for (self.workers.items) |w| {
            w.above.deinit(gpa);
            gpa.destroy(w);
        }
        self.workers.clearRetainingCapacity();
    }

    fn resize(comptime T: type, gpa: Allocator, slot: *[]T, len: usize) Allocator.Error!void {
        if (slot.len == len) return;
        gpa.free(slot.*);
        slot.* = &.{};
        slot.* = try gpa.alloc(T, len);
    }

    fn reserve(self: *Scratch, gpa: Allocator, h: *const header.FrameHeader, seq: *const header.SequenceHeader, workers: usize) Allocator.Error!void {
        const size = h.size;
        const n = @as(usize, size.mi_rows) * size.mi_cols;
        try resize(frame.ModeInfo, gpa, &self.mi, n);
        @memset(self.mi, .{});
        try resize(u8, gpa, &self.inter_tx, n);
        for (&self.lf_tx) |*s| {
            try resize(u8, gpa, s, n);
            @memset(s.*, 0);
        }
        const sb64 = @as(usize, (size.mi_rows + 15) >> 4) * ((size.mi_cols + 15) >> 4);
        try resize(i8, gpa, &self.cdef_idx, sb64);
        @memset(self.cdef_idx, -1);
        for (0..3) |plane| {
            if (h.lr.type[plane] == .none) continue;
            const sx: u1 = if (plane > 0) seq.color.subsampling_x else 0;
            const sy: u1 = if (plane > 0) seq.color.subsampling_y else 0;
            const unit = @as(u32, 1) << h.lr.size_log2[plane];
            self.lr_cols[plane] = restore.countUnits(unit, (size.upscaled_width + sx) >> sx);
            self.lr_rows[plane] = restore.countUnits(unit, (size.frame_height + sy) >> sy);
            try resize(frame.LrUnit, gpa, &self.lr_units[plane], @as(usize, self.lr_cols[plane]) * self.lr_rows[plane]);
            @memset(self.lr_units[plane], .{});
        }
        if (h.use_ref_frame_mvs) for (self.motion_field[1..]) |*m| try resize(frame.Mv, gpa, m, n / 4);

        // Blocks reach past the picture by up to a superblock.
        const cols = std.mem.alignForward(usize, size.mi_cols, 32) + 32;
        if (self.above_cols != cols) {
            self.freeWorkers(gpa);
            self.above_cols = cols;
        }
        while (self.workers.items.len < workers) {
            const w = try gpa.create(tile.TileDecoder);
            errdefer gpa.destroy(w);
            var above = try tile.AboveContext.init(gpa, cols);
            errdefer above.deinit(gpa);
            try self.workers.append(gpa, w);
            w.* = .{ .f = undefined, .sd = undefined, .cdf = undefined, .above = above };
        }
    }
};
