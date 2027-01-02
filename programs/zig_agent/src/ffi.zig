//! The C ABI (include/zig_agent.h): an embedding host creates an agent from
//! a JSON config, receives every event through a callback, and drives turns
//! with send / confirm / steer / cancel. `agent_send` and `agent_confirm`
//! block on the caller's thread; `agent_steer` and `agent_cancel` may be
//! called from another thread while they do.

const std = @import("std");
pub const za = @import("zig_agent");
const json = za.json;
const Allocator = std.mem.Allocator;

pub const EventCallback = *const fn (user_data: ?*anyopaque, event_json: [*:0]const u8) callconv(.c) void;

pub const rc_ok: c_int = 0;
pub const rc_bad_request: c_int = 1;
pub const rc_busy: c_int = 2;
pub const rc_refused: c_int = 3;
pub const rc_cancelled: c_int = 4;

const gpa = std.heap.smp_allocator;

/// The last error text of this thread (a C ABI convention, like errno).
threadlocal var last_error_buf: [1024]u8 = undefined;
threadlocal var last_error_len: usize = 0;

fn setError(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(last_error_buf[0 .. last_error_buf.len - 1], fmt, args) catch last_error_buf[0 .. last_error_buf.len - 1];
    last_error_len = s.len;
}

const Handle = struct {
    arena: std.heap.ArenaAllocator,
    agent: *za.agent.Agent,
    transport: za.transport.Transport,
    logs: za.host.DirLogs,
    builtins: za.builtins.Context,
    cb: EventCallback,
    user_data: ?*anyopaque,

    fn deliver(ctx: ?*anyopaque, _: *const za.events.Event, line: []const u8) void {
        const h: *Handle = @ptrCast(@alignCast(ctx.?));
        const z = gpa.dupeSentinel(u8, line, 0) catch return;
        defer gpa.free(z);
        h.cb(h.user_data, z.ptr);
    }
};

const allowed_tool_keys = [_][]const u8{ "name", "description", "input_schema", "confirm", "describe", "primary_arg" };

fn envGet(env: []const [2][]const u8, name: []const u8) ?[]const u8 {
    for (env) |kv| if (std.mem.eql(u8, kv[0], name) and kv[1].len > 0) return kv[1];
    return null;
}

fn createImpl(config: []const u8, cb: EventCallback, user_data: ?*anyopaque) !*Handle {
    const h = try gpa.create(Handle);
    errdefer gpa.destroy(h);
    h.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer h.arena.deinit();
    const ar = h.arena.allocator();
    h.cb = cb;
    h.user_data = user_data;
    const cfg = json.parse(ar, config) catch {
        setError("agent_create: the config is not JSON", .{});
        return error.BadConfig;
    };
    const backend = json.get(cfg, "backend") orelse {
        setError("agent_create: backend is required", .{});
        return error.BadConfig;
    };
    const kind = json.getStr(backend, "kind") orelse "auto";
    const explicit = za.dialects.Dialect.parse(kind);
    if (explicit == null and !std.mem.eql(u8, kind, "auto")) {
        setError("agent_create: backend kind '{s}' is not one of auto, {s}", .{ kind, za.dialects.Dialect.names });
        return error.BadConfig;
    }
    const base = json.getStr(backend, "base_url") orelse {
        setError("agent_create: backend.base_url is required", .{});
        return error.BadConfig;
    };
    const ep = za.endpoint.resolve(ar, base, explicit) catch {
        setError("agent_create: backend.base_url is not a usable http:// or https:// address", .{});
        return error.BadConfig;
    };
    const model = json.getStr(cfg, "default_model") orelse {
        setError("agent_create: default_model is required", .{});
        return error.BadConfig;
    };
    var env: std.ArrayList([2][]const u8) = .empty;
    if (json.getObj(cfg, "env")) |o| {
        var it = o.iterator();
        while (it.next()) |kv| if (kv.value_ptr.* == .string) try env.append(ar, .{ kv.key_ptr.*, kv.value_ptr.string });
    }
    var key = json.getStr(backend, "api_key");
    if (key == null and env.items.len > 0) {
        const named = json.getStr(backend, "api_key_env");
        if (named orelse za.endpoint.keyVar(ep)) |name| {
            key = envGet(env.items, name);
            if (key == null and (named != null or ep.key_env != null)) {
                setError("agent_create: {s} needs a key, and {s} is not set", .{ ep.base_url, name });
                return error.BadConfig;
            }
        }
    }
    h.transport.init(gpa, za.host.native_clock);
    if (json.getStr(cfg, "ca_bundle_pem")) |pem| h.transport.setCaBundlePem(pem) catch {
        setError("agent_create: ca_bundle_pem holds no usable certificate", .{});
        return error.BadConfig;
    };
    var log: ?za.host.SessionLog = null;
    if (json.getStr(cfg, "sessions_dir")) |dir| {
        h.logs = .{ .gpa = gpa, .dir = dir };
        za.workspace.makeParents(ar, try std.fmt.allocPrint(ar, "{s}/x", .{dir})) catch {
            setError("agent_create: sessions_dir {s}: cannot be created", .{dir});
            return error.BadConfig;
        };
        log = h.logs.log();
    }
    const host: za.host.Host = .{
        .clock = za.host.native_clock,
        .random = za.host.native_random,
        .http = h.transport.http(),
        .events = .{ .ctx = h, .deliver = Handle.deliver },
        .session_log = log,
    };
    const home = envGet(env.items, "HOME");
    var root: ?[]const u8 = null;
    if (json.getStr(cfg, "workdir")) |dir| {
        var buf: [4096]u8 = undefined;
        const abs = if (dir.len > 0 and dir[0] == '/') dir else try std.fmt.allocPrint(ar, "{s}/{s}", .{ try za.os.getcwd(&buf), dir });
        root = za.workspace.canonical(ar, abs) catch {
            setError("agent_create: workdir {s}: not found", .{dir});
            return error.BadConfig;
        };
    }
    var system: ?[]const u8 = za.context.page_context_rule;
    if (json.getStr(cfg, "system_prompt")) |s| system = try std.fmt.allocPrint(ar, "{s}\n\n{s}", .{ s, za.context.page_context_rule });
    if (root) |r| if (try za.context.section(ar, r, if (home) |d| try std.fmt.allocPrint(ar, "{s}/.baton/BATON.md", .{d}) else null)) |files| {
        system = try std.fmt.allocPrint(ar, "{s}\n\n{s}", .{ system.?, files });
    };
    h.agent = try za.agent.Agent.create(gpa, host, .{
        .endpoint = .{ .dialect = ep.dialect, .base_url = ep.base_url, .key = key },
        .model = model,
        .scope = json.getStr(cfg, "scope") orelse "default",
        .system_prompt = system,
        .max_iterations = if (json.getU64(cfg, "max_iterations")) |n| @intCast(n) else null,
        .max_output_tokens = json.getU64(cfg, "max_output_tokens") orelse 128_000,
        .context_window = json.getU64(cfg, "context_window"),
        .effort = json.getStr(cfg, "effort"),
    });
    if (root) |r| {
        h.agent.workdir = r;
        var pinned: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "AGENT_CONFIG_HOME", "BATON_HOME" }) |n| if (envGet(env.items, n)) |v| try pinned.append(ar, v);
        if (envGet(env.items, "XDG_DATA_HOME")) |v| try pinned.append(ar, try std.fmt.allocPrint(ar, "{s}/rust-agent", .{v}));
        h.builtins = .{
            .w = .{ .root = r, .home = home, .pinned_homes = pinned.items, .env = env.items },
            .random = za.host.native_random.fill,
            .mono_ns = za.host.native_clock.mono_ns,
            .web = &h.transport,
        };
        var reg: za.tools.Registry = .{};
        try za.builtins.register(&reg, ar, &h.builtins);
        if (json.get(cfg, "helper")) |helper| {
            const name = json.getStr(helper, "program") orelse {
                setError("agent_create: helper.program is required", .{});
                return error.BadConfig;
            };
            if (za.helpers.findProgram(ar, envGet(env.items, "PATH"), name)) |program| {
                try reg.add(ar, try za.helpers.tool(ar, h.agent, &h.builtins, .{
                    .program = program,
                    .base_url = base,
                    .model = model,
                    .key = key,
                    .api_format = if (explicit != null) kind else null,
                    .effort = json.getStr(cfg, "effort"),
                    .ca_bundle = if (json.getStr(helper, "ca_bundle")) |p| za.workspace.absolute(ar, p) catch {
                        setError("agent_create: helper.ca_bundle {s}: not found", .{p});
                        return error.BadConfig;
                    } else null,
                }));
            } else if (std.mem.indexOfScalar(u8, name, '/') != null) {
                setError("agent_create: helper.program {s}: not a program", .{name});
                return error.BadConfig;
            }
        }
        for (reg.list.items) |t| try h.agent.addTool(t);
    }
    if (json.getArr(cfg, "client_tools")) |list| for (list) |t| {
        if (t != .object) {
            setError("agent_create client_tools: each entry must be an object", .{});
            return error.BadConfig;
        }
        var it = t.object.iterator();
        while (it.next()) |kv| {
            var ok = false;
            for (allowed_tool_keys) |k| if (std.mem.eql(u8, k, kv.key_ptr.*)) {
                ok = true;
            };
            if (!ok) {
                setError("agent_create client_tools: unknown key `{s}`", .{kv.key_ptr.*});
                return error.BadConfig;
            }
        }
        const name = json.getStr(t, "name") orelse "";
        const schema_v = json.get(t, "input_schema") orelse json.emptyObject(ar);
        const primary = json.getStr(t, "primary_arg");
        if (primary) |p| {
            const props = json.getObj(schema_v, "properties");
            if (props == null or props.?.get(p) == null) {
                setError("agent_create client_tools: {s}: primary_arg `{s}` is not a property of its input_schema", .{ name, p });
                return error.BadConfig;
            }
        }
        try h.agent.addTool(.{
            .name = name,
            .description = json.getStr(t, "description") orelse "",
            .schema = schema_v,
            .class = .client,
            .client_confirm = json.getBool(t, "confirm") orelse false,
            .fixed_describe = json.getStr(t, "describe"),
            .primary_arg = primary,
        });
    };
    return h;
}

pub export fn agent_create(config_json: [*:0]const u8, cb: EventCallback, user_data: ?*anyopaque) ?*anyopaque {
    const h = createImpl(std.mem.span(config_json), cb, user_data) catch |e| {
        if (last_error_len == 0) setError("agent_create: {s}", .{@errorName(e)});
        return null;
    };
    return h;
}

fn handle(p: ?*anyopaque) ?*Handle {
    return @ptrCast(@alignCast(p orelse return null));
}

pub export fn agent_send(hp: ?*anyopaque, request_json: [*:0]const u8) c_int {
    const h = handle(hp) orelse return rc_bad_request;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const req = json.parse(tmp.allocator(), std.mem.span(request_json)) catch {
        setError("agent_send: the request is not JSON", .{});
        return rc_bad_request;
    };
    const msg = json.getStr(req, "message") orelse "";
    const sid = json.getStr(req, "session_id");
    const out = h.agent.send(sid, msg) catch |e| {
        setError("{s}", .{h.agent.last_error orelse @errorName(e)});
        return switch (e) {
            error.Busy => rc_busy,
            else => rc_refused,
        };
    };
    if (out.cancelled) return rc_cancelled;
    return rc_ok;
}

pub export fn agent_confirm(hp: ?*anyopaque, request_json: [*:0]const u8) c_int {
    const h = handle(hp) orelse return rc_bad_request;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const req = json.parse(tmp.allocator(), std.mem.span(request_json)) catch {
        setError("agent_confirm: the request is not JSON", .{});
        return rc_bad_request;
    };
    const sid = json.getStr(req, "session_id") orelse "";
    const aid = json.getStr(req, "action_id") orelse "";
    const d = json.get(req, "decision") orelse {
        setError("agent_confirm: decision is required", .{});
        return rc_bad_request;
    };
    const ty = json.getStr(d, "type") orelse "";
    const decision: za.agent.Decision = if (std.mem.eql(u8, ty, "confirm") or std.mem.eql(u8, ty, "confirmed") or std.mem.eql(u8, ty, "approve")) .{ .confirm = .{
        .edited_input = json.get(d, "edited_input"),
        .client_result = if (json.get(d, "client_result")) |cr| .{ .for_model = json.getStr(cr, "for_model") orelse "", .for_client = json.get(cr, "for_client") } else null,
    } } else if (std.mem.eql(u8, ty, "reject")) .{ .reject = .{ .reason = json.getStr(d, "reason") } } else {
        setError("agent_confirm: decision type must be confirm or reject", .{});
        return rc_bad_request;
    };
    const out = h.agent.confirm(sid, aid, decision) catch |e| {
        setError("{s}", .{h.agent.last_error orelse @errorName(e)});
        return switch (e) {
            error.Busy => rc_busy,
            else => rc_refused,
        };
    };
    if (out.outcome.cancelled) return rc_cancelled;
    return rc_ok;
}

pub export fn agent_steer(hp: ?*anyopaque, text: [*:0]const u8) void {
    const h = handle(hp) orelse return;
    h.agent.steer(std.mem.span(text));
}

pub export fn agent_cancel(hp: ?*anyopaque) void {
    const h = handle(hp) orelse return;
    h.agent.cancel();
}

/// Queued steers not yet folded, as a JSON array of strings (free with
/// agent_free_string); the queue is emptied.
pub export fn agent_take_pending_steer(hp: ?*anyopaque) ?[*:0]u8 {
    const h = handle(hp) orelse return null;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const list = h.agent.takePendingSteer(tmp.allocator()) catch return null;
    var o = json.Out.init(tmp.allocator());
    o.byte('[') catch return null;
    for (list, 0..) |s, i| {
        if (i > 0) o.byte(',') catch return null;
        o.str(s) catch return null;
    }
    o.byte(']') catch return null;
    const z = gpa.dupeSentinel(u8, o.items(), 0) catch return null;
    return z.ptr;
}

/// Resolve every pending card as abandoned (host teardown).
pub export fn agent_abandon_pending(hp: ?*anyopaque) void {
    const h = handle(hp) orelse return;
    h.agent.abandonPending();
}

pub export fn agent_destroy(hp: ?*anyopaque) void {
    const h = handle(hp) orelse return;
    h.agent.destroy();
    h.transport.deinit();
    h.arena.deinit();
    gpa.destroy(h);
}

/// The last error of this thread (free with agent_free_string), or null.
pub export fn agent_last_error() ?[*:0]u8 {
    if (last_error_len == 0) return null;
    const z = gpa.dupeSentinel(u8, last_error_buf[0..last_error_len], 0) catch return null;
    return z.ptr;
}

pub export fn agent_free_string(s: ?[*:0]u8) void {
    const p = s orelse return;
    gpa.free(std.mem.span(p));
}
