//! zfw_xdp print RULES INTERFACE [all]        the XDP program for a zfirewall rule file
//! zfw_xdp attach RULES INTERFACE [all]       puts it there until the process ends (Linux, root)
//! zfw_xdp compare SECONDS SEED [kernel]      random rules and packets: zfirewall, interpreter
//!                                            and, with root, the running kernel

const std = @import("std");
const builtin = @import("builtin");
const ebpf = @import("zig_ebpf");
const zfw = @import("zfirewall");
const xdp_rules = @import("xdp_rules.zig");
const comparison = @import("comparison.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var args = init.minimal.args.iterate();
    _ = args.next();
    const what = args.next() orelse return usage();
    const first = args.next() orelse return usage();
    const second = args.next() orelse return usage();
    const third = args.next();
    if (std.mem.eql(u8, what, "compare")) {
        const seconds = std.fmt.parseInt(u32, first, 10) catch return usage();
        const seed = std.fmt.parseInt(u64, second, 10) catch return usage();
        const start = std.Io.Clock.awake.now(init.io);
        var c = try comparison.Comparison.init(gpa, seed, third != null);
        defer c.deinit();
        while (start.untilNow(init.io, .awake).toSeconds() < seconds) try c.round();
        c.tally.print();
        return if (c.tally.wrong == 0) 0 else 1;
    }
    const attach = std.mem.eql(u8, what, "attach");
    if (!attach and !std.mem.eql(u8, what, "print")) return usage();

    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, first, gpa, .limited(zfw.lang.max_source));
    defer gpa.free(text);
    const table = try gpa.create(zfw.Table);
    defer gpa.destroy(table);
    var report: zfw.Report = undefined;
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    zfw.compile(text, table, &report) catch {
        try zfw.describe.writeProblem(first, text, &report, &out.interface);
        try out.interface.flush();
        return 1;
    };
    var b: ebpf.Builder = .init(gpa);
    defer b.deinit();
    try xdp_rules.translate(&b, table, .{ .interface = zfw.Iface.init(second) orelse return usage(), .all = third != null });
    const code = try b.finish();
    if (!attach) {
        try ebpf.disasm.write(&out.interface, code, .{});
        try out.interface.flush();
        return 0;
    }
    if (builtin.os.tag != .linux) {
        std.debug.print("only Linux has XDP\n", .{});
        return 1;
    } else {
        const l = ebpf.linux;
        // SIOCGIFINDEX
        var request: [40]u8 align(4) = @splat(0);
        @memcpy(request[0..second.len], second);
        const s = try l.sys(std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0));
        _ = try l.sys(std.os.linux.ioctl(@intCast(s), 0x8933, @intFromPtr(&request)));
        const index = std.mem.readInt(u32, request[16..20], .little);
        var buf: [1 << 16]u8 = undefined;
        var log: l.Log = .{ .buf = &buf };
        const p = l.Prog.load(gpa, code, &.{}, .{ .type = .xdp, .attach_type = 37, .name = "zfw_xdp" }, &log) catch |e| {
            std.debug.print("{t}\n{s}", .{ e, log.text() });
            return 1;
        };
        const link = try ebpf.attach.xdp(p, index, .any);
        defer link.close();
        std.debug.print("attached to {s}; ends with this process\n", .{second});
        while (true) _ = std.os.linux.pause();
    }
}

fn usage() u8 {
    std.debug.print("usage: zfw_xdp print|attach RULES INTERFACE [all]\n       zfw_xdp compare SECONDS SEED [kernel]\n", .{});
    return 2;
}
