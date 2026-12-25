//! What the decoder keeps from one frame to the next, and what it does when a frame is bad.
const std = @import("std");
const testing = std.testing;
const zv = @import("zig_video");
const corpus_mod = @import("corpus.zig");
const Corpus = corpus_mod.Corpus;
const hashPlanes = corpus_mod.hashPlanes;

/// Puts `packet` together again from its OBUs, with the payload of its frames cut to a part.
fn cutFrames(a: std.mem.Allocator, packet: []const u8, part: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: zv.obu.Iterator = .{ .data = packet };
    while (try it.next()) |o| {
        const body = if (o.type == .frame) o.payload[0 .. o.payload.len / part] else o.payload;
        try out.append(a, @as(u8, @backingInt(o.type)) << 3 | 2);
        var n = body.len;
        while (n >= 128) : (n >>= 7) try out.append(a, @as(u8, @truncate(n)) | 128);
        try out.append(a, @intCast(n));
        try out.appendSlice(a, body);
    }
    return out.items;
}

/// A frame header OBU, or a frame OBU, that shows slot `slot` again.
fn showExisting(kind: zv.obu.Type, slot: u8) [3]u8 {
    return .{ @as(u8, @backingInt(kind)) << 3 | 2, 1, 0x80 | slot << 4 | 0x08 };
}

fn find(corpus: *const Corpus, name: []const u8) ![]const u8 {
    for (corpus.data.items, corpus.names.items) |d, n| if (std.mem.endsWith(u8, n, name)) return d;
    return error.MissingVector;
}

test "a new sequence leaves no picture of the old one behind" {
    var mono = try Corpus.load("libaom");
    defer mono.arena.deinit();
    var cross = try Corpus.load("cross");
    defer cross.arena.deinit();
    var other = try zv.container.Demuxer.init(try find(&cross, "/10bit.ivf"));
    const first = (try other.next()).?.data;
    var it: zv.obu.Iterator = .{ .data = first };
    var start: usize = 0;
    const sequence = while (try it.next()) |o| {
        const end = first.len - it.data.len;
        if (o.type == .sequence_header) break first[start..end];
        start = end;
    } else return error.MissingVector;

    var shown: usize = 0;
    for (0..8) |slot| for ([_]bool{ false, true }) |change| {
        // Up to the first hidden frame that this slot can show.
        var demux = try zv.container.Demuxer.init(try find(&mono, "b8-24-monochrome.ivf"));
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        const ready = while (try demux.next()) |p| {
            try dec.decode(p.data);
            while (try dec.next()) |_| {}
            if (dec.ref_meta[slot].valid and dec.ref_meta[slot].showable_frame) break true;
        } else false;
        if (!ready) continue;
        if (change) try dec.decode(sequence);
        if (dec.decode(&showExisting(.frame_header, @intCast(slot)))) |_| {
            try testing.expect(!change);
            try testing.expect((try dec.next()).?.color.mono_chrome);
            shown += 1;
        } else |err| {
            try testing.expect(change);
            try testing.expectEqual(error.InvalidBitstream, err);
        }
        try testing.expect(try dec.next() == null);
    };
    try testing.expect(shown > 0);
}

test "repeating the sequence header changes nothing" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    const data = try find(&corpus, "/sb64.ivf");
    var sums: [2][16]u8 = undefined;
    for (&sums, [_]bool{ false, true }) |*sum, again| {
        var demux = try zv.container.Demuxer.init(data);
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        var h = std.crypto.hash.Md5.init(.{});
        var sequence: []const u8 = "";
        while (try demux.next()) |p| {
            if (again) try dec.decode(sequence);
            try dec.decode(p.data);
            while (try dec.next()) |pic| hashPlanes(&h, pic, false);
            var it: zv.obu.Iterator = .{ .data = p.data };
            var start: usize = 0;
            while (try it.next()) |o| {
                const end = p.data.len - it.data.len;
                if (o.type == .sequence_header) sequence = p.data[start..end];
                start = end;
            }
        }
        try testing.expect(sequence.len > 0);
        sum.* = h.finalResult();
    }
    try testing.expectEqual(sums[0], sums[1]);
}

test "after a frame that fails, a picture is right or it is refused" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    var refused: usize = 0;
    var right: usize = 0;
    var kept: usize = 0;
    for ([_][]const u8{ "/sb64.ivf", "/intra-only.ivf", "/svt-10bit.ivf", "/frame-parallel.ivf" }) |name| {
        const data = try find(&corpus, name);
        // The pictures of the whole stream, then the stream again with one packet damaged.
        var good: std.ArrayList([16]u8) = .empty;
        for (0..6) |bad| {
            var demux = try zv.container.Demuxer.init(data);
            var dec = zv.Decoder.init(testing.allocator, .{});
            defer dec.deinit();
            var n: usize = 0;
            while (try demux.next()) |p| : (n += 1) {
                const packet = if (bad > 0 and n == bad) try cutFrames(a, p.data, 4) else p.data;
                const failed = if (dec.decode(packet)) |_| false else |_| true;
                if (failed) refused += 1;
                if (failed) for (dec.ref_meta) |m| {
                    kept += @intFromBool(m.valid);
                };
                while (try dec.next()) |pic| {
                    const sum = corpus_mod.sumOf(pic);
                    if (bad == 0) {
                        try good.append(a, sum);
                    } else {
                        const known = for (good.items) |g| {
                            if (std.mem.eql(u8, &g, &sum)) break true;
                        } else false;
                        try testing.expect(known);
                        right += 1;
                    }
                }
            }
        }
    }
    // Only the slots of the failed frame are lost.
    try testing.expect(refused > 0 and right > 0 and kept > 0);
}

test "a frame OBU must hold a frame of its own" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "b8-24-monochrome.ivf"));
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    var tried: usize = 0;
    while (try demux.next()) |p| {
        try dec.decode(p.data);
        while (try dec.next()) |_| {}
        for (0..8) |slot| {
            if (!dec.ref_meta[slot].valid or !dec.ref_meta[slot].showable_frame) continue;
            tried += 1;
            try testing.expectError(error.InvalidBitstream, dec.decode(&showExisting(.frame, @intCast(slot))));
            try testing.expect(try dec.next() == null);
        }
    }
    try testing.expect(tried > 0);
}

test "a tile that has run out of data stops at the next superblock" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "/sb64.ivf"));
    const packet = try cutFrames(corpus.arena.allocator(), (try demux.next()).?.data, 50);
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    try testing.expectError(error.InvalidBitstream, dec.decode(packet));
    // The last rows of blocks were never reached.
    const mi = dec.scratch.mi;
    try testing.expect(mi.len > 0);
    for (mi[mi.len - mi.len / 4 ..]) |m| try testing.expect(std.meta.eql(m, .{}));
}

test "many pictures in one temporal unit come out in order" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "b8-24-monochrome.ivf"));
    const n = 100_000;
    // Room for one picture, which counts once however often it is shown, and for the entries.
    var dec = zv.Decoder.init(testing.allocator, .{ .max_queued_samples = 256 * n + 416 * 384 });
    defer dec.deinit();
    const slot = search: while (try demux.next()) |p| {
        try dec.decode(p.data);
        while (try dec.next()) |_| {}
        for (0..8) |i| if (dec.ref_meta[i].valid and dec.ref_meta[i].showable_frame and dec.ref_meta[i].frame_type != .key) break :search i;
    } else return error.MissingVector;
    // Moving the whole queue up for each picture would be 5 * 10^9 moves: a failure is a hang.
    const unit = try testing.allocator.alloc(u8, 3 * n);
    defer testing.allocator.free(unit);
    for (0..n) |i| unit[3 * i ..][0..3].* = showExisting(.frame_header, @intCast(slot));
    try dec.decode(unit);
    var got: usize = 0;
    while (try dec.next()) |_| got += 1;
    try testing.expectEqual(n, got);
    try testing.expectEqual(0, dec.queued_samples);
}

/// The packet with every OBU but its delimiter and sequence header moved to spatial layer `layer`.
fn inLayer(a: std.mem.Allocator, out: *std.ArrayList(u8), packet: []const u8, layer: u8) !void {
    var it: zv.obu.Iterator = .{ .data = packet };
    while (try it.next()) |o| {
        if (o.type == .temporal_delimiter) continue;
        try out.appendSlice(a, &.{ @as(u8, @backingInt(o.type)) << 3 | 6, layer << 3 });
        var n = o.payload.len;
        while (n >= 128) : (n >>= 7) try out.append(a, @as(u8, @truncate(n)) | 128);
        try out.append(a, @intCast(n));
        try out.appendSlice(a, o.payload);
    }
}

test "without spatial layers in the operating point, every shown picture is output" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "/still.ivf"));
    const packet = (try demux.next()).?.data;
    var unit: std.ArrayList(u8) = .empty;
    try inLayer(a, &unit, packet, 0);
    try inLayer(a, &unit, packet, 1);
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    try dec.decode(unit.items);
    try testing.expectEqual(0, (try dec.next()).?.spatial_id);
    try testing.expectEqual(1, (try dec.next()).?.spatial_id);
    try testing.expect(try dec.next() == null);
}

test "a temporal delimiter ends a unit even inside one packet" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    const data = try find(&corpus, "svc-L2T2-2.ivf");
    const a = corpus.arena.allocator();
    // The stream as it is, and with its upper layer lost, where units end below the highest layer.
    for ([_]bool{ true, false }) |upper| {
        var separate: std.ArrayList([16]u8) = .empty;
        var joined: std.ArrayList([16]u8) = .empty;
        var all: std.ArrayList(u8) = .empty;
        var demux = try zv.container.Demuxer.init(data);
        var one = zv.Decoder.init(testing.allocator, .{});
        defer one.deinit();
        while (try demux.next()) |p| {
            const from = all.items.len;
            var it: zv.obu.Iterator = .{ .data = p.data };
            var start: usize = 0;
            while (try it.next()) |o| {
                const end = p.data.len - it.data.len;
                if (upper or o.spatial_id == 0) try all.appendSlice(a, p.data[start..end]);
                start = end;
            }
            try one.decode(all.items[from..]);
            while (try one.next()) |pic| try separate.append(a, corpus_mod.sumOf(pic));
        }
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        try dec.decode(all.items);
        while (try dec.next()) |pic| try joined.append(a, corpus_mod.sumOf(pic));
        try testing.expect(separate.items.len > 1);
        try testing.expectEqualSlices([16]u8, separate.items, joined.items);
    }
}

test "headers must end with their trailing bit" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "b8-24-monochrome.ivf"));
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    var tried: usize = 0;
    while (try demux.next()) |p| {
        var it: zv.obu.Iterator = .{ .data = p.data };
        while (try it.next()) |o| if (o.type == .sequence_header) {
            _ = try zv.header.SequenceHeader.parse(o.payload);
            const cut = try a.dupe(u8, o.payload);
            var last = cut.len - 1;
            while (cut[last] == 0) last -= 1;
            cut[last] &= cut[last] - 1;
            try testing.expectError(error.InvalidBitstream, zv.header.SequenceHeader.parse(cut));
        };
        try dec.decode(p.data);
        while (try dec.next()) |_| {}
        for (0..8) |slot| {
            if (!dec.ref_meta[slot].valid or !dec.ref_meta[slot].showable_frame) continue;
            tried += 1;
            var unit = showExisting(.frame_header, @intCast(slot));
            unit[2] &= 0xf0;
            try testing.expectError(error.InvalidBitstream, dec.decode(&unit));
            var padded = showExisting(.frame_header, @intCast(slot)) ++ [_]u8{ 0, 1 };
            padded[1] = 3;
            try testing.expectError(error.InvalidBitstream, dec.decode(&padded));
            try testing.expect(try dec.next() == null);
        }
    }
    try testing.expect(tried > 0);
}

test "streams that libaom refuses are refused, at the same unit" {
    // testdata/refused: length-prefixed temporal units; libaom takes all but the last
    // (tools/check_refused.py asks it again). One stream for each rule in the name.
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try std.Io.Dir.cwd().openDir(io, corpus_mod.testdata, .{});
    defer root.close(io);
    var dir = try root.openDir(io, "refused", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var streams: usize = 0;
    while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".units")) continue;
        errdefer std.debug.print("stream {s}\n", .{e.name});
        streams += 1;
        const data = try dir.readFileAlloc(io, e.name, a, .limited(1 << 20));
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        var at: usize = 0;
        while (at < data.len) {
            const len = std.mem.readInt(u24, data[at..][0..3], .little);
            const unit = data[at + 3 ..][0..len];
            at += 3 + len;
            if (at == data.len) try testing.expectError(error.InvalidBitstream, dec.decode(unit)) else try dec.decode(unit);
            while (try dec.next()) |_| {}
        }
    }
    try testing.expectEqual(28, streams);
}

test "a frame shown by its id must have that id" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    var tried: usize = 0;
    for (corpus.data.items) |data| {
        var demux = try zv.container.Demuxer.init(data);
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        while (try demux.next()) |p| {
            if (p.format != .low_overhead) break;
            try dec.decode(p.data);
            while (try dec.next()) |_| {}
            const seq = dec.seq.?;
            if (!seq.frame_id_numbers_present) break;
            for (0..8) |slot| {
                const m = dec.ref_meta[slot];
                if (!m.valid or !m.showable_frame or m.frame_type == .key) continue;
                tried += 1;
                for ([_]u16{ m.frame_id ^ 1, m.frame_id }) |id| {
                    // show_existing_frame, the slot, display_frame_id, trailing bits.
                    const n = 4 + @as(u6, seq.frame_id_length);
                    const bits = (@as(u32, 8 | @as(u32, @intCast(slot))) << 28) | (@as(u32, id) << @intCast(32 - n)) | (@as(u32, 1) << @intCast(31 - n));
                    var unit = [_]u8{ 3 << 3 | 2, 4 } ++ @as([4]u8, @splat(0));
                    std.mem.writeInt(u32, unit[2..6], bits, .big);
                    if (id == m.frame_id) {
                        try dec.decode(&unit);
                        try testing.expect(try dec.next() != null);
                    } else try testing.expectError(error.InvalidBitstream, dec.decode(&unit));
                    try testing.expect(try dec.next() == null);
                }
            }
        }
    }
    try testing.expect(tried > 0);
}

test "a reference is at most twice as large and at least a sixteenth as large" {
    // Section 5.9.7: 2 * FrameWidth >= RefUpscaledWidth, FrameWidth <= 16 * RefUpscaledWidth, and
    // the same for the height.
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "b8-24-monochrome.ivf"));
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    var tried: usize = 0;
    while (try demux.next()) |p| {
        var it: zv.obu.Iterator = .{ .data = p.data };
        while (try it.next()) |o| if (o.type == .frame and dec.seq != null) {
            var metas = dec.ref_meta;
            var r = zv.bits.BitReader.init(o.payload);
            const h = zv.header.parseFrameHeader(&r, dec.seq.?, &metas, .{}) catch continue; // needs a frame before it in the unit
            if (h.show_existing_frame or h.frame_type != .inter) continue;
            tried += 1;
            const w = h.size.frame_width;
            const v = h.size.frame_height;
            const least = .{ (w + 15) / 16, (v + 15) / 16 };
            for ([_]struct { u32, u32, bool }{
                .{ 2 * w, 2 * v, true },        .{ 2 * w + 1, v, false },          .{ w, 2 * v + 1, false },
                .{ least[0], least[1], true }, .{ least[0] - 1, v, false }, .{ w, least[1] - 1, false },
            }) |c| {
                var changed = dec.ref_meta;
                const size = &changed[h.ref_frame_idx[3]].size;
                size.upscaled_width = c[0];
                size.frame_height = c[1];
                var again = zv.bits.BitReader.init(o.payload);
                if (zv.header.parseFrameHeader(&again, dec.seq.?, &changed, .{})) |_| {
                    try testing.expect(c[2]);
                } else |_| try testing.expect(!c[2]);
            }
        };
        try dec.decode(p.data);
        while (try dec.next()) |_| {}
    }
    try testing.expect(tried > 0);
}

test "the queue holds only pictures nobody took" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "/still.ivf"));
    const packet = (try demux.next()).?.data;
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    try dec.decode(packet);
    for (0..20) |_| {
        // One picture always waits, so the queue never runs empty.
        try dec.decode(packet);
        try testing.expect(try dec.next() != null);
        try testing.expect(dec.queue.items.len <= 2);
    }
}

test "pictures that wait are bounded, each counted once" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "/sb64.ivf"));
    var all: std.ArrayList(u8) = .empty;
    const key = (try demux.next()).?.data;
    for (0..40) |_| try all.appendSlice(a, key);
    const one = 416 * 384 + 256; // a 352x288 picture with its padding, and its entry
    // All 40 are shown and none is taken: the ones that fit come out.
    for ([_]u64{ 5 * one, 5 * one + one - 1, 1 }, [_]usize{ 5, 5, 1 }) |limit, fits| {
        var dec = zv.Decoder.init(testing.allocator, .{ .max_queued_samples = limit });
        defer dec.deinit();
        for (0..2) |_| {
            try testing.expectError(error.QueueFull, dec.decode(all.items));
            // The frame that did not fit was to fill every slot.
            for (dec.ref_meta) |m| try testing.expect(!m.valid);
            var got: usize = 0;
            while (try dec.next()) |_| got += 1;
            try testing.expectEqual(fits, got);
            try testing.expectEqual(0, dec.queued_samples);
        }
        try testing.expectError(error.QueueFull, dec.decode(all.items));
        dec.flush();
        try testing.expectEqual(0, dec.queued_samples);
        try dec.decode(key);
        try testing.expect(try dec.next() != null);
    }
}

test "a frame refused for its size empties the slots it was to fill" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(try find(&corpus, "/sb64.ivf"));
    const key = (try demux.next()).?.data;
    var dec = zv.Decoder.init(testing.allocator, .{});
    defer dec.deinit();
    try dec.decode(key);
    for (dec.ref_meta) |m| try testing.expect(m.valid);
    dec.options.max_frame_samples = 352 * 288 - 1;
    try testing.expectError(error.FrameTooLarge, dec.decode(key));
    for (dec.ref_meta) |m| try testing.expect(!m.valid);
}

test "a lost reference larger than the limit is refused" {
    // testdata/state/lost-reference.units: a 352x288 key frame, then a 344x280 frame that names a
    // reference nobody sent. Its stand-in has the size of the sequence, 352x288.
    const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, corpus_mod.testdata ++ "/state/lost-reference.units", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const key = data[3..][0..std.mem.readInt(u24, data[0..3], .little)];
    const second = data[3 + key.len + 3 ..];
    for ([_]u64{ 352 * 288, 352 * 288 - 1, 344 * 280 }) |limit| {
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        try dec.decode(key);
        dec.options.max_frame_samples = limit;
        const result = dec.decode(second);
        // The size fields were put in by hand, so the tiles after them need not decode.
        try testing.expectEqual(limit < 352 * 288, if (result) |_| false else |err| err == error.FrameTooLarge);
    }
}
