const std = @import("std");
const check = @import("testing/hid_check.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: zig build recordings -Drecordings=FILE\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.gpa, .limited(1 << 30));
    defer init.gpa.free(text);
    var diag: std.ArrayList(u8) = .empty;
    defer diag.deinit(init.gpa);
    const t = check.check(init.gpa, text, &diag) catch |e| {
        std.debug.print("{s}\n{t}\n", .{ diag.items, e });
        std.process.exit(1);
    };
    std.debug.print("{d} descriptors, {d} reports, {d} values equal; {d} named keys right; {d} reports hid-tools cannot judge\n", .{ t.descriptors, t.reports, t.values, t.named_keys, t.uncompared });
}
