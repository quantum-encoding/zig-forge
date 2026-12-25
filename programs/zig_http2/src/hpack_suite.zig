//! Runs a whole checkout of http2jp/hpack-test-case, which is too big to vendor (69 MB).
//!
//!     zig build hpack-suite -- <hpack-test-case>
//!         decode every story of every encoder in it; print counts; exit 1 on any mismatch
//!     zig build hpack-suite -- --encode <hpack-test-case>/raw-data <out dir>
//!         encode the raw stories and write them in the suite's format, for another
//!         implementation to decode (tools/check_encoder.py)

const std = @import("std");
const http2 = @import("http2");
const story = @import("hpack_story.zig");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    if (args.len == 4 and std.mem.eql(u8, args[1], "--encode")) return encodeAll(init, args[2], args[3], out);
    if (args.len != 2) {
        try out.writeAll("usage: hpack-suite <hpack-test-case> | --encode <raw-data> <out dir>\n");
        return 2;
    }
    return decodeAll(init, args[1], out);
}

const max_file: Io.Limit = .limited(64 << 20);

fn decodeAll(init: std.process.Init, path: []const u8, out: *Io.Writer) !u8 {
    const io = init.io;
    var root = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer root.close(io);
    var dirs = root.iterate();
    var files: usize = 0;
    var failed: usize = 0;
    var total: story.Stats = .{};
    while (try dirs.next(io)) |d| {
        if (d.kind != .directory or d.name[0] == '.') continue;
        if (std.mem.eql(u8, d.name, "raw-data") or std.mem.eql(u8, d.name, "util")) continue;
        var dir = try root.openDir(io, d.name, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var here: story.Stats = .{};
        var n: usize = 0;
        while (try it.next(io)) |f| {
            if (!std.mem.endsWith(u8, f.name, ".json")) continue;
            const json = try dir.readFileAlloc(io, f.name, init.gpa, max_file);
            defer init.gpa.free(json);
            n += 1;
            const s = story.check(init.gpa, json) catch |e| {
                try out.print("FAIL {s}/{s}: {t}\n", .{ d.name, f.name, e });
                failed += 1;
                continue;
            };
            here.cases += s.cases;
            here.fields += s.fields;
        }
        try out.print("{s}: {d} stories, {d} blocks, {d} fields\n", .{ d.name, n, here.cases, here.fields });
        files += n;
        total.cases += here.cases;
        total.fields += here.fields;
    }
    try out.print("total: {d} stories, {d} failed, {d} blocks, {d} fields\n", .{ files, failed, total.cases, total.fields });
    return @intFromBool(failed != 0 or files == 0);
}

const OutCase = struct { seqno: usize, wire: []const u8, headers: []const std.json.ArrayHashMap([]const u8) };

/// The raw stories have no `wire`.
const RawStory = struct {
    cases: []const struct { headers: []const std.json.ArrayHashMap([]const u8) },
};

fn encodeAll(init: std.process.Init, raw: []const u8, out_path: []const u8, out: *Io.Writer) !u8 {
    const io = init.io;
    var in_dir = try Io.Dir.cwd().openDir(io, raw, .{ .iterate = true });
    defer in_dir.close(io);
    try Io.Dir.cwd().createDirPath(io, out_path);
    var out_dir = try Io.Dir.cwd().openDir(io, out_path, .{});
    defer out_dir.close(io);
    var it = in_dir.iterate();
    var files: usize = 0;
    var octets: usize = 0;
    while (try it.next(io)) |f| {
        if (!std.mem.endsWith(u8, f.name, ".json")) continue;
        var arena_state = std.heap.ArenaAllocator.init(init.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const json = try in_dir.readFileAlloc(io, f.name, arena, max_file);
        const s = try std.json.parseFromSliceLeaky(RawStory, arena, json, .{ .ignore_unknown_fields = true });
        var encoder = try http2.hpack.Encoder.init(arena, http2.hpack.default_table_size);
        const cases = try arena.alloc(OutCase, s.cases.len);
        for (cases, s.cases, 0..) |*o, c, i| {
            const fields = try story.fieldsOf(arena, .{ .wire = "", .headers = c.headers });
            const buf = try arena.alloc(u8, http2.hpack.Encoder.maxEncodedLen(fields));
            const wire = try encoder.encode(fields, buf);
            octets += wire.len;
            o.* = .{ .seqno = i, .wire = try std.fmt.allocPrint(arena, "{x}", .{wire}), .headers = c.headers };
        }
        const text = try std.json.Stringify.valueAlloc(arena, .{ .description = "zig_http2", .cases = cases }, .{});
        try out_dir.writeFile(io, .{ .sub_path = f.name, .data = text });
        files += 1;
    }
    try out.print("encoded {d} stories, {d} octets of header blocks\n", .{ files, octets });
    return @intFromBool(files == 0);
}
