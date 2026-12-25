//! What this library makes of header images, for tools/differential.py to hold against
//! libcryptsetup. Reads lines "<image path> <passphrase> <0|1: try to unlock>" and answers each:
//! "refused <error>", or "loaded <copy> <sequence> <data offset or -> <slot or error or -> <key>".
//! It prints volume keys, so it is a test tool only and is not installed by default.
const std = @import("std");
const luks = @import("zig_luks");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    while (try in.interface.takeDelimiter('\n')) |line| {
        try answer(init.gpa, io, line, &out.interface);
        try out.interface.flush();
    }
}

fn answer(gpa: std.mem.Allocator, io: std.Io, line: []const u8, w: *std.Io.Writer) !void {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const image = try std.Io.Dir.cwd().readFileAlloc(io, it.next().?, gpa, .limited(64 << 20));
    defer gpa.free(image);
    const passphrase = it.next().?;
    const unlock = std.mem.eql(u8, it.next().?, "1");
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = luks.Volume.open(.{ .gpa = gpa }, memory.storage()) catch |err| return w.print("refused {t}\n", .{err});
    defer v.deinit();
    try w.print("loaded {t} {d} ", .{ v.redundancy, v.binary.seqid });
    if (v.layout()) |l| try w.print("{d} ", .{l.offset}) else |_| try w.writeAll("- ");
    if (!unlock) return w.writeAll("- -\n");
    var key: luks.SecretKey = .{};
    defer key.wipe();
    if (v.unlock(passphrase, null, &key)) |slot| try w.print("{d} {x}\n", .{ slot, key.slice() }) else |err| try w.print("{t} -\n", .{err});
}
