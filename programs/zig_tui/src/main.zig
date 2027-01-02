//! zigix_agent: the terminal frontend for the zig_agent runtime.
//!
//!   zigix_agent --demo                 a ScriptedAgent replays recorded turns, one per message
//!   zigix_agent --base-url URL --model M   the zig_agent runtime; the URL names the wire
//!   zigix_agent --config FILE          the same, from an agent_create config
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
const splash = @import("agent/splash.zig");
const store_mod = @import("agent/store.zig");
const ffi_adapter = @import("agent/ffi_adapter.zig");
const zigdb_store = if (build_options.zig_db) @import("agent/zigdb_store.zig") else struct {};

const usage_text =
    \\zigix_agent: terminal frontend for the zig_agent runtime
    \\
    \\usage: zigix_agent --base-url URL --model MODEL [options]
    \\       zigix_agent --config FILE [options]
    \\       zigix_agent --demo
    \\
    \\options:
    \\  --tier ro|rw|auto        starting tier (default rw)
    \\  --api-format FORMAT      openai, responses, anthropic, interactions, gemini, quantum
    \\  --api-key-env VAR        variable holding the key
    \\  --effort LEVEL           reasoning effort
    \\  --cwd DIR                working directory (default .)
    \\  --sessions DIR           session files
    \\  --ca-bundle FILE         trusted certificates (PEM)
    \\  --helper FILE            zig-agent for helpers (default: from PATH)
    \\  --history FILE           prompt history and session list (built with -Dzig-db)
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
    const msg = std.fmt.bufPrint(&buf, "zigix_agent: " ++ fmt ++ "\n", args) catch "zigix_agent: error\n";
    platform.writeAll(2, msg) catch {};
    std.process.exit(2);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;
    var demo = false;
    var tier: host.Tier = .rw;
    var config_path: ?[]const u8 = null;
    var history_path: ?[]const u8 = null;
    var lane: Lane = .{};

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
        } else if (lane.take(a, &args)) {} else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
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

    const art = try artOf(arena.allocator(), init.environ);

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
        return run(gpa, agent.agentHost(), store, tier, art, "scripted demo: each message plays a recorded turn");
    }
    const ar = arena.allocator();
    const config = if (config_path) |path|
        platform.readFile(ar, path, 1 << 20) catch |err| fail("{s}: {s}", .{ path, @errorName(err) })
    else
        try lane.config(ar, init.environ);
    var adapter = ffi_adapter.FfiAgent.create(gpa, config) catch |err| {
        var buf: [1024]u8 = undefined;
        fail("{s}", .{ffi_adapter.FfiAgent.lastError(&buf) orelse @errorName(err)});
    };
    defer adapter.destroy();
    const hello = if (config_path == null) try std.fmt.allocPrint(ar, "{s} at {s}", .{ lane.model.?, lane.base_url.? }) else null;
    return run(gpa, adapter.agentHost(), store, tier, art, hello);
}

fn artOf(ar: std.mem.Allocator, environ: std.process.Environ) !splash.Art {
    const vars = try environ.createMap(ar);
    const locale = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |k| {
        if (vars.get(k)) |v| if (v.len > 0) break v;
    } else "";
    return splash.artFor(.{
        .term = vars.get("TERM") orelse "",
        .colorterm = vars.get("COLORTERM") orelse "",
        .no_color = vars.get("NO_COLOR") orelse "",
        .locale = locale,
    });
}

/// The endpoint named by flags, as an agent_create config.
const Lane = struct {
    base_url: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_format: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    sessions: ?[]const u8 = null,
    ca_bundle: ?[]const u8 = null,
    helper: ?[]const u8 = null,

    fn take(self: *Lane, flag: []const u8, args: *std.process.Args.Iterator) bool {
        const flags = .{
            .{ "--base-url", "base_url" }, .{ "--model", "model" },   .{ "--api-format", "api_format" }, .{ "--api-key-env", "api_key_env" },
            .{ "--effort", "effort" },     .{ "--cwd", "cwd" },       .{ "--sessions", "sessions" },
            .{ "--ca-bundle", "ca_bundle" }, .{ "--helper", "helper" },
        };
        inline for (flags) |f| if (std.mem.eql(u8, flag, f[0])) {
            @field(self, f[1]) = args.next() orelse fail(f[0] ++ " needs a value", .{});
            return true;
        };
        return false;
    }

    fn config(self: *const Lane, ar: std.mem.Allocator, environ: std.process.Environ) ![]const u8 {
        const base = self.base_url orelse fail("name an endpoint with --base-url URL and --model MODEL (try --help)", .{});
        const model = self.model orelse fail("--model is required with --base-url", .{});
        var env = std.json.ArrayHashMap([]const u8){};
        var vars = try environ.createMap(ar);
        var it = vars.iterator();
        while (it.next()) |kv| if (std.unicode.utf8ValidateSlice(kv.value_ptr.*)) try env.map.put(ar, kv.key_ptr.*, kv.value_ptr.*);
        const sessions = self.sessions orelse if (env.map.get("XDG_DATA_HOME")) |d|
            try std.fmt.allocPrint(ar, "{s}/zig-agent/sessions", .{d})
        else if (env.map.get("HOME")) |d|
            try std.fmt.allocPrint(ar, "{s}/.local/share/zig-agent/sessions", .{d})
        else
            null;
        const pem: ?[]const u8 = if (self.ca_bundle) |path|
            platform.readFile(ar, path, 8 << 20) catch |err| fail("--ca-bundle {s}: {s}", .{ path, @errorName(err) })
        else
            null;
        return std.json.Stringify.valueAlloc(ar, .{
            .ca_bundle_pem = pem,
            .helper = .{ .program = self.helper orelse "zig-agent", .ca_bundle = self.ca_bundle },
            .backend = .{ .base_url = base, .kind = self.api_format orelse "auto", .api_key_env = self.api_key_env },
            .default_model = model,
            .effort = self.effort,
            .workdir = self.cwd orelse ".",
            .sessions_dir = sessions,
            .env = env,
        }, .{ .emit_null_optional_fields = false });
    }
};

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

fn run(gpa: std.mem.Allocator, agent: host.AgentHost, store: store_mod.Store, tier: host.Tier, art: splash.Art, hello: ?[]const u8) !void {
    var term = try Terminal.init(.{});
    defer term.deinit();

    var buf = try core.Buffer.init(gpa, term.size.width, term.size.height);
    defer buf.deinit();
    var renderer = Renderer.init(gpa);
    defer renderer.deinit();

    var app = App.init(gpa, agent, store);
    defer app.deinit();
    app.setTier(tier);
    app.splash = .{ .art = art, .line = hello orelse "" };

    const start = platform.monotonicMs();
    var ctx = LoopCtx{ .app = &app, .buf = &buf, .renderer = &renderer };
    while (!app.quit and !ctx.failed) {
        const now = platform.monotonicMs() - start;
        const next = agent.pump(now);
        app.pumpAgent();

        if (app.redraw) {
            renderer.invalidate();
            app.redraw = false;
        }
        renderer.sync_output = term.sync_supported;
        app.splash.now_ms = now;
        app.draw(&buf);
        renderer.setCursor(app.cursor);
        const bytes = try renderer.frame(&buf);
        if (bytes.len > 0) try platform.writeAll(platform.stdout_fd, bytes);

        var timeout: ?u32 = if (next) |n| @intCast(@min(n, std.math.maxInt(u32))) else null;
        if (app.onStartScreen()) if (app.splash.next()) |n| {
            timeout = @min(timeout orelse n, n);
        };
        const r = try term.wait(timeout, agent.wakeFd(), &ctx, LoopCtx.onEvent);
        if (r.eof or r.quit) break;
    }
}
