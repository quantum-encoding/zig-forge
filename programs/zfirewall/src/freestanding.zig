//! The core as a kernel would hold it, compiled for the freestanding targets (build.zig). It is
//! never linked or run: the exports make the compiler generate the code of every entry point.
const std = @import("std");
const zfw = @import("root.zig");

var memory: zfw.Memory(.{}) = undefined;
var fw: zfw.Firewall = undefined;
var report: zfw.Report = undefined;

export fn zfw_init(key: *const [16]u8) void {
    fw = zfw.Firewall.init(memory.storage(), .{ .hash_key = key.* });
}

export fn zfw_load(text: [*]const u8, len: usize, now: u64) bool {
    fw.load(text[0..len], &report, .recheck, now) catch return false;
    return true;
}

export fn zfw_filter(data: [*]const u8, len: usize, out: bool, now: u64) bool {
    return fw.filter(data[0..len], .{ .direction = if (out) .out else .in, .iface = zfw.Iface.init("eth0").?, .now = now }).accepted();
}

export fn zfw_tick(now: u64) void {
    fw.tick(now, 64);
}

export fn zfw_explain(data: [*]const u8, len: usize, now: u64, buf: [*]u8, size: usize) usize {
    var w: std.Io.Writer = .fixed(buf[0..size]);
    const meta: zfw.Meta = .{ .direction = .in, .iface = zfw.Iface.init("eth0").?, .now = now };
    var trace: zfw.Trace = undefined;
    const d = fw.explain(data[0..len], meta, &trace);
    zfw.describe.writeExplanation(fw.rules(), d, &trace, meta, &w) catch {};
    return w.end;
}

export fn zfw_list(buf: [*]u8, size: usize) usize {
    var w: std.Io.Writer = .fixed(buf[0..size]);
    print(&w) catch {};
    return w.end;
}

fn print(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try zfw.describe.writeStatus(&fw, w);
    try zfw.describe.writeRules(&fw, w);
    try zfw.lang.write(fw.rules(), w);
}
