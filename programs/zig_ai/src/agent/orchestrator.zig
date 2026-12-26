// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Orchestrator - Architect/Worker task DAG execution engine
//!
//! Phase 1: ARCHITECT - An expensive AI explores the codebase and produces a task DAG
//! Phase 2: VALIDATE  - Parse and validate the DAG (cycle detection, dep resolution)
//! Phase 3: EXECUTE   - Cheap worker AIs execute tasks in dependency order

const std = @import("std");
const shown = @import("tools/arguments.zig");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const executor = @import("executor.zig");
const task_graph = @import("task_graph.zig");
const plan_tasks = @import("tools/plan_tasks.zig");
const session_mod = @import("session.zig");
const audit_mod = @import("audit.zig");
const pricing = @import("pricing.zig");
const security = @import("security/mod.zig");
const Timer = @import("../timer.zig").Timer;

pub const OrchestratorError = error{
    ArchitectFailed,
    NoPlanProduced,
    PlanValidationFailed,
    WorkerFailed,
    CostLimitExceeded,
    OutOfMemory,
};

pub const OrchestratorResult = struct {
    success: bool,
    tasks_completed: u32,
    tasks_failed: u32,
    tasks_skipped: u32,
    total_input_tokens: u32,
    total_output_tokens: u32,
    total_cost_usd: f64,
    plan_path: ?[]const u8,
    summary: []const u8,
    allocator: Allocator,

    pub fn deinit(self: *OrchestratorResult) void {
        self.allocator.free(self.summary);
        if (self.plan_path) |p| self.allocator.free(p);
    }
};

/// Event types emitted by the orchestrator for real-time progress
pub const OrchestratorEvent = union(enum) {
    phase_start: struct { phase: []const u8 },
    architect_turn: struct { turn: u32 },
    plan_accepted: struct { task_count: u32, execution_order: []const u8 },
    worker_start: struct { task_id: []const u8, provider: []const u8 },
    worker_complete: struct { task_id: []const u8, success: bool, duration_ms: u64 },
    worker_skipped: struct { task_id: []const u8, reason: []const u8 },
    cost_update: struct { total_usd: f64 },
    orchestration_complete: struct { success: bool },
};

pub const OrchestratorEventCallback = ?*const fn (OrchestratorEvent) void;

/// Default event handler - prints formatted output to stderr
fn defaultOrchestratorEventHandler(event: OrchestratorEvent) void {
    switch (event) {
        .phase_start => |e| std.debug.print("\n[orchestrator] Phase: {s}\n", .{e.phase}),
        .architect_turn => |e| std.debug.print("[architect] Turn {d}...\n", .{e.turn}),
        .plan_accepted => |e| std.debug.print("[orchestrator] Plan accepted: {d} tasks. Order: {f}\n", .{ e.task_count, shown.line(e.execution_order) }),
        .worker_start => |e| std.debug.print("\n[worker:{f}] Starting ({f})...\n", .{ shown.line(e.task_id), shown.line(e.provider) }),
        .worker_complete => |e| {
            const symbol: []const u8 = if (e.success) "completed" else "FAILED";
            std.debug.print("[worker:{f}] {s} ({d}ms)\n", .{ shown.line(e.task_id), symbol, e.duration_ms });
        },
        .worker_skipped => |e| std.debug.print("[worker:{f}] Skipped: {f}\n", .{ shown.line(e.task_id), shown.line(e.reason) }),
        .cost_update => |e| {
            var buf: [64]u8 = undefined;
            std.debug.print("[orchestrator] Running cost: {s}\n", .{pricing.formatCost(&buf, e.total_usd)});
        },
        .orchestration_complete => |e| {
            const status: []const u8 = if (e.success) "SUCCESS" else "PARTIAL";
            std.debug.print("\n[orchestrator] Orchestration {s}\n", .{status});
        },
    }
}

pub const Orchestrator = struct {
    allocator: Allocator,
    agent_config: config.AgentConfig,
    orch_config: config.OrchestratorConfig,
    on_event: OrchestratorEventCallback,
    audit: ?audit_mod.AuditLog,
    /// Spent so far, by the architect and all workers.
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    cost_usd: f64 = 0,
    /// The configuration's read-only paths and `kept`.
    readonly: std.ArrayListUnmanaged([]const u8) = .empty,
    kept: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn init(
        allocator: Allocator,
        agent_config: config.AgentConfig,
        orch_config: config.OrchestratorConfig,
    ) !Orchestrator {
        var self: Orchestrator = .{
            .allocator = allocator,
            .agent_config = agent_config,
            .orch_config = orch_config,
            .on_event = &defaultOrchestratorEventHandler,
            .audit = null,
        };
        errdefer self.deinit();
        try self.readonly.appendSlice(allocator, agent_config.sandbox.readonly_paths);
        if (orch_config.audit_log) {
            const path = try self.ownPath(orch_config.audit_path, "audit.jsonl");
            defer allocator.free(path);
            self.audit = audit_mod.AuditLog.init(allocator, path) catch |err| {
                std.debug.print("The audit log {f} cannot be written\n", .{shown.line(path)});
                return err;
            };
            try self.keepFromAgents(path);
        }
        return self;
    }

    fn ownPath(self: *const Orchestrator, given: ?[]const u8, name: []const u8) ![]const u8 {
        if (given) |p| return self.allocator.dupe(u8, p);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.agent_config.sandbox.root, name });
    }

    /// Plan and audit log usually lie in the sandbox, and tell what the agents did there. From
    /// here on the agents can read this file and not change it. It has to exist.
    fn keepFromAgents(self: *Orchestrator, path: []const u8) !void {
        const real = try security.canonicalizePath(self.allocator, path);
        errdefer self.allocator.free(real);
        const root = try security.canonicalizePath(self.allocator, self.agent_config.sandbox.root);
        defer self.allocator.free(root);
        if (!security.isPathWithinRoot(real, root)) return self.allocator.free(real);
        try self.kept.append(self.allocator, real);
        try self.readonly.append(self.allocator, real);
    }

    pub fn deinit(self: *Orchestrator) void {
        if (self.audit) |*a| a.deinit();
        for (self.kept.items) |p| self.allocator.free(p);
        self.kept.deinit(self.allocator);
        self.readonly.deinit(self.allocator);
    }

    /// Run the full orchestration: architect -> validate -> execute workers
    pub fn run(self: *Orchestrator, goal: []const u8) !OrchestratorResult {
        if (self.audit) |*a| a.logPhase("start", goal);

        // Phase 1: Architect
        if (self.on_event) |emit| emit(.{ .phase_start = .{ .phase = "ARCHITECT" } });
        if (self.audit) |*a| a.logPhase("architect", "starting");

        if (try self.unpriced(self.orch_config.architect_provider, self.orch_config.architect_model)) |why| return self.stopped(why);
        var graph = self.runArchitect(goal) catch |err| {
            if (self.audit) |*a| a.logPhase("architect_failed", @errorName(err));
            return self.stopped(try std.fmt.allocPrint(self.allocator, "Architect phase failed: {t}", .{err}));
        };
        defer graph.deinit();

        // Phase 2: Validate (already done in plan_tasks tool, but double-check)
        if (self.on_event) |emit| emit(.{ .phase_start = .{ .phase = "VALIDATE" } });

        graph.validate() catch return self.stopped(try self.allocator.dupe(u8, "Plan validation failed"));

        const exec_summary = try graph.executionSummary(self.allocator);
        defer self.allocator.free(exec_summary);

        if (self.on_event) |emit| emit(.{ .plan_accepted = .{
            .task_count = @intCast(graph.tasks.items.len),
            .execution_order = exec_summary,
        } });

        // Save plan if configured
        var plan_path: ?[]const u8 = null;
        if (self.orch_config.save_plan) {
            const path = try self.ownPath(self.orch_config.plan_path, "plan.json");
            errdefer self.allocator.free(path);
            var sess = try session_mod.Session.create(self.allocator, goal, &graph);
            defer sess.deinit();
            sess.save(path) catch |err| {
                std.debug.print("The plan {f} cannot be written\n", .{shown.line(path)});
                return err;
            };
            try self.keepFromAgents(path);
            plan_path = path;
        }

        // Phase 3: Execute workers
        if (self.on_event) |emit| emit(.{ .phase_start = .{ .phase = "EXECUTE" } });
        if (self.audit) |*a| a.logPhase("execute", "starting workers");

        return self.executeTaskGraph(&graph, plan_path, goal);
    }

    /// Do what is left of a saved plan, and save in the same file what has been done.
    pub fn resumeSession(self: *Orchestrator, path: []const u8) !OrchestratorResult {
        var sess = try session_mod.Session.load(self.allocator, path);
        defer sess.deinit();
        if (self.audit) |*a| a.logPhase("resume", "loading plan");
        var graph = task_graph.TaskGraph.parseSaved(self.allocator, sess.plan_json) catch
            return self.stopped(try self.allocator.dupe(u8, "Failed to parse plan JSON"));
        defer graph.deinit();
        graph.validate() catch return self.stopped(try self.allocator.dupe(u8, "Plan validation failed"));

        try self.keepFromAgents(path);
        if (self.on_event) |emit| emit(.{ .phase_start = .{ .phase = "EXECUTE (resume)" } });
        const kept_path = if (self.orch_config.save_plan) try self.allocator.dupe(u8, path) else null;
        return self.executeTaskGraph(&graph, kept_path, sess.goal);
    }

    /// Carry out a plan from its start
    pub fn runFromPlan(self: *Orchestrator, plan_json: []const u8) !OrchestratorResult {
        if (self.audit) |*a| a.logPhase("resume", "loading plan");

        var graph = task_graph.TaskGraph.parseFromJson(self.allocator, plan_json) catch
            return self.stopped(try self.allocator.dupe(u8, "Failed to parse plan JSON"));
        defer graph.deinit();

        graph.validate() catch return self.stopped(try self.allocator.dupe(u8, "Plan validation failed"));

        if (self.on_event) |emit| emit(.{ .phase_start = .{ .phase = "EXECUTE (resume)" } });

        return self.executeTaskGraph(&graph, null, "");
    }

    /// Nothing was carried out. Takes `summary`.
    fn stopped(self: *Orchestrator, summary: []const u8) OrchestratorResult {
        return .{
            .success = false,
            .tasks_completed = 0,
            .tasks_failed = 0,
            .tasks_skipped = 0,
            .total_input_tokens = self.input_tokens,
            .total_output_tokens = self.output_tokens,
            .total_cost_usd = self.cost_usd,
            .plan_path = null,
            .summary = summary,
            .allocator = self.allocator,
        };
    }

    /// Spending cannot be held to a limit that cannot be measured. Null if it can, or if there
    /// is no limit.
    fn unpriced(self: *Orchestrator, provider: []const u8, model: ?[]const u8) !?[]const u8 {
        const name = model orelse getDefaultModel(provider);
        if (self.orch_config.max_cost_usd <= 0 or pricing.calculateCost(name, 0, 0) != null) return null;
        return try std.fmt.allocPrint(self.allocator, "{f} has no known price, so the cost limit cannot be kept", .{shown.line(name)});
    }

    fn remaining(self: *const Orchestrator) ?f64 {
        return if (self.orch_config.max_cost_usd > 0) self.orch_config.max_cost_usd - self.cost_usd else null;
    }

    fn count(self: *Orchestrator, agent: *const executor.AgentExecutor) void {
        self.input_tokens +|= agent.input_tokens;
        self.output_tokens +|= agent.output_tokens;
        self.cost_usd += agent.spent() orelse 0;
    }

    /// Phase 1: Run the architect agent to produce a task DAG
    fn runArchitect(self: *Orchestrator, goal: []const u8) !task_graph.TaskGraph {
        // Clear any previous captured plan
        plan_tasks.clearCapturedPlan();

        // Build architect-specific config
        var arch_config = self.agent_config;
        arch_config.provider = .{
            .name = self.orch_config.architect_provider,
            .model = self.orch_config.architect_model,
            .max_tokens = 64000,
            .max_turns = self.orch_config.architect_max_turns,
            .temperature = 0.7,
        };

        arch_config.sandbox.readonly_paths = self.readonly.items;

        // Enable plan_tasks tool + read-only tools for architect
        const architect_tools = &[_][]const u8{
            "read_file", "list_files", "search_files", "grep", "cat", "find", "plan_tasks",
        };
        arch_config.tools.enabled = architect_tools;

        // Set architect system prompt
        arch_config.system_prompt =
            \\You are an AI architect. Your job is to explore a codebase and design a task execution plan.
            \\
            \\INSTRUCTIONS:
            \\1. First, explore the codebase using read-only tools (list_files, read_file, grep, etc.)
            \\2. Understand the project structure, patterns, and existing code
            \\3. Design a task DAG (directed acyclic graph) that breaks the goal into subtasks
            \\4. Call the plan_tasks tool EXACTLY ONCE with your complete plan
            \\
            \\TASK DESIGN GUIDELINES:
            \\- Each task should be self-contained and achievable by a single agent
            \\- Use dependencies to express ordering constraints
            \\- Choose the right provider/model for each task:
            \\  - Simple tasks (create files, copy): use "claude" with model "claude-haiku-5-5"
            \\  - Complex tasks (implement logic, refactor): use "claude" with model "claude-sonnet-5-6"
            \\  - Tasks needing web info: use "grok" for web search capability
            \\- Assign appropriate tools to each task (read_file, write_file, execute_command, etc.)
            \\- Keep tasks focused — one task per logical unit of work
            \\- Include a final verification/test task when appropriate
        ;

        // Create and run the architect executor
        var arch_executor = executor.AgentExecutor.init(self.allocator, arch_config) catch {
            return OrchestratorError.ArchitectFailed;
        };
        defer arch_executor.deinit();

        // Wrap the architect event handler
        arch_executor.on_event = &defaultArchitectEventHandler;
        arch_executor.max_cost_usd = self.remaining();
        defer self.count(&arch_executor);

        const task_prompt = std.fmt.allocPrint(self.allocator,
            \\GOAL: {s}
            \\
            \\Explore the codebase and design a task plan to achieve this goal.
            \\Call plan_tasks with your complete plan when ready.
        , .{goal}) catch return OrchestratorError.OutOfMemory;
        defer self.allocator.free(task_prompt);

        var result = arch_executor.run(task_prompt) catch |err| return switch (err) {
            error.CostLimitReached => error.CostLimitReached,
            else => OrchestratorError.ArchitectFailed,
        };
        defer result.deinit();

        // Check if plan_tasks was called and captured a plan
        if (plan_tasks.captured_plan) |*plan| {
            // Move ownership: take the plan, null out the module var
            const graph = plan.*;
            plan_tasks.captured_plan = null;
            return graph;
        }

        return OrchestratorError.NoPlanProduced;
    }

    /// Phase 3: Execute all tasks in the graph in dependency order
    fn executeTaskGraph(self: *Orchestrator, graph: *task_graph.TaskGraph, plan_path: ?[]const u8, goal: []const u8) !OrchestratorResult {
        if (graph.tasks.items.len > self.orch_config.max_tasks) {
            return OrchestratorResult{
                .success = false,
                .tasks_completed = 0,
                .tasks_failed = 0,
                .tasks_skipped = @intCast(graph.tasks.items.len),
                .total_input_tokens = self.input_tokens,
                .total_output_tokens = self.output_tokens,
                .total_cost_usd = self.cost_usd,
                .plan_path = plan_path,
                .summary = try std.fmt.allocPrint(self.allocator, "The plan has {d} tasks, and max_tasks is {d}", .{ graph.tasks.items.len, self.orch_config.max_tasks }),
                .allocator = self.allocator,
            };
        }

        const order = try graph.topologicalSort(self.allocator);
        defer self.allocator.free(order);

        var completed: u32 = 0;
        var failed: u32 = 0;
        var skipped: u32 = 0;

        for (order) |idx| {
            const task = &graph.tasks.items[idx];

            // Check if dependencies are met
            if (graph.hasDependencyFailed(task)) {
                task.status = .skipped;
                skipped += 1;
                if (self.on_event) |emit| emit(.{ .worker_skipped = .{
                    .task_id = task.id,
                    .reason = "dependency failed",
                } });
                if (self.audit) |*a| a.logTaskStatus(task.id, "skipped", 0, 0, 0);
                continue;
            }

            // Skip already completed tasks (resume support)
            if (task.status == .completed) {
                completed += 1;
                continue;
            }

            const who = self.whoFor(task);
            const why: ?[]const u8 = if (self.orch_config.max_cost_usd > 0 and self.cost_usd >= self.orch_config.max_cost_usd)
                try self.allocator.dupe(u8, "cost limit reached")
            else
                try self.unpriced(who.name, who.model);
            if (why) |reason| {
                defer self.allocator.free(reason);
                task.status = .skipped;
                skipped += 1;
                if (self.on_event) |emit| emit(.{ .worker_skipped = .{ .task_id = task.id, .reason = reason } });
                if (self.audit) |*a| a.logTaskStatus(task.id, "skipped", 0, 0, 0);
                continue;
            }

            // Run the worker
            if (self.on_event) |emit| emit(.{ .worker_start = .{
                .task_id = task.id,
                .provider = who.name,
            } });

            var timer = try Timer.start();
            task.status = .running;

            self.runWorker(graph, task) catch {
                task.status = .failed;
                task.error_msg = "Worker execution error";
            };

            const elapsed_ns = timer.read();
            const elapsed_ms = elapsed_ns / std.time.ns_per_ms;
            task.duration_ns = elapsed_ns;

            if (task.status == .completed) {
                completed += 1;
            } else {
                failed += 1;
            }

            if (self.on_event) |emit| {
                emit(.{ .worker_complete = .{
                    .task_id = task.id,
                    .success = task.status == .completed,
                    .duration_ms = elapsed_ms,
                } });
                emit(.{ .cost_update = .{ .total_usd = self.cost_usd } });
            }

            if (self.audit) |*a| {
                a.logTaskStatus(
                    task.id,
                    task.status.toString(),
                    task.input_tokens,
                    task.output_tokens,
                    elapsed_ms,
                );
            }

            // Update saved plan after each task
            if (self.orch_config.save_plan) {
                if (plan_path) |pp| {
                    self.saveProgress(goal, graph, pp) catch
                        std.debug.print("The plan {f} cannot be written, and doesn't have what was done\n", .{shown.line(pp)});
                }
            }
        }

        const all_success = failed == 0 and skipped == 0;

        if (self.on_event) |emit| emit(.{ .orchestration_complete = .{ .success = all_success } });
        if (self.audit) |*a| {
            const status: []const u8 = if (all_success) "success" else "partial";
            a.logPhase("complete", status);
        }

        // Build summary
        var cost_buf: [64]u8 = undefined;
        const summary = std.fmt.allocPrint(self.allocator,
            \\Orchestration complete: {d} completed, {d} failed, {d} skipped
            \\Tokens: {d} input, {d} output
            \\Cost: {s}
        , .{
            completed,
            failed,
            skipped,
            self.input_tokens,
            self.output_tokens,
            pricing.formatCost(&cost_buf, self.cost_usd),
        }) catch try self.allocator.dupe(u8, "Orchestration complete");

        return OrchestratorResult{
            .success = all_success,
            .tasks_completed = completed,
            .tasks_failed = failed,
            .tasks_skipped = skipped,
            .total_input_tokens = self.input_tokens,
            .total_output_tokens = self.output_tokens,
            .total_cost_usd = self.cost_usd,
            .plan_path = plan_path,
            .summary = summary,
            .allocator = self.allocator,
        };
    }

    fn saveProgress(self: *Orchestrator, goal: []const u8, graph: *const task_graph.TaskGraph, path: []const u8) !void {
        var sess = try session_mod.Session.create(self.allocator, goal, graph);
        defer sess.deinit();
        sess.total_input_tokens = self.input_tokens;
        sess.total_output_tokens = self.output_tokens;
        try sess.save(path);
    }

    fn commonTools(enabled: []const []const u8, wanted: []const []const u8, buf: [][]const u8) []const []const u8 {
        var n: usize = 0;
        for (enabled) |e| {
            for (wanted) |w| {
                if (!std.mem.eql(u8, e, w)) continue;
                if (n == buf.len) return buf;
                buf[n] = e;
                n += 1;
                break;
            }
        }
        return buf[0..n];
    }

    /// The plan may choose; what it leaves open is the options' to say.
    fn whoFor(self: *const Orchestrator, task: *const task_graph.TaskNode) struct { name: []const u8, model: ?[]const u8 } {
        const name = if (task.provider.len > 0) task.provider else self.orch_config.worker_provider;
        const usual = if (std.mem.eql(u8, name, self.orch_config.worker_provider)) self.orch_config.worker_model else null;
        return .{ .name = name, .model = task.model orelse usual };
    }

    /// Execute a single worker task
    fn runWorker(self: *Orchestrator, graph: *task_graph.TaskGraph, task: *task_graph.TaskNode) !void {
        // Build context from upstream completed tasks
        const context = graph.buildContext(self.allocator, task.id) catch "";
        defer if (context.len > 0) self.allocator.free(context);

        // Build worker config
        var worker_config = self.agent_config;
        const who = self.whoFor(task);
        worker_config.provider = .{
            .name = who.name,
            .model = who.model,
            .max_tokens = 64000,
            .max_turns = @min(task.max_turns, self.orch_config.worker_max_turns),
            .temperature = 0.7,
        };

        worker_config.sandbox.readonly_paths = self.readonly.items;

        // The plan is a model's: it can take tools away, and give none that the configuration
        // doesn't.
        var tool_buf: [64][]const u8 = undefined;
        if (task.tools.len > 0) {
            worker_config.tools.enabled = commonTools(self.agent_config.tools.enabled, task.tools, &tool_buf);
        }

        // Create executor
        var worker_executor = executor.AgentExecutor.init(self.allocator, worker_config) catch {
            task.status = .failed;
            task.error_msg = "Failed to initialize worker executor";
            return;
        };
        defer worker_executor.deinit();

        // Inject context from upstream tasks
        if (context.len > 0) {
            worker_executor.context_injection = context;
        }

        worker_executor.max_cost_usd = self.remaining();
        defer {
            self.count(&worker_executor);
            task.input_tokens = worker_executor.input_tokens;
            task.output_tokens = worker_executor.output_tokens;
        }
        var result = worker_executor.run(task.prompt) catch |err| {
            task.status = .failed;
            task.error_msg = if (err == error.CostLimitReached) "cost limit reached" else "Worker agent returned error";
            return;
        };
        defer result.deinit();

        // Store results
        task.status = if (result.success) .completed else .failed;
        task.result = self.allocator.dupe(u8, result.final_response) catch null;

        // Track the allocated result string
        if (task.result) |r| {
            graph._strings.append(self.allocator, r) catch {};
        }
    }
};

fn defaultArchitectEventHandler(event: executor.ToolEvent) void {
    switch (event) {
        .turn_start => |e| std.debug.print("[architect] Turn {d}...\n", .{e.turn}),
        .tool_start => |e| std.debug.print("[architect] {f}\n", .{shown.line(e.name)}),
        .tool_complete => |e| {
            const symbol: []const u8 = if (e.success) "done" else "failed";
            std.debug.print("[architect] {f} {s} ({d}ms)\n", .{ shown.line(e.name), symbol, e.duration_ms });
        },
        .turn_complete => {},
    }
}

const getDefaultModel = @import("../config.zig").defaultModel;

test "a plan gives a worker no tool that the configuration doesn't" {
    var buf: [2][]const u8 = undefined;
    const got = Orchestrator.commonTools(&.{ "cat", "grep", "find" }, &.{ "rm", "find", "cat", "cat", "execute_command" }, &buf);
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings("cat", got[0]);
    try std.testing.expectEqualStrings("find", got[1]);
}

test "a plan with too many tasks isn't begun" {
    var o = try Orchestrator.init(std.testing.allocator, .{ .allocator = std.testing.allocator, .agent_name = "t", .sandbox = .{ .root = "/nosuch" } }, .{ .max_tasks = 1, .audit_log = false });
    defer o.deinit();
    o.on_event = null;
    var r = try o.runFromPlan("[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\"},{\"id\":\"b\",\"description\":\"d\",\"prompt\":\"p\"}]");
    defer r.deinit();
    try std.testing.expect(!r.success);
    try std.testing.expectEqualStrings("The plan has 2 tasks, and max_tasks is 1", r.summary);
}

test "the configuration outlasts each agent that was made from it" {
    const a = std.testing.allocator;
    var why: std.Io.Writer = .fixed(&.{});
    var cfg = try config.AgentConfig.parseJson(a, "{\"agent_name\":\"t\",\"sandbox\":{\"root\":\"/nosuch\",\"writable_paths\":[\"out\"]}}", &why);
    defer cfg.deinit();
    for (0..3) |_| {
        var one = try executor.AgentExecutor.init(a, cfg);
        one.deinit();
    }
    try std.testing.expectEqualStrings("/nosuch", cfg.sandbox.root);
    try std.testing.expectEqualStrings("out", cfg.sandbox.writable_paths[0]);
}

test "with a cost limit, a model without a known price isn't asked" {
    const a = std.testing.allocator;
    var o = try Orchestrator.init(a, .{ .allocator = a, .agent_name = "t", .sandbox = .{ .root = "/nosuch" } }, .{ .architect_model = "none\x1b", .max_cost_usd = 1, .audit_log = false });
    defer o.deinit();
    o.on_event = null;
    var r = try o.run("goal");
    defer r.deinit();
    try std.testing.expectEqualStrings("none\\u{1b} has no known price, so the cost limit cannot be kept", r.summary);

    var p = try o.runFromPlan("[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"model\":\"none\"}]");
    defer p.deinit();
    try std.testing.expectEqual(1, p.tasks_skipped);
}

test "what the architect spent is no longer there for the workers" {
    const a = std.testing.allocator;
    var o = try Orchestrator.init(a, .{ .allocator = a, .agent_name = "t", .sandbox = .{ .root = "/nosuch" } }, .{ .max_cost_usd = 1, .audit_log = false });
    defer o.deinit();
    o.on_event = null;
    var agent = try executor.AgentExecutor.init(a, o.agent_config);
    defer agent.deinit();
    agent.input_tokens = 50_000_000;
    o.count(&agent);
    try std.testing.expect(o.remaining().? < 0);
    var r = try o.runFromPlan("[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\"}]");
    defer r.deinit();
    try std.testing.expectEqual(1, r.tasks_skipped);
    try std.testing.expectEqual(50_000_000, r.total_input_tokens);
}

test "the audit log is not an agent's to change" {
    const a = std.testing.allocator;
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    const root = try std.fmt.allocPrintSentinel(a, "{s}/zig-ai-orch.{d}", .{ tmp, std.c.getpid() }, 0);
    defer a.free(root);
    try std.testing.expectEqual(0, std.c.mkdir(root, 0o700));
    defer _ = std.c.rmdir(root);
    var o = try Orchestrator.init(a, .{ .allocator = a, .agent_name = "t", .sandbox = .{ .root = root } }, .{});
    defer {
        const path = std.fmt.allocPrintSentinel(a, "{s}/audit.jsonl", .{root}, 0) catch unreachable;
        _ = std.c.unlink(path);
        a.free(path);
        o.deinit();
    }
    var box = try security.Sandbox.init(a, .{ .root = root, .readonly_paths = o.readonly.items });
    defer box.deinit();
    try std.testing.expectError(error.PathNotWritable, box.validateWritablePath("audit.jsonl"));
    try std.testing.expectError(error.PathNotWritable, box.validateRemovable("audit.jsonl"));
    a.free(try box.validateWritablePath("other"));
    // The log has to be there: without it nothing is done.
    try std.testing.expectError(error.OpenFailed, Orchestrator.init(a, .{ .allocator = a, .agent_name = "t", .sandbox = .{ .root = root } }, .{ .audit_path = "/nosuch/x" }));
}

test "whom a task is given to" {
    const a = std.testing.allocator;
    var o = try Orchestrator.init(a, .{ .allocator = a, .agent_name = "t", .sandbox = .{ .root = "/nosuch" } }, .{ .worker_provider = "grok", .worker_model = "m", .audit_log = false });
    defer o.deinit();
    var g = try task_graph.TaskGraph.parseFromJson(a, "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\"},{\"id\":\"b\",\"description\":\"d\",\"prompt\":\"p\",\"provider\":\"claude\"},{\"id\":\"c\",\"description\":\"d\",\"prompt\":\"p\",\"model\":\"x\"}]");
    defer g.deinit();
    const want = [_][2]?[]const u8{ .{ "grok", "m" }, .{ "claude", null }, .{ "grok", "x" } };
    for (g.tasks.items, want) |*t, w| {
        const who = o.whoFor(t);
        try std.testing.expectEqualStrings(w[0].?, who.name);
        if (w[1]) |m| try std.testing.expectEqualStrings(m, who.model.?) else try std.testing.expectEqual(null, who.model);
    }
}
