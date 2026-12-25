//! Print the device tree of a machine with 1 GiB and 2 processors, for tools/check_fdt.py.

const std = @import("std");
const vmm = @import("zig_vmm");

pub fn main(init: std.process.Init) !void {
    var buf: [64 << 10]u8 = undefined;
    const seed: [64]u8 = @splat(7);
    const tree = try vmm.fdt.machine(&buf, .{ .memory = 1 << 30, .cpus = 2, .cmdline = "a=\"b c\"", .initrd = .{ 0x5000_0000, 0x5000_1234 }, .seed = &seed });
    try std.Io.File.stdout().writeStreamingAll(init.io, tree);
}
