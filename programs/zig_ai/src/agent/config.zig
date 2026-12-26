// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Agent configuration loading and validation
//! Loads JSON config files by name from ~/.config/zig_ai/agents/, or by path

const std = @import("std");
const security = @import("security/mod.zig");

pub const ConfigError = error{
    ConfigNotFound,
    InvalidConfig,
    InvalidJson,
    MissingSandboxRoot,
    OutOfMemory,
};

pub const ProviderConfig = struct {
    name: []const u8 = "claude",
    model: ?[]const u8 = null,
    max_tokens: u32 = 64000,
    max_turns: u32 = 50,
    temperature: f32 = 0.7,
};

pub const SandboxConfig = struct {
    root: []const u8,
    writable_paths: []const []const u8 = &.{},
    readonly_paths: []const []const u8 = &.{},
    allow_network: bool = false,
    isolation: security.Isolation = .none,
    jail_program: []const u8 = "zig-jail",
    jail_profiles: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
};

pub const ExecuteCommandConfig = struct {
    allowed_commands: []const []const u8 = &security.default_allowed_commands,
    banned_patterns: []const []const u8 = &security.default_banned_patterns,
    timeout_ms: u32 = 30000,
    max_output_bytes: u32 = 65536,
    kill_process_group: bool = true,
};

/// Rule for automatic confirmation interception
/// When a tool matches these rules, user is prompted before execution
/// The AI never knows confirmation was required - just sees the result
pub const ConfirmationRule = struct {
    tool: []const u8, // Tool name to match
    pattern: ?[]const u8 = null, // Optional glob pattern for arguments
    risk_level: RiskLevel = .medium,

    pub const RiskLevel = enum {
        low,
        medium,
        high,
        critical,

        pub fn symbol(self: RiskLevel) []const u8 {
            return switch (self) {
                .low => "[LOW]",
                .medium => "[MEDIUM]",
                .high => "[HIGH]",
                .critical => "[CRITICAL]",
            };
        }

        pub fn color(self: RiskLevel) []const u8 {
            return switch (self) {
                .low => "\x1b[32m", // green
                .medium => "\x1b[33m", // yellow
                .high => "\x1b[91m", // light red
                .critical => "\x1b[31;1m", // bold red
            };
        }
    };
};

/// Default confirmation rules - tools that always require human approval
pub const default_confirmation_rules = [_]ConfirmationRule{
    .{ .tool = "trash_file", .risk_level = .high },
    .{ .tool = "execute_command", .pattern = "rm *", .risk_level = .critical },
    .{ .tool = "execute_command", .pattern = "chmod *", .risk_level = .medium },
    .{ .tool = "execute_command", .pattern = "sudo *", .risk_level = .critical },
    .{ .tool = "write_file", .pattern = "*.env", .risk_level = .critical },
    .{ .tool = "write_file", .pattern = "*config*", .risk_level = .high },
};

/// Permission tier for tool execution
pub const PermissionTier = enum {
    auto, // Runs immediately, no confirmation
    confirm, // Requires user confirmation with reason
    askpass, // Always requires confirmation, full "yes" required
    blocked, // Hard no, structured error returned

    pub fn fromString(s: []const u8) PermissionTier {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "confirm")) return .confirm;
        if (std.mem.eql(u8, s, "askpass")) return .askpass;
        if (std.mem.eql(u8, s, "blocked")) return .blocked;
        return .confirm; // safe default
    }
};

pub const default_auto_tools = [_][]const u8{
    "grep", "cat", "wc", "find", "read_file", "list_files", "search_files",
};
pub const default_confirm_tools = [_][]const u8{
    "write_file", "trash_file", "rm", "cp", "mv", "mkdir", "touch",
};
pub const default_blocked_commands = [_][]const u8{
    "dd", "shred", "chroot", "mkfifo", "mknod",
};
pub const default_auto_ext_commands = [_][]const u8{
    "npm", "node", "zig", "cargo", "python", "python3", "git", "make", "cmake",
};
pub const default_confirm_ext_commands = [_][]const u8{
    "curl", "wget", "pip", "brew", "apt",
};
pub const default_blocked_ext_commands = [_][]const u8{
    "docker", "podman", "systemctl", "launchctl", "reboot", "shutdown",
};

/// Permission tiers for native tools
pub const PermissionsConfig = struct {
    auto: []const []const u8 = &default_auto_tools,
    confirm: []const []const u8 = &default_confirm_tools,
    blocked_commands: []const []const u8 = &default_blocked_commands,
};

/// Permission tiers for external commands (via execute_command)
pub const ExternalCommandsConfig = struct {
    auto: []const []const u8 = &default_auto_ext_commands,
    confirm: []const []const u8 = &default_confirm_ext_commands,
    blocked: []const []const u8 = &default_blocked_ext_commands,
};

/// Per-command subcommand rules for execute_command
pub const ExternalRule = struct {
    command: []const u8,
    auto_subcommands: []const []const u8 = &.{},
    confirm_subcommands: []const []const u8 = &.{},
    blocked_subcommands: []const []const u8 = &.{},
};

pub const ToolsConfig = struct {
    enabled: []const []const u8 = &.{ "read_file", "write_file", "list_files", "search_files", "execute_command", "confirm_action", "trash_file", "grep", "cat", "wc", "find", "rm", "cp", "mv", "mkdir", "touch", "kill_process" },
    disabled: []const []const u8 = &.{},
    execute_command: ExecuteCommandConfig = .{},
    permissions: PermissionsConfig = .{},
    external_commands: ExternalCommandsConfig = .{},
    external_rules: []const ExternalRule = &.{},
    // Legacy: kept for backward compatibility
    require_confirmation: []const ConfirmationRule = &default_confirmation_rules,
};

/// Configuration for the architect/worker orchestration system
pub const OrchestratorConfig = struct {
    architect_provider: []const u8 = "claude",
    architect_model: ?[]const u8 = null, // null: the provider's default
    architect_max_turns: u32 = 30,
    worker_provider: []const u8 = "claude",
    worker_model: ?[]const u8 = null, // null: the provider's default
    worker_max_turns: u32 = 25,
    save_plan: bool = true,
    plan_path: ?[]const u8 = null,
    audit_log: bool = true,
    audit_path: ?[]const u8 = null,
    max_tasks: u32 = 20,
    max_cost_usd: f64 = 0.0, // 0 = no limit
};

pub const LimitsConfig = struct {
    max_file_size_bytes: u32 = 1048576, // 1MB
    max_files_per_operation: u32 = 100,
    max_directory_depth: u32 = 10,
    max_total_output_bytes: u32 = 10485760, // 10MB
};

pub const AgentConfig = struct {
    agent_name: []const u8,
    description: ?[]const u8 = null,
    version: []const u8 = "1.0.0",

    provider: ProviderConfig = .{},
    sandbox: SandboxConfig,
    tools: ToolsConfig = .{},
    limits: LimitsConfig = .{},

    system_prompt: ?[]const u8 = null,
    orchestrator: ?OrchestratorConfig = null,

    allocator: std.mem.Allocator,

    // Internal: track allocated strings for cleanup
    _allocated_strings: std.ArrayListUnmanaged([]const u8) = .empty,
    // Internal: track allocated arrays for cleanup
    _allocated_arrays: std.ArrayListUnmanaged([]const []const u8) = .empty,
    _allocated_rule_arrays: std.ArrayListUnmanaged([]const ConfirmationRule) = .empty,
    _allocated_ext_rule_arrays: std.ArrayListUnmanaged([]const ExternalRule) = .empty,

    pub fn deinit(self: *AgentConfig) void {
        for (self._allocated_strings.items) |s| {
            self.allocator.free(s);
        }
        self._allocated_strings.deinit(self.allocator);

        for (self._allocated_arrays.items) |arr| {
            self.allocator.free(arr);
        }
        self._allocated_arrays.deinit(self.allocator);

        for (self._allocated_rule_arrays.items) |arr| {
            self.allocator.free(arr);
        }
        self._allocated_rule_arrays.deinit(self.allocator);

        for (self._allocated_ext_rule_arrays.items) |arr| {
            self.allocator.free(arr);
        }
        self._allocated_ext_rule_arrays.deinit(self.allocator);
    }

    /// The configuration in the file at `path`. What is wrong with it is said on the terminal.
    pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !AgentConfig {
        const io = std.Io.Threaded.global_single_threaded.io();
        const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => {
                std.debug.print("{s}: no such file\n", .{path});
                return error.ConfigNotFound;
            },
            else => {
                std.debug.print("{s}: {t}\n", .{ path, err });
                return error.InvalidConfig;
            },
        };
        defer allocator.free(content);
        var buf: [512]u8 = undefined;
        var why: std.Io.Writer = .fixed(&buf);
        return parseJson(allocator, content, &why) catch |err| {
            std.debug.print("{s}:{s}\n", .{ path, why.buffered() });
            return err;
        };
    }

    /// `name` is a path if it ends in .json, and otherwise one of the user's own configurations.
    /// Those of the current folder are somebody else's, so they are used only by their path.
    pub fn load(allocator: std.mem.Allocator, name: []const u8) !AgentConfig {
        if (std.mem.endsWith(u8, name, ".json")) return loadFromFile(allocator, name);
        const home = std.mem.span(std.c.getenv("HOME") orelse {
            std.debug.print("HOME is not set, so give the configuration by its path\n", .{});
            return error.ConfigNotFound;
        });
        const path = try std.fmt.allocPrint(allocator, "{s}/.config/zig_ai/agents/{s}.json", .{ home, name });
        defer allocator.free(path);
        return loadFromFile(allocator, path) catch |err| {
            if (err == error.ConfigNotFound) {
                const here = try std.fmt.allocPrintSentinel(allocator, "./config/agents/{s}.json", .{name}, 0);
                defer allocator.free(here);
                if (std.c.access(here, 0) == 0) std.debug.print("To use the one in this folder: --config {s}\n", .{here});
            }
            return err;
        };
    }

    /// `why` gets the line or the field that is wrong.
    pub fn parseJson(allocator: std.mem.Allocator, content: []const u8, why: *std.Io.Writer) !AgentConfig {
        var scanner: std.json.Scanner = .initCompleteInput(allocator, content);
        defer scanner.deinit();
        var at: std.json.Scanner.Diagnostics = .{};
        scanner.enableDiagnostics(&at);
        const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{ .allocate = .alloc_always }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            why.print("{d}:{d}: {t}", .{ at.getLine(), at.getColumn(), err }) catch {};
            return ConfigError.InvalidJson;
        };
        defer parsed.deinit();

        var config = AgentConfig{ .agent_name = "unnamed", .sandbox = .{ .root = "" }, .allocator = allocator };
        errdefer config.deinit();

        if (parsed.value != .object) {
            why.writeAll(" expected an object") catch {};
            return ConfigError.InvalidConfig;
        }
        const root: Section = .{ .config = &config, .fields = parsed.value.object, .why = why };

        try root.text("agent_name", &config.agent_name);
        try root.text("description", &config.description);
        try root.text("version", &config.version);
        try root.text("system_prompt", &config.system_prompt);

        const sandbox = try root.section("sandbox") orelse return ConfigError.MissingSandboxRoot;
        try sandbox.text("root", &config.sandbox.root);
        if (config.sandbox.root.len == 0) {
            why.writeAll(" sandbox.root is missing") catch {};
            return ConfigError.MissingSandboxRoot;
        }
        try sandbox.flag("allow_network", &config.sandbox.allow_network);
        try sandbox.choice("isolation", &config.sandbox.isolation);
        try sandbox.text("jail_program", &config.sandbox.jail_program);
        try sandbox.text("jail_profiles", &config.sandbox.jail_profiles);
        try sandbox.list("writable_paths", &config.sandbox.writable_paths);
        try sandbox.list("readonly_paths", &config.sandbox.readonly_paths);
        try sandbox.list("pass_env", &config.sandbox.pass_env);

        if (try root.section("provider")) |s| {
            try s.text("name", &config.provider.name);
            try s.text("model", &config.provider.model);
            try s.number("max_tokens", &config.provider.max_tokens);
            try s.number("max_turns", &config.provider.max_turns);
            try s.number("temperature", &config.provider.temperature);
        }

        if (try root.section("tools")) |s| {
            try s.list("enabled", &config.tools.enabled);
            try s.list("disabled", &config.tools.disabled);
            if (try s.section("execute_command")) |e| {
                const x = &config.tools.execute_command;
                try e.list("allowed_commands", &x.allowed_commands);
                try e.list("banned_patterns", &x.banned_patterns);
                try e.number("timeout_ms", &x.timeout_ms);
                try e.number("max_output_bytes", &x.max_output_bytes);
                try e.flag("kill_process_group", &x.kill_process_group);
            }
            if (s.get("require_confirmation")) |v| config.tools.require_confirmation = try confirmationRules(s, v);
            if (try s.section("permissions")) |p| {
                try p.list("auto", &config.tools.permissions.auto);
                try p.list("confirm", &config.tools.permissions.confirm);
                try p.list("blocked_commands", &config.tools.permissions.blocked_commands);
            }
            if (try s.section("external_commands")) |e| {
                try e.list("auto", &config.tools.external_commands.auto);
                try e.list("confirm", &config.tools.external_commands.confirm);
                try e.list("blocked", &config.tools.external_commands.blocked);
            }
            if (try s.section("external_rules")) |r| config.tools.external_rules = try externalRules(r);
        }

        if (try root.section("orchestrator")) |s| {
            config.orchestrator = .{};
            const o = &config.orchestrator.?;
            try s.text("architect_provider", &o.architect_provider);
            try s.text("architect_model", &o.architect_model);
            try s.number("architect_max_turns", &o.architect_max_turns);
            try s.text("worker_provider", &o.worker_provider);
            try s.text("worker_model", &o.worker_model);
            try s.number("worker_max_turns", &o.worker_max_turns);
            try s.flag("save_plan", &o.save_plan);
            try s.text("plan_path", &o.plan_path);
            try s.flag("audit_log", &o.audit_log);
            try s.text("audit_path", &o.audit_path);
            try s.number("max_tasks", &o.max_tasks);
            try s.number("max_cost_usd", &o.max_cost_usd);
        }

        if (try root.section("limits")) |s| {
            try s.number("max_file_size_bytes", &config.limits.max_file_size_bytes);
            try s.number("max_files_per_operation", &config.limits.max_files_per_operation);
            try s.number("max_directory_depth", &config.limits.max_directory_depth);
            try s.number("max_total_output_bytes", &config.limits.max_total_output_bytes);
        }

        return config;
    }

    /// Another sandbox than the file's. The file's relative paths are looked for below it.
    pub fn moveTo(self: *AgentConfig, root: []const u8) !void {
        const real = try security.canonicalizePath(self.allocator, root);
        errdefer self.allocator.free(real);
        try self._allocated_strings.append(self.allocator, real);
        self.sandbox.root = real;
    }

    /// Check if a tool is enabled
    pub fn isToolEnabled(self: *const AgentConfig, tool_name: []const u8) bool {
        // Check disabled list first
        for (self.tools.disabled) |disabled| {
            if (std.mem.eql(u8, disabled, tool_name)) {
                return false;
            }
        }

        // Check enabled list
        for (self.tools.enabled) |enabled| {
            if (std.mem.eql(u8, enabled, tool_name)) {
                return true;
            }
        }

        return false;
    }
};

/// One object of the file. Each function leaves the default where the field is missing or null.
const Section = struct {
    config: *AgentConfig,
    fields: std.json.ObjectMap,
    why: *std.Io.Writer,
    name: []const u8 = "",
    parent: ?*const Section = null,

    fn get(self: *const Section, key: []const u8) ?std.json.Value {
        const v = self.fields.get(key) orelse return null;
        return if (v == .null) null else v;
    }

    fn writeName(self: *const Section) std.Io.Writer.Error!void {
        if (self.parent) |p| {
            try p.writeName();
            try self.why.print("{s}.", .{self.name});
        }
    }

    fn wrong(self: *const Section, key: []const u8, want: []const u8) ConfigError {
        self.why.writeByte(' ') catch {};
        self.writeName() catch {};
        self.why.print("{s}: expected {s}", .{ key, want }) catch {};
        return ConfigError.InvalidConfig;
    }

    fn section(self: *const Section, key: []const u8) ConfigError!?Section {
        const v = self.get(key) orelse return null;
        if (v != .object) return self.wrong(key, "an object");
        return .{ .config = self.config, .fields = v.object, .why = self.why, .name = key, .parent = self };
    }

    fn text(self: *const Section, key: []const u8, to: anytype) ConfigError!void {
        const v = self.get(key) orelse return;
        if (v != .string or std.mem.indexOfScalar(u8, v.string, 0) != null) return self.wrong(key, "text");
        to.* = try self.keep(v.string);
    }

    fn flag(self: *const Section, key: []const u8, to: *bool) ConfigError!void {
        const v = self.get(key) orelse return;
        if (v != .bool) return self.wrong(key, "true or false");
        to.* = v.bool;
    }

    fn choice(self: *const Section, key: []const u8, to: anytype) ConfigError!void {
        const E = @TypeOf(to.*);
        const v = self.get(key) orelse return;
        to.* = (if (v == .string) std.meta.stringToEnum(E, v.string) else null) orelse
            return self.wrong(key, "one of its known words");
    }

    fn number(self: *const Section, key: []const u8, to: anytype) ConfigError!void {
        const T = @TypeOf(to.*);
        const v = self.get(key) orelse return;
        if (@typeInfo(T) == .float) {
            const n: f64 = switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |x| x,
                else => -1,
            };
            if (!(n >= 0 and n <= 1e9)) return self.wrong(key, "a number, 0 or more");
            to.* = @floatCast(n);
        } else {
            to.* = (if (v == .integer) std.math.cast(T, v.integer) else null) orelse
                return self.wrong(key, "a whole number, 0 or more, that isn't too large");
        }
    }

    fn list(self: *const Section, key: []const u8, to: *[]const []const u8) ConfigError!void {
        const v = self.get(key) orelse return;
        if (v != .array) return self.wrong(key, "a list of texts");
        const a = self.config.allocator;
        const out = try a.alloc([]const u8, v.array.items.len);
        self.config._allocated_arrays.append(a, out) catch |err| {
            a.free(out);
            return err;
        };
        for (v.array.items, out) |item, *o| {
            if (item != .string or std.mem.indexOfScalar(u8, item.string, 0) != null) return self.wrong(key, "a list of texts");
            o.* = try self.keep(item.string);
        }
        to.* = out;
    }

    fn keep(self: *const Section, s: []const u8) ConfigError![]const u8 {
        const a = self.config.allocator;
        const copy = try a.dupe(u8, s);
        self.config._allocated_strings.append(a, copy) catch |err| {
            a.free(copy);
            return err;
        };
        return copy;
    }
};

fn confirmationRules(tools: Section, v: std.json.Value) ConfigError![]const ConfirmationRule {
    const key = "require_confirmation";
    if (v != .array) return tools.wrong(key, "a list of objects");
    const a = tools.config.allocator;
    const out = try a.alloc(ConfirmationRule, v.array.items.len);
    tools.config._allocated_rule_arrays.append(a, out) catch |err| {
        a.free(out);
        return err;
    };
    for (v.array.items, out) |item, *rule| {
        if (item != .object) return tools.wrong(key, "a list of objects");
        const s: Section = .{ .config = tools.config, .fields = item.object, .why = tools.why, .name = key, .parent = &tools };
        rule.* = .{ .tool = "" };
        try s.text("tool", &rule.tool);
        if (rule.tool.len == 0) return s.wrong("tool", "the name of a tool");
        try s.text("pattern", &rule.pattern);
        try s.choice("risk_level", &rule.risk_level);
    }
    return out;
}

fn externalRules(rules: Section) ConfigError![]const ExternalRule {
    const a = rules.config.allocator;
    const out = try a.alloc(ExternalRule, rules.fields.count());
    rules.config._allocated_ext_rule_arrays.append(a, out) catch |err| {
        a.free(out);
        return err;
    };
    var it = rules.fields.iterator();
    for (out) |*rule| {
        const key = it.next().?.key_ptr.*;
        const s = try rules.section(key) orelse return rules.wrong(key, "an object");
        rule.* = .{ .command = try rules.keep(key) };
        try s.list("auto_subcommands", &rule.auto_subcommands);
        try s.list("confirm_subcommands", &rule.confirm_subcommands);
        try s.list("blocked_subcommands", &rule.blocked_subcommands);
    }
    return out;
}

/// Get config directories
pub fn getConfigDirs(allocator: std.mem.Allocator) ![]const []const u8 {
    var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer dirs.deinit(allocator);

    // User config
    const home = std.mem.span(std.c.getenv("HOME") orelse "/tmp");
    const user_dir = try std.fmt.allocPrint(allocator, "{s}/.config/zig_ai/agents/", .{home});
    try dirs.append(allocator, user_dir);

    return dirs.toOwnedSlice(allocator);
}

test "a configuration of the wrong kind says where" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "[]", " expected an object" },
        .{ "{\"sandbox\":7}", " sandbox: expected an object" },
        .{ "{\"sandbox\":{}}", " sandbox.root is missing" },
        .{ "{\"sandbox\":{\"root\":[]}}", " sandbox.root: expected text" },
        .{ "{\"sandbox\":{\"root\":\"/a\\u0000b\"}}", " sandbox.root: expected text" },
        .{ "{\"sandbox\":{\"root\":\"/r\",\"isolation\":\"jial\"}}", " sandbox.isolation: expected one of its known words" },
        .{ "{\"sandbox\":{\"root\":\"/r\",\"readonly_paths\":\"x\"}}", " sandbox.readonly_paths: expected a list of texts" },
        .{ "{\"sandbox\":{\"root\":\"/r\",\"readonly_paths\":[\"x\",7]}}", " sandbox.readonly_paths: expected a list of texts" },
        .{ "{\"sandbox\":{\"root\":\"/r\"},\"provider\":{\"max_turns\":-1}}", " provider.max_turns: expected a whole number, 0 or more, that isn't too large" },
        .{ "{\"sandbox\":{\"root\":\"/r\"},\"tools\":{\"execute_command\":{\"kill_process_group\":1}}}", " tools.execute_command.kill_process_group: expected true or false" },
        .{ "{\"sandbox\":{\"root\":\"/r\"},\"tools\":{\"external_rules\":{\"git\":7}}}", " tools.external_rules.git: expected an object" },
        .{ "{\"sandbox\":{\"root\":\"/r\"},\"tools\":{\"require_confirmation\":[{\"pattern\":\"x\"}]}}", " tools.require_confirmation.tool: expected the name of a tool" },
        .{ "{\"sandbox\":{\"root\":\"/r\"},\"orchestrator\":{\"max_cost_usd\":-1}}", " orchestrator.max_cost_usd: expected a number, 0 or more" },
        .{ "{\n\"sandbox\":{\"root\":\"/r\"},\n}", "3:1: SyntaxError" },
        .{ "{\"sandbox\":{\"root\":\"/r\",\"root\":\"/\"}}", "1:35: DuplicateField" },
    };
    for (cases) |c| {
        var buf: [512]u8 = undefined;
        var why: std.Io.Writer = .fixed(&buf);
        if (AgentConfig.parseJson(a, c[0], &why)) |got| {
            var g = got;
            g.deinit();
            return error.TestUnexpectedResult;
        } else |_| try std.testing.expectEqualStrings(c[1], why.buffered());
    }
}

test "a configuration with everything" {
    const a = std.testing.allocator;
    var why: std.Io.Writer = .fixed(&.{});
    var c = try AgentConfig.parseJson(a,
        \\{"agent_name":"n","system_prompt":null,"sandbox":{"root":"/r","isolation":"jail","pass_env":["A"]},
        \\"provider":{"name":"grok","temperature":1,"max_turns":3},
        \\"tools":{"enabled":["cat"],"require_confirmation":[{"tool":"rm","risk_level":"critical"}],
        \\"external_rules":{"git":{"blocked_subcommands":["push"]}}},"orchestrator":{"max_cost_usd":0.5}}
    , &why);
    defer c.deinit();
    try std.testing.expectEqualStrings("/r", c.sandbox.root);
    try std.testing.expectEqualStrings("A", c.sandbox.pass_env[0]);
    try std.testing.expectEqual(1, c.provider.temperature);
    try std.testing.expectEqual(3, c.provider.max_turns);
    try std.testing.expectEqualStrings("cat", c.tools.enabled[0]);
    try std.testing.expectEqual(.critical, c.tools.require_confirmation[0].risk_level);
    try std.testing.expectEqualStrings("push", c.tools.external_rules[0].blocked_subcommands[0]);
    try std.testing.expectEqual(0.5, c.orchestrator.?.max_cost_usd);
    try std.testing.expectEqual(null, c.system_prompt);
}
