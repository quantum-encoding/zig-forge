//! Refers to all of the library, so that building this for a target without an operating
//! system generates its code.

const std = @import("std");
const zdbg = @import("root.zig");

export fn zdbg_describe(file: [*]const u8, len: usize, pc: u64, heap: [*]u8, heap_len: usize, out: [*]u8, out_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(heap[0..heap_len]);
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    describe(fixed.allocator(), file[0..len], pc, &w) catch return 0;
    return w.end;
}

fn describe(gpa: std.mem.Allocator, file: []const u8, pc: u64, w: *std.Io.Writer) !void {
    var im = try zdbg.parse(gpa, file, null);
    var s: zdbg.Symbolizer = try .init(gpa, gpa, im, im, .{ .unpacked_max = 1 << 28 });
    defer s.deinit();
    const r = try s.lookup(pc, gpa);
    for (r.locations) |l| try w.print("{s} {f}:{d}\n", .{ if (l.function) |f| f.name else "?", l.file orelse zdbg.line.Path{}, l.line });
    const modules = [_]zdbg.unwind.Module{try .init(gpa, gpa, &im, &im, 0)};
    var regs: zdbg.machine.Registers = .{ .arch = im.arch };
    regs.set(zdbg.machine.pcNumber(im.arch), pc);
    var walk: zdbg.unwind.Walker = .init(&modules, .{ .ctx = &im, .readFn = struct {
        fn read(ctx: *anyopaque, addr: u64, b: []u8) bool {
            const x: *const zdbg.Image = @ptrCast(@alignCast(ctx));
            return x.memory(addr, b);
        }
    }.read }, regs);
    while (walk.next()) |f| try w.print("{x}\n", .{f.registers.pc()});
}
