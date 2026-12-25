//! Conformance and robustness tests, against the module as a consumer sees it.

const std = @import("std");
const testing = std.testing;
const zv = @import("zig_video");
const fuzz = @import("fuzz.zig");
/// Relative to the package root, where build.zig runs the tests.
const testdata = "testdata";

const io = testing.io;

const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    names: std.ArrayList([]const u8) = .empty,
    data: std.ArrayList([]const u8) = .empty,

    /// Every stream in testdata/`sub`.
    fn load(sub: []const u8) !Corpus {
        var self: Corpus = .{ .arena = .init(testing.allocator) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var root = try std.Io.Dir.cwd().openDir(io, testdata, .{});
        defer root.close(io);
        var dir = try root.openDir(io, sub, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            const ext = std.fs.path.extension(e.name);
            const known = for ([_][]const u8{ ".ivf", ".mkv", ".webm", ".mp4", ".obu" }) |k| {
                if (std.mem.eql(u8, ext, k)) break true;
            } else false;
            if (!known) continue;
            try self.names.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ sub, e.name }));
            try self.data.append(a, try dir.readFileAlloc(io, e.name, a, .limited(1 << 24)));
        }
        return self;
    }

    /// The hashes in the .md5 file beside stream `i`.
    fn expected(self: *Corpus, i: usize) ![]const u8 {
        const a = self.arena.allocator();
        const path = try std.fmt.allocPrint(a, "{s}/{s}.md5", .{ testdata, self.names.items[i] });
        return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    }
};

fn hashPlanes(h: *std.crypto.hash.Md5, pic: zv.Output, neutral_chroma: bool) void {
    const c = pic.color;
    const planes: usize = if (c.mono_chrome and !neutral_chroma) 1 else 3;
    for (0..planes) |i| {
        const absent = i > 0 and c.mono_chrome;
        const sx: u1 = if (i > 0) c.subsampling_x else 0;
        const sy: u1 = if (i > 0) c.subsampling_y else 0;
        for (0..(@as(usize, pic.height) + sy) >> sy) |y| for (0..(@as(usize, pic.width) + sx) >> sx) |x| {
            const v = if (absent) @as(u16, 1) << (c.bit_depth - 1) else pic.planes[i].row(y)[x];
            if (c.bit_depth == 8) h.update(&.{@intCast(v)}) else h.update(std.mem.asBytes(&std.mem.nativeToLittle(u16, v)));
        };
    }
}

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
    try testing.expectEqual(53, corpus.data.items.len);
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
