//! Conformance and robustness tests, against the module as a consumer sees it.

const std = @import("std");
const testing = std.testing;
const zv = @import("zig_video");
const fuzz = @import("fuzz.zig");
const corpus_mod = @import("corpus.zig");
const testdata = corpus_mod.testdata;

const io = testing.io;

const Corpus = corpus_mod.Corpus;
const hashPlanes = corpus_mod.hashPlanes;

test "libaom's published vectors, bit-exact for every frame" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    var frames: usize = 0;
    for (corpus.data.items, corpus.names.items, 0..) |data, name, i| {
        errdefer std.debug.print("vector {s}\n", .{name});
        var want = std.mem.tokenizeScalar(u8, try corpus.expected(i), '\n');
        var demux = try zv.container.Demuxer.init(data);
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        while (try demux.next()) |p| {
            try dec.decode(p.data);
            while (try dec.next()) |pic| {
                var h = std.crypto.hash.Md5.init(.{});
                hashPlanes(&h, pic, true);
                const line = want.next() orelse return error.TooManyFrames;
                try testing.expectEqualStrings(line[0..32], &std.fmt.bytesToHex(h.finalResult(), .lower));
                frames += 1;
            }
        }
        try testing.expect(want.next() == null);
    }
    try testing.expectEqual(125, corpus.data.items.len);
    try testing.expectEqual(334, frames);
}

test "streams from three encoders match dav1d's output" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    for (corpus.data.items, corpus.names.items, 0..) |data, name, i| {
        errdefer std.debug.print("stream {s}\n", .{name});
        var demux = try zv.container.Demuxer.init(data);
        var dec = zv.Decoder.init(testing.allocator, .{});
        defer dec.deinit();
        var h = std.crypto.hash.Md5.init(.{});
        while (try demux.next()) |p| {
            switch (p.format) {
                .low_overhead => try dec.decode(p.data),
                .annex_b => try dec.decodeAnnexB(p.data),
            }
            while (try dec.next()) |pic| hashPlanes(&h, pic, false);
        }
        try testing.expectEqualStrings((try corpus.expected(i))[0..32], &std.fmt.bytesToHex(h.finalResult(), .lower));
    }
    try testing.expectEqual(55, corpus.data.items.len);
}

test "operating points and spatial layers of a scalable stream match dav1d" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    const data = for (corpus.data.items, corpus.names.items) |d, n| {
        if (std.mem.endsWith(u8, n, "svc-L2T2-2.ivf")) break d;
    } else return error.MissingVector;
    // dav1d 1.5.5: --oppoint N --alllayers 0, then --alllayers 1; MD5 of its raw output.
    const want = [4][2]*const [32]u8{
        .{ "4d86bc8f55bae0ac0e688fb7fa2fe741", "19a96386a3a061f64d52fea9f3906258" },
        .{ "30f5b24f8aa7a8be78a9366ddb2b18d3", "6f583ab02505c0fb03271c631c0a1fe1" },
        .{ "8443d3cacdcee6b7ee3d699013845525", "8443d3cacdcee6b7ee3d699013845525" },
        .{ "c1b34078caaef0689157151890f5a656", "c1b34078caaef0689157151890f5a656" },
    };
    for (want, 0..) |row, op| for (row, [_]bool{ false, true }) |md5, all| {
        var demux = try zv.container.Demuxer.init(data);
        var dec = zv.Decoder.init(testing.allocator, .{ .operating_point = @intCast(op), .all_layers = all });
        defer dec.deinit();
        var h = std.crypto.hash.Md5.init(.{});
        while (try demux.next()) |p| {
            try dec.decode(p.data);
            while (try dec.next()) |pic| hashPlanes(&h, pic, false);
        }
        try testing.expectEqualStrings(md5, &std.fmt.bytesToHex(h.finalResult(), .lower));
    };
}

test "damaged streams: errors, never a crash or a leak" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    // Small streams only, so that many cases fit in a few seconds; the `fuzz` program runs longer.
    var seeds: std.ArrayList([]const u8) = .empty;
    for (corpus.data.items) |d| if (d.len < 20_000) try seeds.append(corpus.arena.allocator(), d);
    var stats: fuzz.Stats = .{};
    for (0..600) |n| try fuzz.runCase(testing.allocator, seeds.items, 1, n, &stats);
    try testing.expect(stats.refused > 0 and stats.pictures > 0);
}

test "every allocation failure is reported and leaks nothing" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    const run = struct {
        fn run(gpa: std.mem.Allocator, data: []const u8) !void {
            var demux = try zv.container.Demuxer.init(data);
            var dec = zv.Decoder.init(gpa, .{});
            defer dec.deinit();
            while (try demux.next()) |p| {
                try dec.decode(p.data);
                while (try dec.next()) |_| {}
            }
        }
    }.run;
    for (corpus.data.items, corpus.names.items) |data, name| {
        const small = std.mem.endsWith(u8, name, "size-16x18.ivf");
        const grain = std.mem.endsWith(u8, name, "b8-23-film_grain-50.ivf");
        if (small) try testing.checkAllAllocationFailures(testing.allocator, run, .{data});
        if (grain) for ([_]usize{ 20, 60, 100, 101, 102, 103, 150 }) |n| {
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = n });
            run(failing.allocator(), data) catch |err| try testing.expectEqual(error.OutOfMemory, err);
        };
    }
}

test "frame size limit is enforced before allocating" {
    var corpus = try Corpus.load("libaom");
    defer corpus.arena.deinit();
    var demux = try zv.container.Demuxer.init(corpus.data.items[0]);
    var dec = zv.Decoder.init(testing.allocator, .{ .max_frame_samples = 16 });
    defer dec.deinit();
    try testing.expectError(error.FrameTooLarge, dec.decode((try demux.next()).?.data));
}

test "containers written by ffmpeg give ffprobe's packets" {
    var corpus = try Corpus.load("containers");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    var original: ?[16]u8 = null;
    for (corpus.data.items, corpus.names.items) |data, name| {
        errdefer std.debug.print("file {s}\n", .{name});
        const path = try std.fmt.allocPrint(a, "{s}/{s}.packets", .{ testdata, name });
        var want = std.mem.tokenizeScalar(u8, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16)), '\n');
        var demux = try zv.container.Demuxer.init(data);
        var h = std.crypto.hash.Md5.init(.{});
        while (try demux.next()) |p| {
            var buf: [64]u8 = undefined;
            try testing.expectEqualStrings(want.next().?, try std.fmt.bufPrint(&buf, "{d},{d}", .{ p.pts, p.data.len }));
            h.update(p.data);
        }
        try testing.expect(want.next() == null);
        try testing.expectEqual(352, demux.info().width);
        try testing.expectEqual(288, demux.info().height);
        try testing.expect(demux.info().config_obus.len > 0);
        // The same stream was put in every container, so the payloads agree too.
        const digest = h.finalResult();
        if (original) |o| try testing.expectEqualSlices(u8, &o, &digest) else original = digest;
    }
    try testing.expectEqual(7, corpus.data.items.len);
}

test "damaged containers: errors, never a crash" {
    var corpus = try Corpus.load("containers");
    defer corpus.arena.deinit();
    var prng = std.Random.DefaultPrng.init(11);
    const rand = prng.random();
    for (0..20_000) |i| {
        const src = corpus.data.items[i % corpus.data.items.len];
        const copy = try testing.allocator.dupe(u8, src);
        defer testing.allocator.free(copy);
        var demux = zv.container.Demuxer.init(fuzz.mutate(rand, copy, src)) catch continue;
        // Walking the tables is bounded by the file, so a cap here would only hide a hang.
        while (demux.next() catch null) |p| std.mem.doNotOptimizeAway(p.data.len);
    }
}

test "a pool of threads gives the same pictures as one" {
    var corpus = try Corpus.load("cross");
    defer corpus.arena.deinit();
    var pool = zv.IoExecutor.init(io, 4);
    for (corpus.data.items, corpus.names.items, 0..) |data, name, i| {
        // Several tiles, all loop filters, superres.
        const picked = for ([_][]const u8{ "tiles.ivf", "tile-groups.ivf", "restoration.ivf", "superres-random.ivf" }) |k| {
            if (std.mem.endsWith(u8, name, k)) break true;
        } else false;
        if (!picked) continue;
        for (0..3) |_| {
            var demux = try zv.container.Demuxer.init(data);
            var dec = zv.Decoder.init(testing.allocator, .{ .executor = pool.executor() });
            defer dec.deinit();
            var h = std.crypto.hash.Md5.init(.{});
            while (try demux.next()) |p| {
                try dec.decode(p.data);
                while (try dec.next()) |pic| hashPlanes(&h, pic, false);
            }
            try testing.expectEqualStrings((try corpus.expected(i))[0..32], &std.fmt.bytesToHex(h.finalResult(), .lower));
        }
    }
}

test "a second track fragment without a base for its data is refused, not misread" {
    var corpus = try Corpus.load("containers");
    defer corpus.arena.deinit();
    const a = corpus.arena.allocator();
    const file = for (corpus.data.items, corpus.names.items) |d, n| {
        if (std.mem.endsWith(u8, n, "sample.frag.mp4")) break d;
    } else return error.MissingVector;
    const at = struct {
        fn at(data: []const u8, name: []const u8) usize {
            return std.mem.indexOf(u8, data, name).? - 4;
        }
    }.at;
    // Another track's traf goes in before the first one, and offsets make room for it.
    const other = [_]u8{ 0, 0, 0, 24 } ++ "traf" ++ [_]u8{ 0, 0, 0, 16 } ++ "tfhd" ++ [_]u8{ 0, 2, 0, 0, 0, 0, 0, 99 };
    const copy = try a.dupe(u8, file);
    for ([_]usize{ at(copy, "moof"), at(copy, "trun") + 16 }) |pos| {
        const p = copy[pos..][0..4];
        std.mem.writeInt(u32, p, std.mem.readInt(u32, p, .big) + @as(u32, other.len), .big);
    }
    const traf = at(copy, "traf");
    for ([_]bool{ true, false }) |base_is_moof| {
        if (!base_is_moof) copy[at(copy, "tfhd") + 9] &= ~@as(u8, 2);
        const two = try std.mem.concat(a, u8, &.{ copy[0..traf], other[0..], copy[traf..] });
        var demux = try zv.container.Demuxer.init(two);
        if (!base_is_moof) {
            try testing.expectError(error.Unsupported, demux.next());
            continue;
        }
        var original = try zv.container.Demuxer.init(file);
        while (try original.next()) |want| {
            const got = (try demux.next()).?;
            try testing.expectEqual(want.pts, got.pts);
            try testing.expectEqualSlices(u8, want.data, got.data);
        }
        try testing.expect(try demux.next() == null);
    }
}
