//! fuzz SECONDS SEED FILE...: damages the files and reads them, with every buffer beside
//! pages that fault. Prints the seed of the round before it, so that a crash can be repeated:
//! fuzz 0 SEED FILE... does that round alone.

const std = @import("std");
const parquet = @import("parquet");
const exercise = @import("exercise");
const guard = @import("guard");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) return error.Usage;
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var seed = try std.fmt.parseInt(u64, args[2], 10);
    const files = try arena.alloc([]const u8, args.len - 3);
    for (files, args[3..]) |*f, a| f.* = try std.Io.Dir.cwd().readFileAlloc(init.io, a, arena, .limited(64 << 20));
    const start = std.Io.Clock.awake.now(init.io);
    var rounds: u64 = 0;
    var good: u64 = 0;
    var written: u64 = 0;
    // What the last round was, where a debugger or a core file can find it.
    const status = try std.Io.Dir.cwd().createFile(init.io, try std.fmt.allocPrint(arena, "fuzz-{d}.seed", .{seed}), .{});
    while (true) : (seed +%= 1_000_003) {
        var line: [32]u8 = undefined;
        try status.writePositionalAll(init.io, try std.fmt.bufPrint(&line, "{d: <24}\n", .{seed}), 0);
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        const a = if (r.boolean()) guard.Place.end.allocator() else guard.Place.start.allocator();
        const all = try a.dupe(u8, files[r.uintLessThan(usize, files.len)]);
        defer a.free(all);
        const b = exercise.damage(r, all);
        const o: exercise.Options = .{ .reader = r.boolean(), .most = 300, .row_max = 1 << 16, .column = .{
            .batch = r.intRangeAtMost(u32, 1, 200),
            .page_max = 1 << 20,
            .checksums = false,
            .strings = r.uintLessThan(usize, 1000),
            .read_ahead = r.uintLessThan(usize, 5000),
        } };
        if (!std.mem.startsWith(u8, all, "PAR1")) {
            if (exercise.arrowRows(a, b, o)) |_| {
                good += 1;
                if (try againArrow(r, a, b)) written += 1;
            } else |e| if (e == error.CheckerMissed) return e;
        } else if (exercise.rows(a, b, o)) |_| {
            good += 1;
            if (try again(r, a, b, o)) written += 1;
        } else |_| {}
        if (std.mem.startsWith(u8, all, "PAR1")) _ = exercise.columns(a, b, o) catch {};
        rounds += 1;
        if (rounds % 16 == 0 or seconds == 0) if (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() >= seconds) break;
    }
    std.debug.print("{d} rounds, {d} files still read to the end, {d} of them written anew\n", .{ rounds, good, written });
}

/// What can be read to its end can be written, and then says the same.
fn again(r: std.Random, a: std.mem.Allocator, b: []const u8, o: exercise.Options) !bool {
    const options = writing(r);
    if (try entries(a, b) > 20_000) return false;
    const want = exercise.rows(a, b, .{ .column = o.column, .row_max = o.row_max }) catch return false;
    const new = try exercise.rewrite(a, b, options, o.column);
    defer a.free(new);
    if (!std.mem.eql(u8, &want, &try exercise.rows(a, new, .{}))) return error.OtherRows;
    _ = try exercise.claims(a, new);
    return true;
}

fn againArrow(r: std.Random, a: std.mem.Allocator, b: []const u8) !bool {
    // A few bytes can say that there are any number of rows, of nulls or in one run.
    const some: exercise.Options = .{ .most = 2000, .row_max = 1 << 16 };
    const want = exercise.arrowRows(a, b, some) catch return false;
    const new = exercise.arrowRewrite(a, b, .{
        .format = r.enumValue(@FieldType(parquet.ipc.Writer.Options, "format")),
        .codec = r.enumValue(parquet.ipc.Writer.Codec),
    }) catch |e| if (e == error.DictionaryReplaced) return false else return e;
    defer a.free(new);
    if (!std.mem.eql(u8, &want, &try exercise.arrowRows(a, new, some))) return error.OtherRows;
    return true;
}

fn entries(a: std.mem.Allocator, b: []const u8) !u64 {
    const source: parquet.Source = .memory(b);
    var file: parquet.File = try .open(a, &source, .{});
    defer file.deinit();
    var n: u64 = 0;
    for (file.meta.row_groups) |g| {
        n +|= @intCast(@max(0, g.num_rows));
        for (g.columns) |c| if (c.meta_data) |m| {
            n +|= @intCast(@max(0, m.num_values));
        };
    }
    return n;
}

fn writing(r: std.Random) parquet.Writer.Options {
    const codecs = [_]parquet.format.Codec{ .uncompressed, .snappy, .lz4_raw, .zstd };
    return .{
        .column = .{
            .encoding = r.enumValue(parquet.Writer.Encoding),
            .codec = codecs[r.uintLessThan(usize, codecs.len)],
            .bloom = if (r.boolean()) r.uintAtMost(u32, 500) else null,
        },
        .level = r.intRangeAtMost(i32, 1, 4),
        .page_version = if (r.boolean()) .v1 else .v2,
        .page_size = r.uintAtMost(usize, 3000),
        .page_rows = r.intRangeAtMost(u32, 1, 500),
        .dictionary_max = r.uintAtMost(usize, 3000),
        .checksums = r.boolean(),
        .index = r.boolean(),
        .bound_max = r.uintAtMost(usize, 20),
    };
}
