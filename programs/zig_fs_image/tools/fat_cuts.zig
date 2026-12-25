//! `fat-cuts DIR SEED STEPS`: random changes to FAT volumes; writes some of the disks that a
//! power cut could leave to DIR, for tools/anchors_fat.py to show to fsck.fat. Beside each lies
//! a list of the files that were not being changed, with their CRC-32.

const std = @import("std");
const model = @import("fat_model");

const Out = struct {
    io: std.Io,
    dir: std.Io.Dir,
    n: u32 = 0,
    gpa: std.mem.Allocator,

    fn keep(ctx: *anyopaque, image: []const u8, whole: []const model.File) anyerror!void {
        const o: *Out = @ptrCast(@alignCast(ctx));
        var name: [32]u8 = undefined;
        try o.dir.writeFile(o.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{d:0>5}.img", .{o.n}), .data = image });
        var text: std.Io.Writer.Allocating = .init(o.gpa);
        defer text.deinit();
        var js: std.json.Stringify = .{ .writer = &text.writer };
        try js.beginObject();
        for (whole) |f| {
            try js.objectField(f.path);
            try js.write(std.hash.Crc32.hash(f.data));
        }
        try js.endObject();
        try o.dir.writeFile(o.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{d:0>5}.json", .{o.n}), .data = text.written() });
        o.n += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    const steps = try std.fmt.parseInt(u32, args[3], 10);
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    var out: Out = .{ .io = init.io, .dir = dir, .gpa = init.gpa };
    var stats: model.Stats = .{};
    for (model.setups, 0..) |s, i| try model.run(init.gpa, .{ .size = s.size, .options = s.options, .seed = seed + i, .steps = steps, .keep = Out.keep, .ctx = &out }, &stats);
    std.debug.print("{d} steps, {d} refused, {d} power cuts, {d} disks written\n", .{ stats.steps, stats.refused, stats.cuts, out.n });
}
