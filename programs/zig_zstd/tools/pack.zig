//! Encodes files at some levels, checks them with the decoder and says how large they
//! are and how long it took:  pack [--long] [--in-pieces] [-o DIR] LEVEL[,LEVEL...] FILE...

const std = @import("std");
const zstd = @import("zstd");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var i: usize = 1;
    var options: zstd.Encoder.Options = .{};
    var pieces = false;
    var dir: ?[]const u8 = null;
    while (args[i][0] == '-' and !std.ascii.isDigit(args[i][1])) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--long")) options.long = true;
        if (std.mem.eql(u8, args[i], "--in-pieces")) pieces = true;
        if (std.mem.eql(u8, args[i], "-o")) {
            i += 1;
            dir = args[i];
        }
    }
    var levels = std.mem.tokenizeScalar(u8, args[i], ',');
    while (levels.next()) |l| {
        options.level = try std.fmt.parseInt(i32, l, 10);
        var sum: [2]usize = .{ 0, 0 };
        var time: [2]i96 = .{ 0, 0 };
        for (args[i + 1 ..]) |name| {
            const plain = try std.Io.Dir.cwd().readFileAlloc(io, name, gpa, .unlimited);
            defer gpa.free(plain);
            var e: zstd.Encoder = try .init(gpa, options);
            defer e.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            try out.ensureTotalCapacity(gpa, zstd.Encoder.bound(plain.len));
            const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (pieces) {
                var from: usize = 0;
                while (true) {
                    const n = @min(plain.len - from, 100_000);
                    const s = try e.encode(plain[from..][0..n], out.unusedCapacitySlice(), if (from + n == plain.len) .end else .run);
                    from += s.in;
                    out.items.len += s.out;
                    if (s.done and from == plain.len) break;
                }
            } else try e.encodeAll(plain, &out);
            const middle = std.Io.Timestamp.now(io, .awake).nanoseconds;
            const back = try zstd.decompressAlloc(gpa, out.items, plain.len, .{ .window_max = 1 << 31 });
            defer gpa.free(back);
            time[1] += std.Io.Timestamp.now(io, .awake).nanoseconds - middle;
            time[0] += middle - start;
            if (!std.mem.eql(u8, plain, back)) return error.Different;
            sum[0] += plain.len;
            sum[1] += out.items.len;
            if (dir) |d| {
                const path = try std.fmt.allocPrint(gpa, "{s}/{s}.{s}.zst", .{ d, std.fs.path.basename(name), l });
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
            }
        }
        std.debug.print("{s}: {d} -> {d} ({d:.3}), {d} MB/s\n", .{ l, sum[0], sum[1], @as(f64, @floatFromInt(sum[0])) / @as(f64, @floatFromInt(sum[1])), @divTrunc(@as(i96, @intCast(sum[0])) * 1000, time[0]) });
    }
}
