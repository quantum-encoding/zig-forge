//! Root for the freestanding compile check (`zig build freestanding`): the compositor on both
//! backends, a client and both demos are driven from an exported function, so their code is
//! generated for x86_64-freestanding and aarch64-freestanding.

const std = @import("std");
const zcomp = @import("zcomp");
const zwp = @import("zwp");
const client = @import("zcomp_client");
const demo = @import("zcomp_demo");
const login = @import("zcomp_login");
const bar = @import("zcomp_panel");
const Panel = bar.Panel;

fn submitted(_: *anyopaque, _: []const u8, _: []const u8) void {}

const Args = struct {
    alloc: std.mem.Allocator,
    platform: zcomp.Platform,
    device: zcomp.gpu.Device,
    shm: client.Shm,
    conn: zwp.Transport,
    theme: zcomp.Theme,
    record: [zcomp.input.record_size]u8,
    uid: u32,
    now: u64,
};

export fn zcomp_freestanding_check(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    var g = zcomp.gpu.Gpu.init(a.device, 0) catch return;
    defer g.deinit();
    var m = zcomp.backend.Memory.init(a.alloc, 64, 64) catch return;
    defer m.deinit();
    for ([_]zcomp.Backend{ g.backend(), m.backend() }) |be| {
        var c = zcomp.Compositor.init(a.alloc, a.platform, be, .{ .session_uid = a.uid, .theme = a.theme }) catch return;
        defer c.deinit();
        const cl = c.addClient(a.conn, 1, a.uid, a.now) catch return;
        _ = c.addPanel(a.conn, 2, a.now) catch return;
        c.clientReadable(cl, a.now);
        c.clientWritable(cl);
        var d: zcomp.input.Decoder = .{};
        var out: [zcomp.input.Decoder.max_out]zcomp.input.Event = undefined;
        for (d.feed(&a.record, &out)) |e| c.input(e, a.now);
        const n = zcomp.gpu.parseEvents(&a.record);
        if (n.flip_ns) |t| c.flipDone(t);
        if (n.display_changed and (g.refresh() catch false)) c.outputResized();
        c.tick(c.deadline() orelse a.now);
        while (c.popClosed()) |_| {}
    }
    zcomp.access.checkRuntimeDir(a.uid, a.uid, a.uid) catch return;
    var notes: demo.Notes = undefined;
    notes.init(a.alloc) catch return;
    defer notes.deinit();
    var counter: demo.Counter = undefined;
    counter.init(a.alloc) catch return;
    defer counter.deinit();
    var greeter: login.Greeter = undefined;
    greeter.init(a.alloc, a.conn.ptr, submitted) catch return;
    defer greeter.deinit();
    greeter.wait(a.uid);
    var panel: Panel = undefined;
    panel.init(a.alloc, &.{.{ .name = "one" }}, bar.styles.default) catch return;
    defer panel.deinit();
    panel.setClock("00:00");
    var strip = client.App.init(a.alloc, a.conn, a.shm, &panel.ui, panel.options()) catch return;
    defer strip.deinit();
    strip.turn() catch return;
    _ = panel.step(&strip) catch return;
    var app = client.App.init(a.alloc, a.conn, a.shm, &notes.ui, notes.options()) catch return;
    defer app.deinit();
    app.turn() catch return;
}
