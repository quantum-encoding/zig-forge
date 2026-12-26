// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Agent Tools Module
//! Provides tool registry, permission tier resolution, and execution dispatch

const std = @import("std");
pub const types = @import("types.zig");
pub const read_file = @import("read_file.zig");
pub const write_file = @import("write_file.zig");
pub const list_files = @import("list_files.zig");
pub const search_files = @import("search_files.zig");
pub const execute_command = @import("execute_command.zig");
pub const confirm_action = @import("confirm_action.zig");
pub const trash_file = @import("trash_file.zig");
pub const grep = @import("grep.zig");
pub const cat = @import("cat.zig");
pub const wc = @import("wc.zig");
pub const find = @import("find.zig");
pub const rm = @import("rm.zig");
pub const cp = @import("cp.zig");
pub const mv = @import("mv.zig");
pub const mkdir_tool = @import("mkdir_tool.zig");
pub const touch = @import("touch.zig");
pub const kill_process = @import("kill_process.zig");
pub const process_table = @import("process_table.zig");
pub const plan_tasks = @import("plan_tasks.zig");

pub const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const config = @import("../config.zig");

pub const ToolDefinition = types.ToolDefinition;
pub const ToolOutput = types.ToolOutput;
pub const ToolError = types.ToolError;
pub const all_tools = types.all_tools;
pub const getToolDef = types.getToolDef;
pub const formatToolsForClaude = types.formatToolsForClaude;
pub const formatToolsForOpenAI = types.formatToolsForOpenAI;

/// Tool registry for dispatching tool calls
/// Implements permission tier resolution and confirmation prompts
pub const ToolRegistry = struct {
    allocator: std.mem.Allocator,
    enabled_tools: []const []const u8,
    disabled_tools: []const []const u8 = &.{},
    limits: config.LimitsConfig,
    exec_config: config.ExecuteCommandConfig,
    permissions: config.PermissionsConfig,
    external_commands: config.ExternalCommandsConfig,
    external_rules: []const config.ExternalRule,
    // Legacy confirmation rules (kept for backward compat)
    confirmation_rules: []const config.ConfirmationRule,
    proc_table: process_table.ProcessTable,

    pub fn init(
        allocator: std.mem.Allocator,
        agent_config: *const config.AgentConfig,
    ) ToolRegistry {
        return .{
            .allocator = allocator,
            .enabled_tools = agent_config.tools.enabled,
            .disabled_tools = agent_config.tools.disabled,
            .limits = agent_config.limits,
            .exec_config = agent_config.tools.execute_command,
            .permissions = agent_config.tools.permissions,
            .external_commands = agent_config.tools.external_commands,
            .external_rules = agent_config.tools.external_rules,
            .confirmation_rules = agent_config.tools.require_confirmation,
            .proc_table = process_table.ProcessTable.init(allocator),
        };
    }

    pub fn deinit(self: *ToolRegistry) void {
        self.proc_table.deinit();
    }

    /// Check if a tool is enabled
    pub fn isToolEnabled(self: *const ToolRegistry, tool_name: []const u8) bool {
        return contains(self.enabled_tools, tool_name) and !contains(self.disabled_tools, tool_name);
    }

    // ─── Permission Tier Resolution ──────────────────────────────────

    /// Resolve permission tier for a native tool
    fn resolveNativeToolTier(self: *const ToolRegistry, tool_name: []const u8) config.PermissionTier {
        // Check auto list
        for (self.permissions.auto) |name| {
            if (std.mem.eql(u8, name, tool_name)) return .auto;
        }
        // Check confirm list
        for (self.permissions.confirm) |name| {
            if (std.mem.eql(u8, name, tool_name)) return .confirm;
        }
        // Default: confirm (safe default for unknown tools)
        return .confirm;
    }

    /// The strictest rule that any part of the command falls under: what it starts, and what
    /// that starts in turn where it is env, sudo and the like. The command is taken apart as
    /// for running it, so quotes and escapes make no difference.
    fn resolveExternalCommandTier(self: *const ToolRegistry, command: []const u8) config.PermissionTier {
        var parser = security.CommandParser.init(self.allocator);
        var parsed = parser.parse(command) catch return .confirm;
        defer parsed.deinit();

        const sub = if (parsed.program + 1 < parsed.args.len) parsed.args[parsed.program + 1] else null;
        var tier = self.programTier(parsed.args[parsed.program], sub);
        if (parsed.program > 0) tier = stricter(tier, self.programTier(parsed.args[0], null));
        return tier;
    }

    fn stricter(a: config.PermissionTier, b: config.PermissionTier) config.PermissionTier {
        return if (@intFromEnum(a) > @intFromEnum(b)) a else b;
    }

    fn programTier(self: *const ToolRegistry, program: []const u8, subcommand: ?[]const u8) config.PermissionTier {
        const tier = self.nameTier(std.fs.path.basename(program), subcommand);
        // A path can lead to anything that has the name.
        return if (std.mem.indexOfScalar(u8, program, '/') != null) stricter(tier, .confirm) else tier;
    }

    fn nameTier(self: *const ToolRegistry, name: []const u8, subcommand: ?[]const u8) config.PermissionTier {
        if (contains(self.permissions.blocked_commands, name)) return .blocked;
        if (contains(self.external_commands.blocked, name)) return .blocked;

        for (self.external_rules) |rule| {
            if (!std.mem.eql(u8, name, rule.command)) continue;
            const sub = subcommand orelse return .confirm;
            if (contains(rule.blocked_subcommands, sub)) return .blocked;
            if (contains(rule.confirm_subcommands, sub)) return .confirm;
            return if (contains(rule.auto_subcommands, sub)) .auto else .confirm;
        }

        if (contains(&.{ "sudo", "doas", "su", "chown", "chgrp" }, name)) return .askpass;
        if (contains(self.external_commands.confirm, name)) return .confirm;
        return if (contains(self.external_commands.auto, name)) .auto else .confirm;
    }

    /// Top-level tier resolution
    pub fn resolvePermissionTier(self: *const ToolRegistry, tool_name: []const u8, args_json: []const u8) config.PermissionTier {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, args_json, .{}) catch return .confirm;
        defer parsed.deinit();
        const args = arguments.object(parsed.value) catch return .confirm;

        const tier: config.PermissionTier = if (std.mem.eql(u8, tool_name, "execute_command")) blk: {
            // Without a command there is nothing to ask about.
            const command = arguments.string(args.get("command") orelse return .blocked) catch return .blocked;
            break :blk self.resolveExternalCommandTier(command);
        } else if (std.mem.eql(u8, tool_name, "confirm_action") or std.mem.eql(u8, tool_name, "kill_process"))
            // The one asks by itself, the other knows only the agent's own processes.
            .auto
        else
            self.resolveNativeToolTier(tool_name);

        return if (self.askedFor(tool_name, args)) stricter(tier, .confirm) else tier;
    }

    /// Whether a rule of `require_confirmation` is for this call. Its pattern is held against
    /// the command, or against each path.
    fn askedFor(self: *const ToolRegistry, tool_name: []const u8, args: std.json.ObjectMap) bool {
        for (self.confirmation_rules) |rule| {
            if (!std.mem.eql(u8, rule.tool, tool_name)) continue;
            const pattern = rule.pattern orelse return true;
            for ([_][]const u8{ "command", "path", "source", "destination", "paths" }) |key| {
                const v = args.get(key) orelse continue;
                switch (v) {
                    .string => |s| if (security.globMatch(pattern, s)) return true,
                    .array => |list| for (list.items) |x| {
                        if (x == .string and security.globMatch(pattern, x.string)) return true;
                    },
                    else => {},
                }
            }
        }
        return false;
    }

    /// Shows the call and gives the line that is typed.
    fn ask(allocator: std.mem.Allocator, buf: []u8, title: []const u8, tool_name: []const u8, shown: []const u8, question: []const u8) ![]const u8 {
        const all = try std.fmt.allocPrint(allocator, "\n\x1b[1;33m=== {s} ===\x1b[0m\n\x1b[1mTool:\x1b[0m {s}\n{s}\n\x1b[33m{s}\x1b[0m", .{ title, tool_name, shown, question });
        defer allocator.free(all);
        security.process.writeAll(2, all);
        const n = std.c.read(0, buf.ptr, buf.len);
        return if (n <= 0) "" else std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
    }

    // ─── Tool Execution ──────────────────────────────────────────────

    /// Execute a tool by name with JSON arguments
    /// Resolves permission tier and prompts as needed
    pub fn executeTool(self: *ToolRegistry, sandbox: *security.Sandbox, tool_name: []const u8, args_json: []const u8) !ToolOutput {
        if (!self.isToolEnabled(tool_name)) {
            return ToolOutput.error_result(self.allocator, "Tool not enabled");
        }

        // Resolve permission tier
        const tier = self.resolvePermissionTier(tool_name, args_json);

        if (tier == .blocked) {
            return ToolOutput.error_result(self.allocator, "Operation not permitted by security policy");
        }
        if (tier != .auto) {
            const shown = try arguments.describe(self.allocator, args_json) orelse
                return ToolOutput.error_result(self.allocator, "Invalid arguments");
            defer self.allocator.free(shown);
            var buf: [256]u8 = undefined;
            const answer = if (tier == .askpass)
                try ask(self.allocator, &buf, "ELEVATED PERMISSION REQUIRED", tool_name, shown, "Type \"yes\" to proceed: ")
            else
                try ask(self.allocator, &buf, "CONFIRM", tool_name, shown, "Allow? [y/N]: ");
            const approved = if (tier == .askpass) std.mem.eql(u8, answer, "yes") else answer.len > 0 and std.ascii.toLower(answer[0]) == 'y';
            if (!approved) return ToolOutput.error_result(self.allocator, "Operation denied by user");
        }

        // Dispatch to tool implementation
        return self.dispatchTool(sandbox, tool_name, args_json);
    }

    /// Dispatch to the appropriate tool implementation
    fn dispatchTool(self: *ToolRegistry, sandbox: *security.Sandbox, tool_name: []const u8, args_json: []const u8) !ToolOutput {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        if (std.mem.eql(u8, tool_name, "read_file")) {
            const args = read_file.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for read_file");
            };
            return read_file.execute(self.allocator, sandbox, args, self.limits.max_file_size_bytes);
        }

        if (std.mem.eql(u8, tool_name, "write_file")) {
            const args = write_file.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for write_file");
            };
            return write_file.execute(self.allocator, sandbox, args, self.limits.max_file_size_bytes);
        }

        if (std.mem.eql(u8, tool_name, "list_files")) {
            var args = list_files.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for list_files");
            };
            args.max_depth = @min(args.max_depth, self.limits.max_directory_depth);
            return list_files.execute(self.allocator, sandbox, args, self.limits.max_files_per_operation);
        }

        if (std.mem.eql(u8, tool_name, "search_files")) {
            const args = search_files.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for search_files");
            };
            return search_files.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "execute_command")) {
            const args = execute_command.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for execute_command");
            };
            return execute_command.execute(self.allocator, sandbox, args, self.exec_config, &self.proc_table);
        }

        if (std.mem.eql(u8, tool_name, "confirm_action")) {
            const args = confirm_action.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for confirm_action");
            };
            return confirm_action.execute(self.allocator, args);
        }

        if (std.mem.eql(u8, tool_name, "trash_file")) {
            const args = trash_file.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for trash_file");
            };
            return trash_file.execute(self.allocator, sandbox, args, self.limits.max_file_size_bytes);
        }

        if (std.mem.eql(u8, tool_name, "grep")) {
            const args = grep.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for grep");
            };
            return grep.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "cat")) {
            const args = cat.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for cat");
            };
            return cat.execute(self.allocator, sandbox, args, self.limits.max_file_size_bytes);
        }

        if (std.mem.eql(u8, tool_name, "wc")) {
            const args = wc.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for wc");
            };
            return wc.execute(self.allocator, sandbox, args, self.limits.max_file_size_bytes);
        }

        if (std.mem.eql(u8, tool_name, "find")) {
            var args = find.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for find");
            };
            args.max_depth = @min(args.max_depth, self.limits.max_directory_depth);
            return find.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "rm")) {
            const args = rm.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for rm");
            };
            return rm.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "cp")) {
            const args = cp.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for cp");
            };
            return cp.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "mv")) {
            const args = mv.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for mv");
            };
            return mv.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "mkdir")) {
            const args = mkdir_tool.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for mkdir");
            };
            return mkdir_tool.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "touch")) {
            const args = touch.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for touch");
            };
            return touch.execute(self.allocator, sandbox, args);
        }

        if (std.mem.eql(u8, tool_name, "kill_process")) {
            const args = kill_process.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for kill_process");
            };
            return kill_process.execute(self.allocator, &self.proc_table, args);
        }

        if (std.mem.eql(u8, tool_name, "plan_tasks")) {
            const args = plan_tasks.parseArgs(arena.allocator(), args_json) catch {
                return ToolOutput.error_result(self.allocator, "Invalid arguments for plan_tasks");
            };
            return plan_tasks.execute(self.allocator, args);
        }

        return ToolOutput.error_result(self.allocator, "Unknown tool");
    }

    /// Get tool definitions JSON for AI provider
    pub fn getToolDefinitionsJson(self: *const ToolRegistry, format: ToolFormat) ![]const u8 {
        return switch (format) {
            .claude => formatToolsForClaude(self.allocator, self.enabled_tools),
            .openai => formatToolsForOpenAI(self.allocator, self.enabled_tools),
        };
    }

    pub const ToolFormat = enum {
        claude,
        openai,
    };
};

// ─── Helpers ─────────────────────────────────────────────────────────

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

// Tests
test {
    _ = @import("tools_test.zig");
}
