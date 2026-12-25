//! Compare this library's verdict on header images with cryptsetup's own test expectations.
//!
//!     luks-corpus <directory> <expectations>
//!
//! Each line of the expectations file is "<image> R" (must load, repaired or not) or
//! "<image> F" (must be refused). Exit status 1 when any verdict differs.
const std = @import("std");
const luks = @import("zig_luks");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) std.process.fatal("usage: luks-corpus <directory> <expectations>", .{});
    var dir = try std.Io.Dir.cwd().openDir(io, args[1], .{});
    defer dir.close(io);
    const list = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(1 << 20));
    defer gpa.free(list);

    var agreed: usize = 0;
    var differed: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const name = it.next() orelse continue;
        const want_ok = std.mem.eql(u8, it.next() orelse "", "R");
        const image = try dir.readFileAlloc(io, name, gpa, .limited(64 << 20));
        defer gpa.free(image);
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var verdict: []const u8 = "loaded";
        var ok = false;
        if (luks.Volume.open(.{ .gpa = gpa }, memory.storage())) |opened| {
            var v = opened;
            v.deinit();
            ok = true;
        } else |err| verdict = @errorName(err);
        if (ok == want_ok) agreed += 1 else {
            differed += 1;
            std.debug.print("differs: {s}: cryptsetup expects {s}, here {s}\n", .{ name, if (want_ok) "load" else "refusal", verdict });
        }
    }
    std.debug.print("{d} verdicts agree, {d} differ\n", .{ agreed, differed });
    if (differed != 0 or agreed == 0) std.process.exit(1);
}
