//! `zig-agent`: the headless CLI host. It reads argv and a few environment
//! variables (the runtime reads none), runs one send, answers staged cards
//! with the tier policy, and reports with `--events` and `--json`.

const std = @import("std");
const za = @import("zig_agent");
const json = za.json;
const os = za.os;
const Allocator = std.mem.Allocator;

const usage_text =
    \\usage: zig-agent [flags] PROMPT
    \\  --base-url URL [--api-format openai|responses|anthropic|interactions|gemini|quantum]
    \\  --api-key-env VAR --effort LEVEL
    \\  --model M --cwd DIR --db DIR|none --session ID --events FILE --json
    \\  --tools none|ro|rw|yolo --approvals reject|park --allow RULE --deny RULE
    \\  --confirm-action ID --decision approve|deny --max-iterations N
    \\  --max-cost USD --context-window N --max-output-tokens N --no-verify
    \\  --ca-bundle FILE --adk APP:USER --adk-sse F --adk-trace F --adk-session F
    \\  --only-tools a,b,c
;

const Args = struct {
    base_url: ?[]const u8 = null,
    api_format: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    model: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    db: ?[]const u8 = null,
    session: ?[]const u8 = null,
    events: ?[]const u8 = null,
    json_out: bool = false,
    tools: za.permissions.Tier = .none,
    tools_text: []const u8 = "none",
    park: bool = false,
    deny: std.ArrayList([]const u8) = .empty,
    allow: std.ArrayList([]const u8) = .empty,
    confirm_action: ?[]const u8 = null,
    decision: ?bool = null,
    max_iterations: ?u32 = null,
    max_cost: ?f64 = null,
    context_window: ?u64 = null,
    max_output_tokens: ?u64 = null,
    prompt: ?[]const u8 = null,
    ca_bundle: ?[]const u8 = null,
    adk: ?[]const u8 = null,
    adk_sse: ?[]const u8 = null,
    adk_trace: ?[]const u8 = null,
    adk_session: ?[]const u8 = null,
    only_tools: ?[]const u8 = null,
    /// Given to helpers: their caller holds the other end of standard input.
    stop_with_stdin: bool = false,
};

fn stderrWrite(s: []const u8) void {
    os.writeAll(2, s) catch {};
}

fn die(code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "error: " ++ fmt ++ "\n", args) catch "error\n";
    stderrWrite(s);
    os.exitNow(code);
}

fn parseMaxCost(s: []const u8) ?f64 {
    var t = std.mem.trim(u8, s, " \t");
    while (t.len > 0 and t[0] == '$') t = t[1..];
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(v) or v <= 0) return null;
    return v;
}

fn parseArgs(ar: Allocator, argv: []const []const u8) Args {
    var a: Args = .{};
    var i: usize = 1;
    const next = struct {
        fn f(v: []const []const u8, ix: *usize, flag: []const u8) []const u8 {
            ix.* += 1;
            if (ix.* >= v.len) die(2, "{s} needs a value", .{flag});
            return v[ix.*];
        }
    }.f;
    while (i < argv.len) : (i += 1) {
        const f = argv[i];
        const eql = std.mem.eql;
        if (eql(u8, f, "--base-url")) a.base_url = next(argv, &i, f) else if (eql(u8, f, "--api-format")) a.api_format = next(argv, &i, f) else if (eql(u8, f, "--effort")) a.effort = next(argv, &i, f) else if (eql(u8, f, "--api-key-env")) a.api_key_env = next(argv, &i, f) else if (eql(u8, f, "--model")) a.model = next(argv, &i, f) else if (eql(u8, f, "--cwd")) a.cwd = next(argv, &i, f) else if (eql(u8, f, "--db")) a.db = next(argv, &i, f) else if (eql(u8, f, "--session")) a.session = next(argv, &i, f) else if (eql(u8, f, "--events")) a.events = next(argv, &i, f) else if (eql(u8, f, "--json")) a.json_out = true else if (eql(u8, f, "--tools")) {
            const v = next(argv, &i, f);
            a.tools = za.permissions.Tier.parse(v) orelse die(2, "unknown --tools mode '{s}' — pick one of: none, ro, rw, yolo", .{v});
            a.tools_text = @tagName(a.tools);
        } else if (eql(u8, f, "--approvals")) {
            const v = next(argv, &i, f);
            var b: [16]u8 = undefined;
            const l = std.ascii.lowerString(b[0..@min(v.len, 16)], v[0..@min(v.len, 16)]);
            if (eql(u8, l, "park") or eql(u8, l, "human")) a.park = true else if (eql(u8, l, "reject") or eql(u8, l, "off")) a.park = false else if (eql(u8, l, "auto") or eql(u8, l, "judge")) die(2, "--approvals {s}: the approval judge is not built in this runtime — pick one of: reject, park", .{v}) else die(2, "unknown --approvals mode '{s}' — pick one of: reject, park, auto", .{v});
        } else if (eql(u8, f, "--deny")) a.deny.append(ar, next(argv, &i, f)) catch {} else if (eql(u8, f, "--allow")) a.allow.append(ar, next(argv, &i, f)) catch {} else if (eql(u8, f, "--confirm-action")) a.confirm_action = next(argv, &i, f) else if (eql(u8, f, "--decision")) {
            const v = next(argv, &i, f);
            if (eql(u8, v, "approve")) a.decision = true else if (eql(u8, v, "deny") or eql(u8, v, "reject")) a.decision = false else die(2, "--decision {s}: expected approve or deny", .{v});
        } else if (eql(u8, f, "--max-iterations")) {
            const v = next(argv, &i, f);
            a.max_iterations = std.fmt.parseInt(u32, v, 10) catch die(2, "--max-iterations needs a positive integer, got '{s}'", .{v});
            if (a.max_iterations.? == 0) die(2, "--max-iterations needs a positive integer, got '{s}'", .{v});
        } else if (eql(u8, f, "--max-cost")) {
            const v = next(argv, &i, f);
            a.max_cost = parseMaxCost(v) orelse die(2, "--max-cost needs a positive dollar amount, got '{s}'", .{v});
        } else if (eql(u8, f, "--context-window")) {
            const v = next(argv, &i, f);
            a.context_window = std.fmt.parseInt(u64, v, 10) catch die(2, "--context-window needs a positive integer, got '{s}'", .{v});
        } else if (eql(u8, f, "--max-output-tokens")) {
            const v = next(argv, &i, f);
            a.max_output_tokens = std.fmt.parseInt(u64, v, 10) catch die(2, "--max-output-tokens needs a positive integer, got '{s}'", .{v});
        } else if (eql(u8, f, "--stop-with-stdin")) a.stop_with_stdin = true else if (eql(u8, f, "--no-verify")) {} else if (eql(u8, f, "-p") or eql(u8, f, "--prompt")) a.prompt = next(argv, &i, f) else if (eql(u8, f, "--ca-bundle")) a.ca_bundle = next(argv, &i, f) else if (eql(u8, f, "--adk")) a.adk = next(argv, &i, f) else if (eql(u8, f, "--adk-sse")) a.adk_sse = next(argv, &i, f) else if (eql(u8, f, "--adk-trace")) a.adk_trace = next(argv, &i, f) else if (eql(u8, f, "--adk-session")) a.adk_session = next(argv, &i, f) else if (eql(u8, f, "--only-tools")) a.only_tools = next(argv, &i, f) else if (eql(u8, f, "-h") or eql(u8, f, "--help")) {
            stderrWrite(usage_text);
            os.exitNow(0);
        } else if (f.len > 1 and f[0] == '-' and !eql(u8, f, "-")) {
            die(2, "unknown flag {s}\n{s}", .{ f, usage_text });
        } else a.prompt = f;
    }
    return a;
}

// ------------------------------------------------------------------ the collector

const ActionLog = struct { tool: []const u8, description: []const u8, decision: []const u8, reason: ?[]const u8 };
const Staged = struct { id: []const u8, tool: []const u8, input: json.Value, description: []const u8 };

const Collector = struct {
    ar: Allocator,
    events_fd: ?os.fd_t = null,
    agent: ?*za.agent.Agent = null,
    text: std.ArrayList(u8) = .empty,
    staged: std.ArrayList(Staged) = .empty,
    last_done: ?[]const u8 = null,
    errors: std.ArrayList([]const u8) = .empty,
    any_error_event: bool = false,
    base_in: u64 = 0,
    base_out: u64 = 0,
    base_cost: f64 = 0,
    last_in: ?u64 = null,
    last_out: ?u64 = null,
    cost_sum: f64 = 0,
    prev_cost: f64 = 0,
    cache_read: u64 = 0,
    unpriced: bool = false,
    refusal: ?[]const u8 = null,
    actions: std.ArrayList(ActionLog) = .empty,
    edits: std.ArrayList([]const u8) = .empty,
    adk: ?*za.adk.Translator = null,

    fn sink(c: *Collector) za.events.Sink {
        return .{ .ctx = c, .deliver = deliver };
    }

    fn deliver(ctx: ?*anyopaque, ev: *const za.events.Event, line: []const u8) void {
        const c: *Collector = @ptrCast(@alignCast(ctx.?));
        if (c.events_fd) |fd| {
            os.writeAll(fd, line) catch {};
            os.writeAll(fd, "\n") catch {};
        }
        if (c.adk) |t| t.absorb(ev) catch {};
        const ar = c.ar;
        switch (ev.*) {
            .text => |e| c.text.appendSlice(ar, e.content) catch {},
            .action_staged => |e| c.staged.append(ar, .{ .id = ar.dupe(u8, e.id) catch "", .tool = ar.dupe(u8, e.tool) catch "", .input = json.deepCopy(ar, e.input) catch .null, .description = ar.dupe(u8, e.description) catch "" }) catch {},
            .done => |e| {
                c.last_done = ar.dupe(u8, e.reason) catch null;
                const unfinished: ?[]const u8 = if (std.mem.eql(u8, e.reason, "max_iterations"))
                    "the run used every tool-chain iteration it was granted without finishing (raise --max-iterations, or narrow the task)"
                else if (std.mem.eql(u8, e.reason, "max_tokens"))
                    "the model's reply was cut off at the output token limit and the turn did not finish"
                else if (std.mem.eql(u8, e.reason, "refusal"))
                    "the model refused the request; nothing was done"
                else
                    null;
                if (unfinished) |u| c.errors.append(ar, u) catch {};
            },
            .@"error" => |e| {
                c.any_error_event = true;
                c.errors.append(ar, ar.dupe(u8, e.message) catch "") catch {};
            },
            .usage => |e| {
                c.last_in = e.tokens_in;
                c.last_out = e.tokens_out;
                c.cost_sum += e.cost_usd - c.prev_cost;
                c.prev_cost = e.cost_usd;
                c.cache_read += e.cache_read;
                if (e.cost_unpriced) c.unpriced = true;
            },
            .refusal => |e| c.refusal = ar.dupe(u8, e.message) catch null,
            .tool_executing => |e| {
                const a = c.agent orelse return;
                const t = a.registry.get(e.name) orelse return;
                if (t.class != .confirm) return;
                c.actions.append(ar, .{ .tool = ar.dupe(u8, e.name) catch "", .description = recomputed(ar, e.name, e.input), .decision = "confirmed", .reason = null }) catch {};
                c.noteEdit(e.name, e.input);
            },
            else => {},
        }
    }

    fn noteEdit(c: *Collector, tool: []const u8, input: json.Value) void {
        if (!std.mem.eql(u8, tool, "write_file") and !std.mem.eql(u8, tool, "edit_file")) return;
        c.edits.append(c.ar, c.ar.dupe(u8, json.getStr(input, "path") orelse "") catch "") catch {};
    }
};

/// The card text recomputed from a stored call: the consent form for a
/// command, else the tool name.
fn recomputed(ar: Allocator, tool: []const u8, input: json.Value) []const u8 {
    if (std.mem.eql(u8, tool, "run_command")) {
        const st = za.exec.stagesOf(ar, input) catch return tool;
        return za.permissions.display(ar, st) catch tool;
    }
    return ar.dupe(u8, tool) catch tool;
}

fn isDoc(path: []const u8) bool {
    const b = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    if (std.ascii.startsWithIgnoreCase(b, "README")) return true;
    for ([_][]const u8{ ".md", ".markdown", ".txt", ".rst", ".adoc", ".org" }) |e| if (std.ascii.endsWithIgnoreCase(b, e)) return true;
    return false;
}

// ------------------------------------------------------------------ main

fn envMap(ar: Allocator, environ: anytype) ![]const [2][]const u8 {
    var map = try environ.createMap(ar);
    var out: std.ArrayList([2][]const u8) = .empty;
    var it = map.iterator();
    while (it.next()) |e| try out.append(ar, .{ e.key_ptr.*, e.value_ptr.* });
    return out.toOwnedSlice(ar);
}

fn getenv(env: []const [2][]const u8, name: []const u8) ?[]const u8 {
    for (env) |kv| if (std.mem.eql(u8, kv[0], name)) {
        if (std.mem.trim(u8, kv[1], " \t").len == 0) return null;
        return kv[1];
    };
    return null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    const ar = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.args);
    while (it.next()) |x| argv.append(ar, x) catch return 2;
    const env = envMap(ar, init.environ) catch return 2;
    return run(ar, argv.items, env, 1) catch |e| {
        die(1, "{s}", .{@errorName(e)});
    };
}

/// One CLI invocation: `argv[0]` is the program name; the report goes to `out_fd`.
pub fn run(ar: Allocator, argv: []const []const u8, env: []const [2][]const u8, out_fd: os.fd_t) !u8 {
    var args = parseArgs(ar, argv);
    if (args.confirm_action != null) {
        if (args.session == null) die(2, "--confirm-action needs --session <id>", .{});
        if (args.decision == null) die(2, "--confirm-action needs --decision approve|deny", .{});
        if (args.prompt != null) die(2, "a resume continues a turn; it takes no prompt", .{});
    } else if (args.prompt == null) die(2, "no prompt.\n{s}", .{usage_text});

    // lane
    var dialect: za.dialects.Dialect = .openai_chat;
    var base: []const u8 = "";
    var key: ?[]const u8 = null;
    var backend: []const u8 = "openai-chat";
    var provider: []const u8 = "endpoint";
    const ai_provider = getenv(env, "AI_PROVIDER");
    if (args.base_url != null or (getenv(env, "OPENAI_BASE_URL") != null and ai_provider == null)) {
        base = args.base_url orelse getenv(env, "OPENAI_BASE_URL").?;
        if (!std.mem.startsWith(u8, base, "http://") and !std.mem.startsWith(u8, base, "https://")) die(2, "endpoint base URL '{s}' is not an http:// or https:// address", .{base});
        const explicit: ?za.dialects.Dialect = if (args.api_format) |fmt| za.dialects.Dialect.parse(fmt) orelse die(2, "api format '{s}' is not one of {s}", .{ fmt, za.dialects.Dialect.names }) else null;
        const ep = za.endpoint.resolve(ar, base, explicit) catch die(2, "endpoint base URL '{s}' has a user name, a query or no host", .{base});
        dialect = ep.dialect;
        base = ep.base_url;
        const key_var: ?[]const u8 = args.api_key_env orelse za.endpoint.keyVar(ep);
        if (key_var) |kv| key = getenv(env, kv);
        if (args.api_key_env != null and key == null) die(2, "--api-key-env {s}: {s} is not set", .{ args.api_key_env.?, args.api_key_env.? });
        if (ep.key_env != null and key == null) die(2, "the endpoint at {s} needs a key, and {s} is not set", .{ base, key_var.? });
        backend = switch (dialect) {
            .openai_chat => "openai-chat",
            .quantum => "quantum",
            .generate_content, .interactions => "gemini",
            .messages => "anthropic",
            .responses => "openai-responses",
        };
        provider = ep.provider orelse switch (dialect) {
            .quantum => "qai",
            .generate_content, .interactions => "gemini",
            else => "endpoint",
        };
    } else if (ai_provider != null and std.mem.eql(u8, ai_provider.?, "quantum")) {
        dialect = .quantum;
        base = getenv(env, "QUANTUM_BASE_URL") orelse "https://api.quantumencoding.ai";
        key = getenv(env, "QUANTUM_API_KEY") orelse getenv(env, "QAI_API_KEY");
        backend = "quantum";
        provider = "qai";
    } else if (ai_provider != null and std.mem.eql(u8, ai_provider.?, "gemini")) {
        dialect = .generate_content;
        base = getenv(env, "GEMINI_BASE_URL") orelse "https://generativelanguage.googleapis.com/v1beta";
        key = getenv(env, "GEMINI_API_KEY") orelse die(2, "the Gemini lane needs GEMINI_API_KEY", .{});
        backend = "gemini";
        provider = "gemini";
    } else die(2, "no lane: name an endpoint with --base-url (or OPENAI_BASE_URL), or set AI_PROVIDER", .{});
    const model = args.model orelse getenv(env, "AGENT_MODEL") orelse die(2, "an endpoint named by --base-url (or OPENAI_BASE_URL) needs --model (or AGENT_MODEL): it has no default model", .{});
    const max_cost = args.max_cost orelse if (getenv(env, "AGENT_MAX_COST_USD")) |v| parseMaxCost(v) else null;

    // workspace
    var cwd_buf: [4096]u8 = undefined;
    const proc_cwd = try os.getcwd(&cwd_buf);
    const cwd_given = args.cwd orelse ".";
    const cwd_abs = if (cwd_given.len > 0 and cwd_given[0] == '/') cwd_given else try std.fmt.allocPrint(ar, "{s}/{s}", .{ proc_cwd, cwd_given });
    const root = za.workspace.canonical(ar, cwd_abs) catch die(2, "workdir {s}: not found", .{cwd_given});
    const home = getenv(env, "HOME");
    var pinned: std.ArrayList([]const u8) = .empty;
    if (getenv(env, "AGENT_CONFIG_HOME")) |v| try pinned.append(ar, v);
    if (getenv(env, "BATON_HOME")) |v| try pinned.append(ar, v);
    if (getenv(env, "XDG_DATA_HOME")) |v| try pinned.append(ar, try std.fmt.allocPrint(ar, "{s}/rust-agent", .{v}));

    // rules
    var deny: std.ArrayList(za.permissions.Rule) = .empty;
    var allow: std.ArrayList(za.permissions.Rule) = .empty;
    for ([_][]const []const u8{ args.deny.items, args.allow.items }, [_]*std.ArrayList(za.permissions.Rule){ &deny, &allow }) |given, list| for (given) |d| {
        const r = za.permissions.Rule.parse(d, "argv") orelse die(2, "an empty rule: {s}", .{za.permissions.Rule.form_text});
        if (!r.namesTool()) die(2, "`{s}` names no tool: {s}", .{ d, za.permissions.Rule.form_text });
        try list.append(ar, r);
    };
    const rules: za.permissions.Rules = .{ .allow = allow.items, .deny = deny.items };

    // host
    var collector: Collector = .{ .ar = ar };
    if (args.events) |p| {
        const z = try ar.dupeSentinel(u8, p, 0);
        collector.events_fd = os.openat(os.AT_FDCWD, z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644) catch blk: {
            stderrWrite("[events file could not be opened; continuing]\n");
            break :blk null;
        };
    }
    var transport: za.transport.Transport = undefined;
    transport.init(std.heap.smp_allocator, za.host.native_clock);
    if (args.ca_bundle) |p| {
        const pem = os.readFile(ar, try ar.dupeSentinel(u8, p, 0), 8 << 20) catch die(2, "--ca-bundle {s}: cannot read", .{p});
        transport.setCaBundlePem(pem) catch die(2, "--ca-bundle {s}: no usable certificates", .{p});
    }
    var logs: za.host.DirLogs = undefined;
    var log: ?za.host.SessionLog = null;
    const db = args.db orelse blk: {
        if (getenv(env, "XDG_DATA_HOME")) |x| break :blk try std.fmt.allocPrint(ar, "{s}/zig-agent/sessions", .{x});
        if (home) |h| break :blk try std.fmt.allocPrint(ar, "{s}/.local/share/zig-agent/sessions", .{h});
        die(2, "storage setup failed: neither XDG_DATA_HOME nor HOME is set", .{});
    };
    if (!std.mem.eql(u8, db, "none")) {
        logs = .{ .gpa = ar, .dir = db };
        za.workspace.makeParents(ar, try std.fmt.allocPrint(ar, "{s}/x", .{db})) catch {};
        log = logs.log();
    }
    const host: za.host.Host = .{
        .clock = za.host.native_clock,
        .random = za.host.native_random,
        .http = transport.http(),
        .events = collector.sink(),
        .session_log = log,
    };
    const adk_mode = args.adk != null;
    var system: ?[]const u8 = try za.context.section(ar, root, if (home) |h| try std.fmt.allocPrint(ar, "{s}/.baton/BATON.md", .{h}) else null);
    if (adk_mode) system = if (system) |s| try std.fmt.allocPrint(ar, "{s}\n\n{s}", .{ s, za.context.page_context_rule }) else za.context.page_context_rule;
    const agent = try za.agent.Agent.create(std.heap.smp_allocator, host, .{
        .endpoint = .{ .dialect = dialect, .base_url = base, .key = key },
        .model = model,
        .scope = if (adk_mode) "sdk" else "cli",
        .system_prompt = system,
        .max_iterations = args.max_iterations,
        .max_output_tokens = args.max_output_tokens orelse 128_000,
        .context_window = args.context_window,
        .effort = args.effort,
        .max_cost_usd = max_cost,
        .workdir_display = cwd_given,
    });
    agent.rules = rules;
    if (args.stop_with_stdin) agent.stopWith(0);
    agent.tier = args.tools;
    agent.workdir = root;
    collector.agent = agent;
    var bctx: za.builtins.Context = .{
        .w = .{ .root = root, .home = home, .pinned_homes = pinned.items, .env = env, .rules = rules },
        .random = za.host.native_random.fill,
        .mono_ns = za.host.native_clock.mono_ns,
        .web = &transport,
    };
    if (args.tools != .none) {
        var reg: za.tools.Registry = .{};
        try za.builtins.register(&reg, ar, &bctx);
        if (!args.stop_with_stdin and args.base_url != null) if (ownProgram(ar, env, argv[0])) |program| {
            const helpers = try ar.create(za.helpers.Helpers);
            const flags = try helperFlags(ar, &args, model, deny.items, allow.items);
            helpers.* = .{
                .agent = agent,
                .ctx = &bctx,
                .program = program,
                .flags = if (key == null) flags else try std.mem.concat(ar, []const u8, &.{ flags, &.{ "--api-key-env", helper_key } }),
                .key = if (key) |k| try std.fmt.allocPrint(ar, "{s}={s}", .{ helper_key, k }) else null,
                .web = args.tools != .ro,
            };
            try reg.add(ar, try za.helpers.tool(ar, helpers));
        };
        for (reg.list.items) |t| {
            if (args.only_tools) |only| {
                var keep = false;
                var oi = std.mem.splitScalar(u8, only, ',');
                while (oi.next()) |n| if (std.mem.eql(u8, std.mem.trim(u8, n, " "), t.name)) {
                    keep = true;
                };
                if (!keep) continue;
            }
            try agent.addTool(t);
        }
    }

    var translator: za.adk.Translator = undefined;
    var app: []const u8 = "";
    var user: []const u8 = "";
    if (adk_mode) {
        const colon = std.mem.indexOfScalar(u8, args.adk.?, ':') orelse args.adk.?.len;
        app = args.adk.?[0..colon];
        user = if (colon < args.adk.?.len) args.adk.?[colon + 1 ..] else "user";
        translator = za.adk.Translator.init(ar, app, host);
        collector.adk = &translator;
        if (args.session == null) {
            var idb: [36]u8 = undefined;
            host.uuid(&idb);
            args.session = try ar.dupe(u8, &idb);
        }
    }

    // seed the usage baseline from a stored session
    if (args.session) |sid| if (log) |l| if (l.exists(l.ctx, sid)) {
        const s = agent.openSession(sid) catch die(1, "send failed: storage: could not open session {s}", .{sid});
        const t = if (args.confirm_action != null) s.turnStartTotals() else s.totals();
        collector.base_in = t.tokens_in;
        collector.base_out = t.tokens_out;
        collector.base_cost = t.cost;
        collector.prev_cost = t.cost;
    };

    var parked: ?struct { st: Staged, reason: []const u8, destructive: bool } = null;
    var host_error: ?[]const u8 = null;
    var queue: std.ArrayList(Staged) = .empty;
    var resumed_descriptions = false;
    if (args.confirm_action) |aid| {
        const s = agent.openSession(args.session.?) catch die(1, "no staged action '{s}' in session {s} — it may have expired or been decided already", .{ aid, args.session.? });
        const pend = try s.pending(ar);
        var found = false;
        for (pend) |p| {
            if (std.mem.eql(u8, p.id, aid)) found = true;
            try queue.append(ar, .{ .id = p.id, .tool = p.tool, .input = p.input, .description = recomputed(ar, p.tool, p.input) });
        }
        if (!found) {
            host_error = try std.fmt.allocPrint(ar, "no staged action '{s}' in session {s} — it may have expired or been decided already", .{ aid, args.session.? });
        }
        resumed_descriptions = true;
    } else {
        _ = agent.send(args.session, args.prompt.?) catch |e| {
            host_error = try std.fmt.allocPrint(ar, "send failed: {s}", .{agent.last_error orelse @errorName(e)});
        };
        try queue.appendSlice(ar, collector.staged.items);
        collector.staged.clearRetainingCapacity();
    }

    // the drain: FIFO, the verdict for the named action, else the matrix
    var qi: usize = 0;
    while (host_error == null and qi < queue.items.len) : (qi += 1) {
        const st = queue.items[qi];
        const sid = agent.sessionId().?;
        var decision: za.agent.Decision = undefined;
        var log_reason: ?[]const u8 = null;
        const tool = agent.registry.get(st.tool);
        const is_shell = std.mem.eql(u8, st.tool, "run_command");
        const stages = if (is_shell) try za.exec.stagesOf(ar, st.input) else &[_][]const []const u8{};
        const display = try za.permissions.display(ar, stages);
        const verdict: za.guard.Verdict = if (is_shell) try za.guard.evaluate(ar, stages, display, home, za.guard.defaults) else .allow;
        if (args.confirm_action != null and std.mem.eql(u8, st.id, args.confirm_action.?)) {
            decision = if (args.decision.?) .{ .confirm = .{} } else .{ .reject = .{ .reason = "User rejected this action." } };
            if (!args.decision.?) log_reason = "User rejected this action.";
        } else {
            const prim = agent.primaryFor(ar, st.tool, tool, st.input);
            const rd = try za.permissions.decide(ar, rules, st.tool, prim);
            if (rd == .deny) stderrWrite(try std.fmt.allocPrint(ar, "[denied {s} by permission rule \"{s}\"]\n", .{ st.tool, rd.deny }));
            const of = json.getStr(st.input, "output_file");
            const auto_safe = if (is_shell) try za.guard.autoSafe(ar, stages, display, home, za.guard.defaults, .{}) else false;
            const choice = try za.permissions.matrix(ar, args.tools, args.park, rd, .{ .tool = st.tool, .is_shell = is_shell, .output_file = of, .verdict = verdict, .auto_safe = auto_safe });
            switch (choice) {
                .confirm => decision = .{ .confirm = .{} },
                .reject => |why| {
                    decision = .{ .reject = .{ .reason = why } };
                    log_reason = why;
                },
                .park => |why| {
                    parked = .{ .st = st, .reason = why, .destructive = verdict == .needs_approval and !za.guard.isHistory(verdict.needs_approval) };
                    break;
                },
            }
        }
        const before = collector.staged.items.len;
        // the card is logged before the turn it resumes logs its own calls
        try collector.actions.append(ar, .{ .tool = st.tool, .description = st.description, .decision = if (decision == .confirm) "confirmed" else "rejected", .reason = log_reason });
        if (decision == .confirm) collector.noteEdit(st.tool, st.input);
        if (!args.json_out) stderrWrite(try std.fmt.allocPrint(ar, "[auto-{s} {s} — {s}]\n", .{ if (decision == .confirm) "confirm" else "reject", st.tool, st.description }));
        _ = agent.confirm(sid, st.id, decision) catch |e| {
            host_error = try std.fmt.allocPrint(ar, "confirm failed: {s}", .{agent.last_error orelse @errorName(e)});
            break;
        };
        try queue.appendSlice(ar, collector.staged.items[before..]);
        collector.staged.shrinkRetainingCapacity(before);
    }
    if (adk_mode) {
        translator.finish();
        try writeAdk(ar, &translator, agent, args, app, user);
    }
    if (agent.store) |s| s.sync();

    var out = json.Out.init(ar);
    if (parked) |p| {
        try out.raw("{\"parked\":{\"action_id\":");
        try out.str(p.st.id);
        try out.raw(",\"session_id\":");
        try out.str(agent.sessionId() orelse "");
        try out.raw(",\"tool\":");
        try out.str(p.st.tool);
        try out.raw(",\"description\":");
        try out.str(p.st.description);
        try out.raw(",\"reason\":");
        try out.str(p.reason);
        try out.raw(",\"destructive\":");
        try out.boolean(p.destructive);
        try out.byte('}');
        if (args.json_out) {
            try out.raw(",\"text\":");
            try out.str(collector.text.items);
            try out.raw(",\"actions\":");
            try writeActions(&out, collector.actions.items);
            try out.raw(",\"ticks\":[],\"chronos_warnings\":[]");
        } else stderrWrite(try std.fmt.allocPrint(ar, "[parked {s} — {s} — resume with --confirm-action {s} --session {s}]\n", .{ p.st.tool, p.st.description, p.st.id, agent.sessionId() orelse "" }));
        try out.byte('}');
        try os.writeAll(out_fd, out.items());
        return 3;
    }
    if (host_error) |e| {
        if (args.json_out) {
            try out.raw("{\"ok\":false,\"outcome\":");
            try out.optStr(collector.last_done);
            try out.raw(",\"text\":");
            try out.str(collector.text.items);
            try out.raw(",\"error\":");
            try out.str(e);
            try out.byte('}');
            try os.writeAll(out_fd, out.items());
        } else stderrWrite(try std.fmt.allocPrint(ar, "error: {s}\n", .{e}));
        return 1;
    }
    const ok = collector.errors.items.len == 0;
    if (args.json_out) {
        try out.raw("{\"ok\":");
        try out.boolean(ok);
        try out.raw(",\"outcome\":");
        try out.optStr(collector.last_done);
        try out.raw(",\"result\":null,\"last_rejection\":null,\"text\":");
        try out.str(collector.text.items);
        try out.raw(",\"model\":");
        try out.str(if (agent.store) |s| s.model else model);
        try out.raw(",\"session_id\":");
        try out.optStr(agent.sessionId());
        try out.raw(",\"backend\":");
        try out.str(backend);
        try out.raw(",\"provider\":");
        try out.str(provider);
        try out.raw(",\"tools\":");
        try out.str(args.tools_text);
        try out.raw(",\"usage\":{\"input\":");
        try out.int((collector.last_in orelse collector.base_in) - collector.base_in);
        try out.raw(",\"output\":");
        try out.int((collector.last_out orelse collector.base_out) - collector.base_out);
        try out.raw(",\"cache_read\":");
        try out.int(collector.cache_read);
        try out.raw(",\"cost_usd\":");
        try out.float(collector.cost_sum);
        try out.raw(",\"cost_unpriced\":");
        try out.boolean(collector.unpriced);
        try out.raw("},\"actions\":");
        try writeActions(&out, collector.actions.items);
        try out.raw(",\"ticks\":[],\"chronos_warnings\":[],\"refusal\":");
        try out.optStr(collector.refusal);
        try out.raw(",\"errors\":[");
        for (collector.errors.items, 0..) |e, i| {
            if (i > 0) try out.byte(',');
            try out.str(e);
        }
        const v = verification(ar, collector.edits.items);
        try out.raw("],\"verification\":{\"summary\":");
        try out.str(v.summary);
        try out.raw(",\"code_edits\":");
        try out.int(v.code_edits);
        try out.raw(",\"verified\":");
        try out.boolean(v.code_edits == 0);
        try out.raw(",\"bounced\":false},\"kept_running\":[]}");
        try os.writeAll(out_fd, out.items());
    } else {
        try os.writeAll(out_fd, collector.text.items);
        if (collector.text.items.len > 0) try os.writeAll(out_fd, "\n");
        for (collector.errors.items) |e| stderrWrite(try std.fmt.allocPrint(ar, "error: {s}\n", .{e}));
        if (log != null) if (agent.sessionId()) |sid| stderrWrite(try std.fmt.allocPrint(ar, "[session {s} — resume with --session]\n", .{sid}));
    }
    // an ADK host reports the run's failure in band (errorCode), not in its exit
    return if (ok or adk_mode) 0 else 1;
}

/// The variable a helper finds the provider's key in.
const helper_key = "ZIG_AGENT_HELPER_KEY";

/// The file this process runs from, by the name it was started with.
fn ownProgram(ar: Allocator, env: anytype, name: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return absolute(ar, name) catch null;
    }
    var it = std.mem.splitScalar(u8, getenv(env, "PATH") orelse return null, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const full = std.fmt.allocPrintSentinel(ar, "{s}/{s}", .{ dir, name }, 0) catch return null;
        const st = os.fstatat(os.AT_FDCWD, full, true) catch continue;
        if (st.kind == .file and (st.mode & 0o111) != 0) return full;
    }
    return null;
}

/// An existing path with every link and `..` resolved; a relative one starts at this process's folder.
fn absolute(ar: Allocator, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '/') return za.workspace.canonical(ar, path);
    var buf: [4096]u8 = undefined;
    return za.workspace.canonical(ar, try std.fmt.allocPrint(ar, "{s}/{s}", .{ try os.getcwd(&buf), path }));
}

/// What a helper has in common with this run. Of the allow rules only those for `web_page`: the
/// others may let a command write.
fn helperFlags(ar: Allocator, args: *const Args, model: []const u8, deny: []const za.permissions.Rule, allow: []const za.permissions.Rule) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(ar, &.{ "--base-url", args.base_url.?, "--model", model });
    if (args.api_format) |x| try out.appendSlice(ar, &.{ "--api-format", x });
    if (args.effort) |x| try out.appendSlice(ar, &.{ "--effort", x });
    if (args.ca_bundle) |x| try out.appendSlice(ar, &.{ "--ca-bundle", absolute(ar, x) catch x });
    for (deny) |r| try out.appendSlice(ar, &.{ "--deny", r.raw });
    for (allow) |r| if (std.mem.eql(u8, r.tool_glob, "web_page")) try out.appendSlice(ar, &.{ "--allow", r.raw });
    return out.items;
}

/// The verification block: verify-on-stop is not built, so code edits are
/// reported unverified.
fn verification(ar: Allocator, edits: []const []const u8) struct { summary: []const u8, code_edits: usize } {
    var code_edits: usize = 0;
    for (edits) |p| if (!isDoc(p)) {
        code_edits += 1;
    };
    if (edits.len == 0) return .{ .summary = "no file edits", .code_edits = 0 };
    if (code_edits == 0) return .{ .summary = std.fmt.allocPrint(ar, "doc-only edits ({d})", .{edits.len}) catch "doc-only edits", .code_edits = 0 };
    return .{ .summary = std.fmt.allocPrint(ar, "code edits ({d}), not verified (verify-on-stop is not built)", .{code_edits}) catch "code edits, not verified", .code_edits = code_edits };
}

fn writeActions(out: *json.Out, acts: []const ActionLog) !void {
    try out.byte('[');
    for (acts, 0..) |a, i| {
        if (i > 0) try out.byte(',');
        try out.raw("{\"tool\":");
        try out.str(a.tool);
        try out.raw(",\"description\":");
        try out.str(a.description);
        try out.raw(",\"decision\":");
        try out.str(a.decision);
        try out.raw(",\"reason\":");
        try out.optStr(a.reason);
        try out.byte('}');
    }
    try out.byte(']');
}

fn writeAdk(ar: Allocator, t: *za.adk.Translator, agent: *za.agent.Agent, args: Args, app: []const u8, user: []const u8) !void {
    if (args.adk_sse) |p| try os.writeFile(try ar.dupeSentinel(u8, p, 0), t.sse.items, false);
    if (args.adk_trace) |p| try os.writeFile(try ar.dupeSentinel(u8, p, 0), try t.traceJson(ar), false);
    if (args.adk_session) |p| {
        const s = agent.store orelse return;
        try os.writeFile(try ar.dupeSentinel(u8, p, 0), try za.adk.sessionJson(ar, s, &agent.registry, app, user, agent.host), false);
    }
}
