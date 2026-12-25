//! record DEVICE PROTOCOL: resets the authenticator, which deletes everything on it, runs
//! `session.run` and prints the reports for testdata. For software authenticators.

const std = @import("std");
const pk = @import("zig_passkey");
const session = @import("session.zig");
const Device = @import("hidraw.zig").Device;

const Recorder = struct {
    device: Device,
    out: *std.Io.Writer,
    random: session.Repeatable,

    fn line(r: *Recorder, direction: []const u8, report: []const u8) error{TransportFailed}!void {
        r.out.print("{s} {x}\n", .{ direction, std.mem.trimEnd(u8, report, "\x00") }) catch return error.TransportFailed;
    }

    fn write(context: *anyopaque, report: []const u8) error{TransportFailed}!void {
        const r: *Recorder = @ptrCast(@alignCast(context));
        try r.line(">", report);
        const t = r.device.transport();
        return t.writeReport(t.context, report);
    }

    fn read(context: *anyopaque, buffer: *[64]u8, timeout_ms: u32) error{TransportFailed}!?[]const u8 {
        const r: *Recorder = @ptrCast(@alignCast(context));
        const t = r.device.transport();
        const report = try t.readReport(t.context, buffer, timeout_ms) orelse return null;
        try r.line("<", report);
        return report;
    }

    fn fill(context: *anyopaque, buffer: []u8) void {
        const r: *Recorder = @ptrCast(@alignCast(context));
        r.random.fill(buffer);
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.Usage;
    const protocol: pk.pin.Protocol = if (std.mem.eql(u8, args[2], "2")) .two else .one;
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    var r: Recorder = .{ .device = try .open(args[1]), .out = &out.interface, .random = .{ .seed = @intFromEnum(protocol) } };
    defer r.device.close();
    var a: pk.Authenticator = undefined;
    const options: pk.authenticator.Options = .{ .user_timeout_ms = 10_000 };
    // Not part of the recording. Only in the first ten seconds after it started, and a touch.
    try a.open(r.device.transport(), options);
    a.reset() catch |e| {
        std.debug.print("reset: {t}, status {any}\n", .{ e, a.status });
        return e;
    };
    try a.open(.{ .context = &r, .report_size = r.device.input_size, .writeReport = Recorder.write, .readReport = Recorder.read, .nowMs = Device.nowMs, .random = Recorder.fill }, options);
    defer a.close();
    const result = session.run(arena, &a, protocol);
    try out.interface.flush();
    if (result) |_| {} else |e| {
        std.debug.print("{t}: status {any}, refusal {any}\n", .{ e, a.status, a.refusal });
        return e;
    }
}
