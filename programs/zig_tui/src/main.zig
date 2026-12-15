//! zig-tui: the terminal frontend for the zig_agent runtime.
//!
//!   zig-tui --demo                 a ScriptedAgent replays recorded turns, one per message
//!   zig-tui --config FILE          the zig_agent runtime (builds with -Dzig-agent-lib)
//!
//! One loop: draw a frame, write the renderer's diff, then wait in `poll` for keys, a
//! resize, the agent's wake pipe, or the next scripted event, whichever comes first.

const std = @import("std");
const build_options = @import("build_options");
const platform = @import("platform/platform.zig");
const core = @import("core/core.zig");
const Renderer = @import("render/renderer.zig").Renderer;
const Terminal = @import("app/terminal.zig").Terminal;
const input = @import("input/input.zig");
const App = @import("agent/app.zig").App;
const host = @import("agent/host.zig");
const scripted = @import("agent/scripted.zig");
const fixtures = @import("agent/fixtures.zig");
const store_mod = @import("agent/store.zig");
const ffi_adapter = if (build_options.zig_agent) @import("agent/ffi_adapter.zig") else struct {};
const zigdb_store = if (build_options.zig_db) @import("agent/zigdb_store.zig") else struct {};

const usage_text =
    \\zig-tui: terminal frontend for the zig_agent runtime
    \\
    \\usage: zig-tui --demo [--tier ro|rw|auto]
    \\       zig-tui --config FILE [--tier ro|rw|auto]   (built with -Dzig-agent-lib)
    \\       --history FILE    keep prompt history and sessions in a zig_db file (built with -Dzig-db)
    \\
    \\keys:
    \\  Enter                    send; while the agent works, steer
    \\  Alt+Enter, Shift+Enter   new line (also a line ending in \)
    \\  Ctrl+G                   interject: cut the running reply, fold the text in now
    \\  Esc                      cancel the running turn
    \\  a / d, Enter, Esc        allow / deny a card (Esc denies)
    \\  Shift+Tab                tier ro -> rw -> auto
    \\  Ctrl+O                   sessions
    \\  Ctrl+T                   collapse or expand thinking
    \\  Up / Down, Ctrl+P / N    history
    \\  PgUp / PgDn, Ctrl+End    scroll the transcript
    \\  Ctrl+L                   redraw
    \\  Ctrl+C (twice) / Ctrl+D  quit
    \\
;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "zig-tui: " ++ fmt ++ "\n", args) catch "zig-tui: error\n";
    platform.writeAll(2, msg) catch {};
    std.process.exit(2);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;
    var demo = false;
    var tier: host.Tier = .rw;
    var config_path: ?[]const u8 = null;
    var history_path: ?[]const u8 = null;

    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--demo")) {
            demo = true;
        } else if (std.mem.eql(u8, a, "--tier")) {
            const v = args.next() orelse fail("--tier needs ro, rw or auto", .{});
            tier = std.meta.stringToEnum(host.Tier, v) orelse fail("--tier {s}: expected ro, rw or auto", .{v});
        } else if (std.mem.eql(u8, a, "--history")) {
            history_path = args.next() orelse fail("--history needs a file", .{});
        } else if (std.mem.eql(u8, a, "--config")) {
            config_path = args.next() orelse fail("--config needs a file", .{});
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try platform.writeAll(1, usage_text);
            return;
        } else {
            fail("unknown argument {s} (try --help)", .{a});
        }
    }

    // Raw mode needs a terminal on both ends.
    _ = platform.getTermios(platform.stdin_fd) catch fail("needs a terminal on stdin", .{});
    if (platform.windowSize(platform.stdout_fd) == null) fail("needs a terminal on stdout", .{});

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var mem_store = store_mod.MemoryStore.init(gpa);
    defer mem_store.deinit();
    const store = blk: {
        const path = history_path orelse break :blk mem_store.store();
        if (!build_options.zig_db) fail("--history needs a build with -Dzig-db", .{});
        const db_store = zigdb_store.ZigDbStore.openPath(gpa, path) catch |err| fail("{s}: {s}", .{ path, @errorName(err) });
        break :blk db_store.store();
    };

    if (demo) {
        const turns = try fixtures.demo(arena.allocator());
        var agent = scripted.ScriptedAgent.init(gpa, turns, .{ .loop_turns = true });
        defer agent.deinit();
        try agent.addSession(.{ .id = "0b6f2c1e-1d2a-4c8e-9a51-6f4d2b7c9e10", .model = "conf-model", .title = "Remember the word kiwi." });
        return run(gpa, agent.agentHost(), store, tier, "scripted demo: each message plays a recorded turn");
    }
    if (build_options.zig_agent) {
        const path = config_path orelse fail("--config FILE is required (the runtime's agent_create JSON)", .{});
        const config = platform.readFile(arena.allocator(), path, 1 << 20) catch |err| fail("{s}: {s}", .{ path, @errorName(err) });
        var adapter = ffi_adapter.FfiAgent.create(gpa, config) catch |err| fail("agent_create failed: {s}", .{@errorName(err)});
        defer adapter.destroy();
        return run(gpa, adapter.agentHost(), store, tier, null);
    }
    fail("built without the zig_agent runtime (-Dzig-agent-lib); run with --demo", .{});
}

const LoopCtx = struct {
    app: *App,
    buf: *core.Buffer,
    renderer: *Renderer,
    failed: bool = false,

    fn onEvent(ctx: *LoopCtx, e: input.Event) void {
        switch (e) {
            .resize => |r| {
                ctx.buf.resize(r.width, r.height) catch {
                    ctx.failed = true;
                    return;
                };
                ctx.renderer.handleResize(r.width, r.height) catch {};
            },
            else => ctx.app.handleEvent(e),
        }
    }
};

fn run(gpa: std.mem.Allocator, agent: host.AgentHost, store: store_mod.Store, tier: host.Tier, hello: ?[]const u8) !void {
    var term = try Terminal.init(.{});
    defer term.deinit();

    var buf = try core.Buffer.init(gpa, term.size.width, term.size.height);
    defer buf.deinit();
    var renderer = Renderer.init(gpa);
    defer renderer.deinit();

    var app = App.init(gpa, agent, store);
    defer app.deinit();
    app.setTier(tier);
    if (hello) |h| app.transcript.add(.info, h) catch {};

    const start = platform.monotonicMs();
    var ctx = LoopCtx{ .app = &app, .buf = &buf, .renderer = &renderer };
    while (!app.quit and !ctx.failed) {
        const next = agent.pump(platform.monotonicMs() - start);
        app.pumpAgent();

        if (app.redraw) {
            renderer.invalidate();
            app.redraw = false;
        }
        renderer.sync_output = term.sync_supported;
        app.draw(&buf);
        renderer.setCursor(app.cursor);
        const bytes = try renderer.frame(&buf);
        if (bytes.len > 0) try platform.writeAll(platform.stdout_fd, bytes);

        const timeout: ?u32 = if (next) |n| @intCast(@min(n, std.math.maxInt(u32))) else null;
        const r = try term.wait(timeout, agent.wakeFd(), &ctx, LoopCtx.onEvent);
        if (r.eof or r.quit) break;
    }
}
