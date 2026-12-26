//! Prints how the frame at each address is undone: rows FILE [compact] < ADDRESSES
//! With "compact" only by Mach-O's compact unwind information.
//! For tools/compare-unwind.py.

const std = @import("std");
const zdbg = @import("zdbg");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    const im = try zdbg.parse(arena, file, null);
    var m: zdbg.unwind.Module = try .init(arena, init.gpa, &im, &im, 0);
    if (args.len > 2) m.eh_frame = null;
    const names = zdbg.machine.registerNames(im.arch);
    var buffer: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &stdout.interface;
    var in_buffer: [65536]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &in_buffer);
    while (try stdin.interface.takeDelimiter('\n')) |l| {
        const row = m.rowAt(try std.fmt.parseInt(u64, l, 16)) orelse {
            try w.print("{s} none\n", .{l});
            continue;
        };
        try w.print("{s} ", .{l});
        try row.describe(w, names);
        try w.writeByte('\n');
    }
    try w.flush();
    return 0;
}
