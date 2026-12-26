// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Path validation for the agent's own tools, command validation, and zig-jail for the commands
//! where the configuration asks for it.

const std = @import("std");
const builtin = @import("builtin");
const path_validator = @import("path_validator.zig");
const command_validator = @import("command_validator.zig");
const process = @import("process.zig");
const beneath = @import("beneath.zig");

pub const SandboxError = error{
    PathOutsideSandbox,
    PathNotWritable,
    InvalidPath,
    CommandNotAllowed,
    BannedPatternMatch,
    SandboxInitFailed,
    IsolationUnavailable,
    UnsupportedPlatform,
    OutOfMemory,
};

/// What keeps a command that is allowed to run inside the sandbox: nothing, or zig-jail.
pub const Isolation = enum { none, jail };

pub const SandboxConfig = struct {
    root: []const u8,
    writable_paths: []const []const u8 = &.{},
    readonly_paths: []const []const u8 = &.{},
    allow_network: bool = false,
    isolation: Isolation = .none,
    jail_program: []const u8 = "zig-jail",
    /// Null is zig-jail's own default.
    jail_profiles: ?[]const u8 = null,
    allowed_commands: []const []const u8 = &.{},
    banned_patterns: []const []const u8 = &.{},
    /// Environment variables that commands get besides the usual ones.
    pass_env: []const []const u8 = &.{},
};

pub const Sandbox = struct {
    allocator: std.mem.Allocator,
    config: SandboxConfig,
    path_val: path_validator.PathValidator,
    cmd_val: command_validator.CommandValidator,
    platform: Platform,
    /// What a command is started with, up to "--". Empty until `isolate`.
    jail: []const [:0]const u8 = &.{},

    pub const Platform = enum {
        linux,
        macos,
        other,

        pub fn current() Platform {
            return switch (builtin.os.tag) {
                .linux => .linux,
                .macos => .macos,
                else => .other,
            };
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: SandboxConfig) !Sandbox {
        var path_val = try path_validator.PathValidator.init(
            allocator,
            config.root,
            config.writable_paths,
            config.readonly_paths,
        );
        errdefer path_val.deinit();

        const cmd_val = command_validator.CommandValidator.init(
            allocator,
            config.allowed_commands,
            config.banned_patterns,
        );

        return Sandbox{
            .allocator = allocator,
            .config = config,
            .path_val = path_val,
            .cmd_val = cmd_val,
            .platform = Platform.current(),
        };
    }

    /// With `isolation` set, makes sure that a jail really holds a command before any runs.
    /// The writable paths must exist. An error means that nothing may be run.
    pub fn isolate(self: *Sandbox) !void {
        if (self.config.isolation == .none) return;
        if (self.platform != .linux) return SandboxError.IsolationUnavailable;
        const prefix = try self.jailArgs();
        errdefer self.freeArgs(prefix);
        // The program may write to /tmp in its jail, but the host never sees it.
        const env = try self.environment(self.allocator);
        defer self.allocator.free(env);
        const code = try process.wait(self.allocator, prefix, &.{"true"}, env);
        if (code != 0) return SandboxError.IsolationUnavailable;
        self.jail = prefix;
    }

    /// What a command gets of this process's environment. The rest, the providers' keys among
    /// it, is not for programs that a model starts. The strings are the environment's own.
    pub fn environment(self: *const Sandbox, allocator: std.mem.Allocator) ![:null]?[*:0]u8 {
        var out: std.ArrayListUnmanaged(?[*:0]u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            const name = std.mem.sliceTo(std.mem.span(entry), '=');
            if (passed(name, &.{ "PATH", "HOME", "USER", "LANG", "TERM", "TMPDIR" }) or
                std.mem.startsWith(u8, name, "LC_") or passed(name, self.config.pass_env))
                try out.append(allocator, entry);
        }
        return out.toOwnedSliceSentinel(allocator, null);
    }

    fn passed(name: []const u8, list: []const []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, name)) return true;
        return false;
    }

    fn jailArgs(self: *Sandbox) ![]const [:0]const u8 {
        const a = self.allocator;
        var out: std.ArrayListUnmanaged([:0]const u8) = .empty;
        errdefer {
            for (out.items) |x| a.free(x);
            out.deinit(a);
        }
        try self.add(&out, "{s}", .{self.config.jail_program});
        try self.add(&out, "--profile={s}", .{if (self.config.allow_network) "agent-net" else "agent"});
        if (self.config.jail_profiles) |d| try self.add(&out, "--profile-dir={s}", .{d});
        const all = self.config.writable_paths.len == 0;
        try self.bind(&out, self.path_val.canonical_root, if (all) "" else ":ro");
        for (self.config.writable_paths) |p| try self.bind(&out, p, "");
        for (self.config.readonly_paths) |p| try self.bind(&out, p, ":ro");
        try self.add(&out, "--", .{});
        return out.toOwnedSlice(a);
    }

    fn add(self: *Sandbox, out: *std.ArrayListUnmanaged([:0]const u8), comptime fmt: []const u8, args: anytype) !void {
        const x = try std.fmt.allocPrintSentinel(self.allocator, fmt, args, 0);
        errdefer self.allocator.free(x);
        try out.append(self.allocator, x);
    }

    fn bind(self: *Sandbox, out: *std.ArrayListUnmanaged([:0]const u8), path: []const u8, mode: []const u8) !void {
        const p = try self.validatePath(path);
        defer self.allocator.free(p);
        // zig-jail's separator.
        if (std.mem.indexOfScalar(u8, p, ':') != null) return SandboxError.IsolationUnavailable;
        try self.add(out, "--bind={s}:{s}{s}", .{ p, p, mode });
    }

    fn freeArgs(self: *Sandbox, args: []const [:0]const u8) void {
        for (args) |x| self.allocator.free(x);
        self.allocator.free(args);
    }

    pub fn deinit(self: *Sandbox) void {
        if (self.jail.len > 0) self.freeArgs(self.jail);
        self.path_val.deinit();
    }

    /// Validate a path is within sandbox, return canonical path
    /// Caller owns returned memory
    pub fn validatePath(self: *Sandbox, path: []const u8) ![]const u8 {
        return self.path_val.validatePath(path) catch |err| {
            return switch (err) {
                path_validator.PathError.PathOutsideSandbox => SandboxError.PathOutsideSandbox,
                path_validator.PathError.PathContainsNullByte => SandboxError.PathOutsideSandbox,
                error.OutOfMemory => SandboxError.OutOfMemory,
                else => SandboxError.InvalidPath,
            };
        };
    }

    /// Check if path is writable
    pub fn isWritable(self: *const Sandbox, canonical_path: []const u8) bool {
        return self.path_val.isWritable(canonical_path);
    }

    /// Validate path and ensure it's writable
    pub fn validateWritablePath(self: *Sandbox, path: []const u8) ![]const u8 {
        const canonical = try self.validatePath(path);
        errdefer self.allocator.free(canonical);

        if (!self.isWritable(canonical)) {
            return SandboxError.PathNotWritable;
        }

        return canonical;
    }

    /// The name itself, a link not followed, where it may be deleted or moved with all that
    /// is below it.
    pub fn validateRemovable(self: *Sandbox, path: []const u8) ![]const u8 {
        const entry = self.path_val.validateEntry(path) catch |err| return switch (err) {
            error.OutOfMemory => SandboxError.OutOfMemory,
            else => SandboxError.PathOutsideSandbox,
        };
        errdefer self.allocator.free(entry);
        if (!self.isWritable(entry) or self.path_val.holdsReadonly(entry)) return SandboxError.PathNotWritable;
        return entry;
    }

    /// Where the tools open what was validated.
    pub fn files(self: *const Sandbox) beneath.Root {
        return .{ .path = self.path_val.canonical_root };
    }

    /// Validate a command against security rules
    pub fn validateCommand(self: *Sandbox, command: []const u8) !void {
        self.cmd_val.validate(command) catch |err| {
            return switch (err) {
                command_validator.CommandError.CommandNotAllowed => SandboxError.CommandNotAllowed,
                command_validator.CommandError.BannedPatternMatch => SandboxError.BannedPatternMatch,
                else => SandboxError.CommandNotAllowed,
            };
        };
    }

    /// Get sandbox root path
    pub fn getRoot(self: *const Sandbox) []const u8 {
        return self.path_val.canonical_root;
    }

    /// What holds for the commands that the agent runs, for display.
    pub fn getPlatformInfo(self: *const Sandbox) []const u8 {
        return if (self.hasStrongIsolation())
            "zig-jail, tried and holding"
        else
            "path and command rules only; commands run with your rights, network included";
    }

    /// Whether the kernel keeps commands inside the sandbox.
    pub fn hasStrongIsolation(self: *const Sandbox) bool {
        return self.jail.len > 0;
    }
};

// Default banned patterns for dangerous operations
pub const default_banned_patterns = [_][]const u8{
    "rm -rf /",
    "rm -rf ~",
    "rm -rf /*",
    "rm -r -f /",
    "rm -r -f ~",
    "dd if=/dev/*",
    "mkfs*",
    "> /dev/*",
    ":(){ :|:& };:",
    "chmod 777 /",
    "chmod -R 777 /",
    "chown -R * /",
    "curl*|*sh",
    "wget*|*sh",
    "sudo *",
    "su -",
    "su root",
};

// Default safe commands for basic file operations
pub const default_allowed_commands = [_][]const u8{
    "ls",
    "cat",
    "head",
    "tail",
    "grep",
    "find",
    "wc",
    "diff",
    "file",
    "stat",
    "pwd",
    "echo",
    "printf",
    "sort",
    "uniq",
    "cut",
    "tr",
    "sed",
    "awk",
};

// Tests
test "sandbox path validation" {
    const allocator = std.testing.allocator;

    var sandbox = try Sandbox.init(allocator, .{
        .root = "/tmp/test-sandbox",
    });
    defer sandbox.deinit();

    // Paths within sandbox should work (after creation)
    // Note: This test assumes /tmp exists
}

test "sandbox command validation" {
    const allocator = std.testing.allocator;

    var sandbox = try Sandbox.init(allocator, .{
        .root = "/tmp/test",
        .allowed_commands = &default_allowed_commands,
        .banned_patterns = &default_banned_patterns,
    });
    defer sandbox.deinit();

    // ls should be allowed
    try sandbox.validateCommand("ls -la");

    // rm should not be allowed (not in whitelist)
    try std.testing.expectError(SandboxError.CommandNotAllowed, sandbox.validateCommand("rm file.txt"));
}

test "no isolation is claimed" {
    var sandbox = try Sandbox.init(std.testing.allocator, .{ .root = "." });
    defer sandbox.deinit();
    try std.testing.expect(!sandbox.hasStrongIsolation());
    try std.testing.expect(std.mem.indexOf(u8, sandbox.getPlatformInfo(), "jail") == null);
}

test "a path that may not be written to" {
    var sandbox = try Sandbox.init(std.testing.allocator, .{ .root = "/usr", .writable_paths = &.{"/usr/nosuch"} });
    defer sandbox.deinit();
    try std.testing.expectError(SandboxError.PathNotWritable, sandbox.validateWritablePath("/usr/bin"));
}

test "a jail that can't be made is an error, and nothing is claimed" {
    const a = std.testing.allocator;
    // One that isn't there, one that fails, and one that a path can't be told to.
    const cases = [_]SandboxConfig{
        .{ .root = "/usr", .isolation = .jail, .jail_program = "/nosuch/zig-jail" },
        .{ .root = "/usr", .isolation = .jail, .jail_program = "false" },
        .{ .root = "/usr", .isolation = .jail, .jail_program = "true", .writable_paths = &.{"a:b"} },
        .{ .root = "/usr", .isolation = .jail, .jail_program = "true", .writable_paths = &.{"/etc"} },
    };
    for (cases) |c| {
        var sandbox = try Sandbox.init(a, c);
        defer sandbox.deinit();
        if (sandbox.isolate()) |_| return error.Isolated else |_| {}
        try std.testing.expect(!sandbox.hasStrongIsolation());
    }
}

test "what zig-jail is told" {
    var sandbox = try Sandbox.init(std.testing.allocator, .{
        .root = "/usr",
        .writable_paths = &.{ "bin", "/usr/lib/x" },
        .readonly_paths = &.{"bin/y"},
        .isolation = .jail,
        .jail_profiles = "/p",
    });
    defer sandbox.deinit();
    const args = try sandbox.jailArgs();
    defer sandbox.freeArgs(args);
    const expected = [_][]const u8{ "zig-jail", "--profile=agent", "--profile-dir=/p", "--bind=/usr:/usr:ro", "--bind=/usr/bin:/usr/bin", "--bind=/usr/lib/x:/usr/lib/x", "--bind=/usr/bin/y:/usr/bin/y:ro", "--" };
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |e, g| try std.testing.expectEqualStrings(e, g);
}
