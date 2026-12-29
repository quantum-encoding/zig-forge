//! zigix-monitor: what the window of ../zmonitor_ui shows, in a terminal. See README.md.

const std = @import("std");
const tui = @import("zig_tui");
const data = @import("zmonitor_data");
const collect = @import("collect.zig");
const pages = @import("pages.zig");
const services = @import("views/services.zig");
const logs = @import("views/logs.zig");
const state = @import("state.zig");
const platform = tui.platform;

const a = std.heap.smp_allocator;
/// Looked at once a second; the loop wakes at twice that, as a key makes it begin to wait anew.
const period = 1000;

var shown: state.State = undefined;
var scratch: std.heap.ArenaAllocator = .init(a);
/// /etc/passwd, as it was at the start.
var accounts: []const u8 = "";
var last: u64 = 0;

pub fn main() !void {
    _ = platform.getTermios(platform.stdin_fd) catch {
        platform.writeAll(2, "zigix-monitor: it needs a terminal\n") catch {};
        std.process.exit(1);
    };
    shown = .init(a);
    shown.pid = collect.self();
    accounts = collect.readFile(a, "/etc/passwd") orelse "";
    look();
    // The first rates are of a short time, and there at once.
    platform.sleepMs(100);
    look();
    var app = try tui.Application.init(a, .{ .mouse_enabled = false, .focus_tracking = false, .tick_rate_ms = period / 2 });
    defer app.deinit();
    app.setRenderCallback(render);
    app.setEventCallback(event);
    try app.run();
}

fn look() void {
    last = platform.monotonicMs();
    var next: data.sample.Sample = .{ .arena = .init(a) };
    // What there is no memory for is left out.
    collect.look(&next, &scratch, accounts) catch {};
    shown.add(next) catch return;
    logs.look(&shown);
    if (shown.page == .services) services.refresh(&scratch);
}

fn render(b: *tui.Buffer, _: tui.Size) void {
    pages.render(b, &shown);
}

fn event(e: tui.Event) bool {
    if (platform.monotonicMs() -| last >= period - 20) look();
    const k = switch (e) {
        .key => |k| k,
        else => return true,
    };
    const was = shown.page;
    if (shown.page == .log) switch (k.key) {
        .special => |x| switch (x) {
            .up => logs.scrollUp(),
            .down => logs.scrollDown(),
            else => {},
        },
        else => {},
    };
    const on = shown.key(k);
    if (shown.page == .services and was != .services) services.refresh(&scratch);
    return on;
}

test {
    _ = collect;
    _ = services;
    _ = logs;
    _ = @import("draw.zig");
    _ = @import("tests.zig");
}
