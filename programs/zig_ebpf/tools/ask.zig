//! ask < CASES: loads programs into the running kernel and prints what it says (Linux, root).
//! Each line is "xdp" or "other", a tab, and a program as text; map 0 is an array of 8-byte
//! values. The answer is "accepted" or "refused", a tab, and the last line of the verifier's
//! log that is not about statistics.

const std = @import("std");
const ebpf = @import("zig_ebpf");
const l = ebpf.linux;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var buffer: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &buffer);
    const map: l.Map = try .create(.{ .type = .array, .key_size = 4, .value_size = 8, .max_entries = 1 });
    defer map.close();
    const room = try gpa.alloc(u8, 1 << 18);
    defer gpa.free(room);
    while (try in.interface.takeDelimiter('\n')) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.BadCase;
        var report: ebpf.Report = .{};
        var p = ebpf.assemble(gpa, line[tab + 1 ..], &report) catch |e| {
            std.debug.print("{s}: {s}\n", .{ line, report.problem.text() });
            return e;
        };
        defer p.deinit(gpa);
        const xdp = std.mem.eql(u8, line[0..tab], "xdp");
        var log: l.Log = .{ .buf = room };
        const prog = l.Prog.load(gpa, p.insns, &.{map.fd}, .{
            .type = if (xdp) .xdp else .tracepoint,
            .attach_type = if (xdp) 37 else 0,
            .license = "GPL",
        }, &log) catch |e| {
            var last: []const u8 = @errorName(e);
            var lines = std.mem.tokenizeScalar(u8, log.text(), '\n');
            while (lines.next()) |x| {
                if (!std.mem.startsWith(u8, x, "processed ") and !std.mem.startsWith(u8, x, "verification time")) last = x;
            }
            std.debug.print("refused\t{s}\n", .{last});
            continue;
        };
        prog.close();
        std.debug.print("accepted\t\n", .{});
    }
}
