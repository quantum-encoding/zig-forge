//! Configuration loading and management for claude-shepherd

const std = @import("std");
const posix = std.posix;

pub const Config = struct {
    log_level: LogLevel = .info,
    chronos_log_path: []const u8 = "/var/log/chronos",
    socket_path: []const u8 = "/tmp/claude-shepherd.sock",
    poll_interval_ms: u32 = 100,
    max_concurrent_claudes: u32 = 8,
    auto_approve_timeout_ms: u32 = 30000,

    pub const LogLevel = enum {
        debug,
        info,
        warn,
        @"error",
    };

    pub fn load(allocator: std.mem.Allocator, path: ?[]const u8) !Config {
        const config_path = path orelse blk: {
            // Default: ~/.config/claude-shepherd/config.json
            const home = std.posix.getenv("HOME") orelse "/tmp";
            break :blk try std.fmt.allocPrint(allocator, "{s}/.config/claude-shepherd/config.json", .{home});
        };
        defer if (path == null) allocator.free(config_path);

        // Try to read config file
        const file = std.fs.cwd().openFile(config_path, .{}) catch {
            // Return defaults if file doesn't exist
            return Config{};
        };
        defer file.close();

        var buf: [8192]u8 = undefined;
        const n = file.read(&buf) catch return Config{};
        if (n == 0) return Config{};

        // Parse JSON manually (simplified)
        var cfg = Config{};

        // Look for poll_interval_ms
        if (std.mem.indexOf(u8, buf[0..n], "\"poll_interval_ms\":")) |idx| {
            const start = idx + 19;
            var end = start;
            while (end < n and (buf[end] >= '0' and buf[end] <= '9')) : (end += 1) {}
            if (end > start) {
                cfg.poll_interval_ms = std.fmt.parseInt(u32, buf[start..end], 10) catch 100;
            }
        }

        // Look for max_concurrent_claudes
        if (std.mem.indexOf(u8, buf[0..n], "\"max_concurrent_claudes\":")) |idx| {
            const start = idx + 25;
            var end = start;
            while (end < n and (buf[end] >= '0' and buf[end] <= '9')) : (end += 1) {}
            if (end > start) {
                cfg.max_concurrent_claudes = std.fmt.parseInt(u32, buf[start..end], 10) catch 8;
            }
        }

        return cfg;
    }

    pub fn save(self: *const Config, allocator: std.mem.Allocator, path: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(allocator, self.*, .{ .whitespace = .indent_2 });
        defer allocator.free(json);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
    }
};

pub const PolicyConfig = struct {
    always_allow: std.ArrayListUnmanaged(Rule) = .empty,
    always_prompt: std.ArrayListUnmanaged(Rule) = .empty,
    auto_approve: std.ArrayListUnmanaged(AutoApprove) = .empty,

    pub const Rule = struct {
        cmd: []const u8,
        args: ?[]const u8 = null,
        pattern: ?[]const u8 = null,
        condition: ?[]const u8 = null,
        reason: ?[]const u8 = null,
    };

    pub const AutoApprove = struct {
        pattern: []const u8,
        scope: Scope = .session,
        count: ?u32 = null,

        pub const Scope = enum {
            session,
            permanent,
            count_limited,
        };
    };

    pub fn load(allocator: std.mem.Allocator) !PolicyConfig {
        var cfg = PolicyConfig{};

        // Default always_allow rules
        try cfg.always_allow.append(allocator, .{ .cmd = "zig", .args = "build *" });
        try cfg.always_allow.append(allocator, .{ .cmd = "cat" });
        try cfg.always_allow.append(allocator, .{ .cmd = "ls" });
        try cfg.always_allow.append(allocator, .{ .cmd = "tree" });
        try cfg.always_allow.append(allocator, .{ .cmd = "find" });
        try cfg.always_allow.append(allocator, .{ .cmd = "head" });
        try cfg.always_allow.append(allocator, .{ .cmd = "tail" });
        try cfg.always_allow.append(allocator, .{ .pattern = "./zig-out/bin/*" });

        // Default always_prompt rules
        try cfg.always_prompt.append(allocator, .{ .cmd = "rm", .reason = "destructive operation" });
        try cfg.always_prompt.append(allocator, .{ .cmd = "sudo", .reason = "privilege escalation" });
        try cfg.always_prompt.append(allocator, .{ .cmd = "mv", .args = "dest_outside_project", .reason = "file movement" });

        return cfg;
    }

    pub fn deinit(self: *PolicyConfig, allocator: std.mem.Allocator) void {
        self.always_allow.deinit(allocator);
        self.always_prompt.deinit(allocator);
        self.auto_approve.deinit(allocator);
    }
};

pub const QueueConfig = struct {
    pending_tasks: std.ArrayListUnmanaged(Task) = .empty,
    pre_responses: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub const Task = struct {
        id: u64,
        prompt: []const u8,
        status: Status,
        depends_on: ?u64 = null,
        pre_response: ?[]const u8 = null,

        pub const Status = enum {
            queued,
            running,
            completed,
            failed,
        };
    };

    pub fn load(allocator: std.mem.Allocator) !QueueConfig {
        _ = allocator;
        return QueueConfig{};
    }

    pub fn deinit(self: *QueueConfig, allocator: std.mem.Allocator) void {
        self.pending_tasks.deinit(allocator);
        self.pre_responses.deinit(allocator);
    }
};

test "Config defaults" {
    const cfg = Config{};
    try std.testing.expectEqual(@as(u32, 100), cfg.poll_interval_ms);
    try std.testing.expectEqual(@as(u32, 8), cfg.max_concurrent_claudes);
}

test "a saved config has its values as they were" {
    const a = std.testing.allocator;
    const odd = "/a\"b\\c\nd";
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/claude_shepherd_test_{x}", .{std.testing.random_seed});
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = try std.fs.path.join(a, &.{ dir, "x", "config.json" });
    defer a.free(path);

    const cfg: Config = .{ .chronos_log_path = odd, .log_level = .@"error", .poll_interval_ms = 7 };
    try cfg.save(a, path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16));
    defer a.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try std.testing.expectEqualStrings(odd, o.get("chronos_log_path").?.string);
    try std.testing.expectEqualStrings("error", o.get("log_level").?.string);
    try std.testing.expectEqual(7, o.get("poll_interval_ms").?.integer);
}
