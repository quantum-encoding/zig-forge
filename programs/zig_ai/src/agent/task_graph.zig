// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Task Graph - DAG data model for orchestrator task planning
//! Supports JSON parsing, cycle detection (Kahn's algorithm), and topological sorting

const std = @import("std");
const arguments = @import("tools/arguments.zig");
const Allocator = std.mem.Allocator;

pub const TaskStatus = enum {
    pending,
    running,
    completed,
    failed,
    skipped,

    pub fn toString(self: TaskStatus) []const u8 {
        return switch (self) {
            .pending => "pending",
            .running => "running",
            .completed => "completed",
            .failed => "failed",
            .skipped => "skipped",
        };
    }

    pub fn fromString(s: []const u8) TaskStatus {
        if (std.mem.eql(u8, s, "running")) return .running;
        if (std.mem.eql(u8, s, "completed")) return .completed;
        if (std.mem.eql(u8, s, "failed")) return .failed;
        if (std.mem.eql(u8, s, "skipped")) return .skipped;
        return .pending;
    }
};

pub const TaskNode = struct {
    id: []const u8,
    description: []const u8,
    prompt: []const u8,
    provider: []const u8,
    model: ?[]const u8,
    tools: []const []const u8,
    dependencies: []const []const u8,
    max_turns: u32,
    // Runtime state
    status: TaskStatus,
    result: ?[]const u8,
    error_msg: ?[]const u8,
    input_tokens: u32,
    output_tokens: u32,
    duration_ns: u64,
};

pub const GraphError = error{
    CycleDetected,
    InvalidDependency,
    DuplicateTaskId,
    DuplicateDependency,
    EmptyGraph,
    InvalidJson,
    OutOfMemory,
};

pub const TaskGraph = struct {
    tasks: std.ArrayListUnmanaged(TaskNode),
    allocator: Allocator,
    // Track all allocated strings for cleanup
    _strings: std.ArrayListUnmanaged([]const u8),
    _arrays: std.ArrayListUnmanaged([]const []const u8),

    pub fn init(allocator: Allocator) TaskGraph {
        return .{
            .tasks = .empty,
            .allocator = allocator,
            ._strings = .empty,
            ._arrays = .empty,
        };
    }

    pub fn deinit(self: *TaskGraph) void {
        for (self._strings.items) |s| {
            self.allocator.free(s);
        }
        self._strings.deinit(self.allocator);
        for (self._arrays.items) |arr| {
            self.allocator.free(arr);
        }
        self._arrays.deinit(self.allocator);
        self.tasks.deinit(self.allocator);
    }

    fn dupeStr(self: *TaskGraph, s: []const u8) ![]const u8 {
        const d = try self.allocator.dupe(u8, s);
        try self._strings.append(self.allocator, d);
        return d;
    }

    fn dupeValue(self: *TaskGraph, v: std.json.Value) ![]const u8 {
        return self.dupeStr(arguments.text(v) catch return GraphError.InvalidJson);
    }

    fn dupeStrArray(self: *TaskGraph, v: std.json.Value) ![]const []const u8 {
        if (v != .array) return GraphError.InvalidJson;
        const items = v.array.items;
        const arr = try self.allocator.alloc([]const u8, items.len);
        errdefer self.allocator.free(arr);
        for (items, 0..) |item, i| {
            arr[i] = try self.dupeValue(item);
        }
        try self._arrays.append(self.allocator, arr);
        return arr;
    }

    /// Parse a task graph from JSON string (output of plan_tasks tool)
    pub fn parseFromJson(allocator: Allocator, json_str: []const u8) !TaskGraph {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{
            .allocate = .alloc_always,
        }) catch {
            return GraphError.InvalidJson;
        };
        defer parsed.deinit();

        var graph = TaskGraph.init(allocator);
        errdefer graph.deinit();

        const root = parsed.value;

        // Support both {"tasks": [...]} and bare [...]
        const tasks_val = if (root == .object)
            (root.object.get("tasks") orelse return GraphError.InvalidJson)
        else if (root == .array)
            root
        else
            return GraphError.InvalidJson;

        if (tasks_val != .array) return GraphError.InvalidJson;
        const tasks_arr = tasks_val.array.items;
        if (tasks_arr.len == 0) return GraphError.EmptyGraph;

        for (tasks_arr) |task_val| {
            const obj = arguments.object(task_val) catch return GraphError.InvalidJson;

            const id = try graph.dupeValue(obj.get("id") orelse return GraphError.InvalidJson);
            const description = try graph.dupeValue(obj.get("description") orelse return GraphError.InvalidJson);
            const prompt = try graph.dupeValue(obj.get("prompt") orelse return GraphError.InvalidJson);

            const provider: []const u8 = if (obj.get("provider")) |p|
                try graph.dupeValue(p)
            else
                ""; // whoever gets what the plan leaves open

            const model: ?[]const u8 = if (obj.get("model")) |m|
                (if (m == .string) try graph.dupeStr(m.string) else null)
            else
                null;

            const tools_list = if (obj.get("tools")) |t|
                try graph.dupeStrArray(t)
            else
                &[_][]const u8{};

            const deps = if (obj.get("dependencies")) |d|
                try graph.dupeStrArray(d)
            else
                &[_][]const u8{};

            const max_turns: u32 = if (obj.get("max_turns")) |t|
                arguments.integer(u32, t) catch return GraphError.InvalidJson
            else
                25;

            try graph.tasks.append(allocator, .{
                .id = id,
                .description = description,
                .prompt = prompt,
                .provider = provider,
                .model = model,
                .tools = tools_list,
                .dependencies = deps,
                .max_turns = max_turns,
                .status = .pending,
                .result = null,
                .error_msg = null,
                .input_tokens = 0,
                .output_tokens = 0,
                .duration_ns = 0,
            });
        }

        return graph;
    }

    /// A plan that was saved: what is finished stays finished, with its result for the tasks
    /// that need it. Everything else is to be done. A model's plan never says what is done.
    pub fn parseSaved(allocator: Allocator, json_str: []const u8) !TaskGraph {
        var graph = try parseFromJson(allocator, json_str);
        errdefer graph.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch return GraphError.InvalidJson;
        defer parsed.deinit();
        const saved = if (parsed.value == .object) parsed.value.object.get("tasks").? else parsed.value;
        for (graph.tasks.items, saved.array.items) |*task, v| {
            const status = v.object.get("status") orelse continue;
            if (TaskStatus.fromString(arguments.text(status) catch return GraphError.InvalidJson) != .completed) continue;
            task.status = .completed;
            if (v.object.get("result")) |r| if (r != .null) {
                task.result = try graph.dupeValue(r);
            };
        }
        return graph;
    }

    /// Whether every dependency is a task, once, and the tasks can be put in an order.
    pub fn validate(self: *const TaskGraph) !void {
        self.allocator.free(try self.topologicalSort(self.allocator));
    }

    /// The tasks' indices, each after those that it depends on. A plan is as long as a model
    /// makes it, so this looks at each dependency a fixed number of times.
    pub fn topologicalSort(self: *const TaskGraph, allocator: Allocator) ![]usize {
        const tasks = self.tasks.items;
        const n = tasks.len;
        if (n == 0) return GraphError.EmptyGraph;

        var by_id: std.StringHashMapUnmanaged(usize) = .empty;
        defer by_id.deinit(allocator);
        for (tasks, 0..) |task, i| {
            const entry = try by_id.getOrPut(allocator, task.id);
            if (entry.found_existing) return GraphError.DuplicateTaskId;
            entry.value_ptr.* = i;
        }

        const waiting = try allocator.alloc(std.ArrayListUnmanaged(usize), n);
        @memset(waiting, .empty);
        defer {
            for (waiting) |*w| w.deinit(allocator);
            allocator.free(waiting);
        }
        const open = try allocator.alloc(usize, n);
        defer allocator.free(open);
        const last = try allocator.alloc(?usize, n);
        defer allocator.free(last);
        @memset(last, null);
        for (tasks, 0..) |task, i| {
            open[i] = task.dependencies.len;
            for (task.dependencies) |dep| {
                const d = by_id.get(dep) orelse return GraphError.InvalidDependency;
                if (last[d] == i) return GraphError.DuplicateDependency;
                last[d] = i;
                try waiting[d].append(allocator, i);
            }
        }

        var order: std.ArrayListUnmanaged(usize) = .empty;
        errdefer order.deinit(allocator);
        for (open, 0..) |o, i| if (o == 0) try order.append(allocator, i);
        var head: usize = 0;
        while (head < order.items.len) : (head += 1) {
            for (waiting[order.items[head]].items) |i| {
                open[i] -= 1;
                if (open[i] == 0) try order.append(allocator, i);
            }
        }
        if (order.items.len != n) return GraphError.CycleDetected;
        return order.toOwnedSlice(allocator);
    }

    /// Build context string from completed upstream tasks for a worker
    pub fn buildContext(self: *const TaskGraph, allocator: Allocator, task_id: []const u8) ![]const u8 {
        const task = self.getTask(task_id) orelse return allocator.dupe(u8, "");

        var ctx: std.ArrayListUnmanaged(u8) = .empty;
        errdefer ctx.deinit(allocator);

        for (task.dependencies) |dep_id| {
            const dep = self.getTask(dep_id) orelse continue;
            if (dep.status != .completed) continue;

            try ctx.appendSlice(allocator, "=== CONTEXT FROM PREVIOUS TASK ===\n");
            try ctx.appendSlice(allocator, "[");
            try ctx.appendSlice(allocator, dep.id);
            try ctx.appendSlice(allocator, "] ");
            try ctx.appendSlice(allocator, dep.description);
            try ctx.appendSlice(allocator, "\nStatus: completed\nResponse: ");

            if (dep.result) |result| {
                var end = @min(result.len, 4000);
                while (end > 0 and end < result.len and result[end] & 0xc0 == 0x80) end -= 1; // whole characters
                const truncated = result[0..end];
                try ctx.appendSlice(allocator, truncated);
                if (result.len > 4000) {
                    try ctx.appendSlice(allocator, "\n... (truncated)");
                }
            } else {
                try ctx.appendSlice(allocator, "(no output)");
            }
            try ctx.appendSlice(allocator, "\n=== END CONTEXT ===\n\n");
        }

        return ctx.toOwnedSlice(allocator);
    }

    /// Serialize the graph to JSON
    pub fn toJson(self: *const TaskGraph, allocator: Allocator) ![]const u8 {
        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("tasks");
        try jw.beginArray();

        for (self.tasks.items) |task| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(task.id);
            try jw.objectField("description");
            try jw.write(task.description);
            try jw.objectField("prompt");
            try jw.write(task.prompt);
            try jw.objectField("provider");
            try jw.write(task.provider);

            try jw.objectField("model");
            if (task.model) |m| try jw.write(m) else try jw.write(null);

            try jw.objectField("tools");
            try jw.beginArray();
            for (task.tools) |t| try jw.write(t);
            try jw.endArray();

            try jw.objectField("dependencies");
            try jw.beginArray();
            for (task.dependencies) |d| try jw.write(d);
            try jw.endArray();

            try jw.objectField("max_turns");
            try jw.write(task.max_turns);

            try jw.objectField("status");
            try jw.write(task.status.toString());

            try jw.objectField("result");
            if (task.result) |r| try jw.write(r) else try jw.write(null);

            try jw.objectField("error_msg");
            if (task.error_msg) |e| try jw.write(e) else try jw.write(null);

            try jw.objectField("input_tokens");
            try jw.write(task.input_tokens);
            try jw.objectField("output_tokens");
            try jw.write(task.output_tokens);
            try jw.objectField("duration_ns");
            try jw.write(task.duration_ns);

            try jw.endObject();
        }

        try jw.endArray();
        try jw.endObject();
        return allocator.dupe(u8, buf.written());
    }

    /// Get a task by ID (mutable)
    pub fn getTaskMut(self: *TaskGraph, id: []const u8) ?*TaskNode {
        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.id, id)) return task;
        }
        return null;
    }

    /// Get a task by ID (const)
    pub fn getTask(self: *const TaskGraph, id: []const u8) ?*const TaskNode {
        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.id, id)) return task;
        }
        return null;
    }

    /// Check if all dependencies of a task are completed
    pub fn areDependenciesMet(self: *const TaskGraph, task: *const TaskNode) bool {
        for (task.dependencies) |dep_id| {
            const dep = self.getTask(dep_id) orelse return false;
            if (dep.status != .completed) return false;
        }
        return true;
    }

    /// Check if any dependency of a task has failed
    pub fn hasDependencyFailed(self: *const TaskGraph, task: *const TaskNode) bool {
        for (task.dependencies) |dep_id| {
            const dep = self.getTask(dep_id) orelse return true;
            if (dep.status == .failed or dep.status == .skipped) return true;
        }
        return false;
    }

    /// Get summary string: "task1 -> task2 -> [task3, task4] -> task5"
    pub fn executionSummary(self: *const TaskGraph, allocator: Allocator) ![]const u8 {
        const order = try self.topologicalSort(allocator);
        defer allocator.free(order);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);

        for (order, 0..) |idx, i| {
            if (i > 0) try buf.appendSlice(allocator, " -> ");
            try buf.appendSlice(allocator, self.tasks.items[idx].id);
        }

        return buf.toOwnedSlice(allocator);
    }
};

test "a plan of other types is refused" {
    const cases = [_][]const u8{
        "1",
        "{\"tasks\":1}",
        "[1]",
        "[{\"id\":1,\"description\":\"d\",\"prompt\":\"p\"}]",
        "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"tools\":\"rm\"}]",
        "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"tools\":[\"rm\",1]}]",
        "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"dependencies\":{}}]",
        "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"provider\":null}]",
        "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"max_turns\":-1}]",
    };
    for (cases) |c| try std.testing.expectError(GraphError.InvalidJson, TaskGraph.parseFromJson(std.testing.allocator, c));
}

fn testGraph(a: Allocator, deps: []const []const []const u8, names: []const [4]u8) !TaskGraph {
    var g = TaskGraph.init(a);
    errdefer g.deinit();
    for (names, deps) |*name, d| try g.tasks.append(a, .{ .id = name, .description = "d", .prompt = "p", .provider = "", .model = null, .tools = &.{}, .dependencies = d, .max_turns = 1, .status = .pending, .result = null, .error_msg = null, .input_tokens = 0, .output_tokens = 0, .duration_ns = 0 });
    return g;
}

test "the order of a plan, and plans without one" {
    const a = std.testing.allocator;
    const names: [3][4]u8 = .{ "aaaa".*, "bbbb".*, "cccc".* };
    var g = try testGraph(a, &.{ &.{ "bbbb", "cccc" }, &.{"cccc"}, &.{} }, &names);
    defer g.deinit();
    const order = try g.topologicalSort(a);
    defer a.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, order);

    const wrong = [_]struct { GraphError, [3][]const []const u8 }{
        .{ error.CycleDetected, .{ &.{"bbbb"}, &.{"aaaa"}, &.{} } },
        .{ error.CycleDetected, .{ &.{"aaaa"}, &.{}, &.{} } },
        .{ error.InvalidDependency, .{ &.{"dddd"}, &.{}, &.{} } },
        .{ error.DuplicateDependency, .{ &.{ "bbbb", "bbbb" }, &.{}, &.{} } },
    };
    for (wrong) |w| {
        var x = try testGraph(a, &w[1], &names);
        defer x.deinit();
        try std.testing.expectError(w[0], x.validate());
    }
    var twice = try testGraph(a, &.{ &.{}, &.{}, &.{} }, &.{ "aaaa".*, "bbbb".*, "aaaa".* });
    defer twice.deinit();
    try std.testing.expectError(error.DuplicateTaskId, twice.validate());
}

test "a task is told whole characters of what came before" {
    const a = std.testing.allocator;
    const names: [2][4]u8 = .{ "aaaa".*, "bbbb".* };
    var g = try testGraph(a, &.{ &.{}, &.{"aaaa"} }, &names);
    defer g.deinit();
    var long: [4003]u8 = undefined;
    long[0] = 'x';
    for (0..2001) |i| long[1 + 2 * i ..][0..2].* = "\u{e9}".*;
    g.tasks.items[0].status = .completed;
    g.tasks.items[0].result = &long;
    const context = try g.buildContext(a, "bbbb");
    defer a.free(context);
    try std.testing.expect(std.unicode.utf8ValidateSlice(context));
    try std.testing.expect(std.mem.indexOf(u8, context, "(truncated)") != null);
}

test "only a saved plan says what is finished" {
    const a = std.testing.allocator;
    const json =
        \\{"tasks":[{"id":"a","description":"d","prompt":"p","status":"completed","result":"found"},
        \\{"id":"b","description":"d","prompt":"p","status":"failed","result":"no"},
        \\{"id":"c","description":"d","prompt":"p","status":"running","dependencies":["a"]}]}
    ;
    var saved = try TaskGraph.parseSaved(a, json);
    defer saved.deinit();
    try std.testing.expectEqual(TaskStatus.completed, saved.tasks.items[0].status);
    try std.testing.expectEqual(TaskStatus.pending, saved.tasks.items[1].status);
    try std.testing.expectEqual(TaskStatus.pending, saved.tasks.items[2].status);
    const context = try saved.buildContext(a, "c");
    defer a.free(context);
    try std.testing.expect(std.mem.indexOf(u8, context, "found") != null);

    var planned = try TaskGraph.parseFromJson(a, json);
    defer planned.deinit();
    for (planned.tasks.items) |t| try std.testing.expectEqual(TaskStatus.pending, t.status);

    try std.testing.expectError(GraphError.InvalidJson, TaskGraph.parseSaved(a, "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"status\":1}]"));
    try std.testing.expectError(GraphError.InvalidJson, TaskGraph.parseSaved(a, "[{\"id\":\"a\",\"description\":\"d\",\"prompt\":\"p\",\"status\":\"completed\",\"result\":[]}]"));
}
