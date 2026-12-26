// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! execute_command tool implementation
//! Runs shell commands with security validation and process group management

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const config = @import("../config.zig");
const process_table = @import("process_table.zig");

// Zig 0.16 compatible - get monotonic time in nanoseconds
fn getMonotonicNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

pub const ExecuteCommandArgs = struct {
    command: []const u8,
    working_dir: []const u8 = ".",
};

/// Execute execute_command tool
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: ExecuteCommandArgs,
    exec_config: config.ExecuteCommandConfig,
    proc_table: ?*process_table.ProcessTable,
) !types.ToolOutput {
    // Validate command against security rules
    sandbox.validateCommand(args.command) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.CommandNotAllowed => "Command not in allowed list",
            security.SandboxError.BannedPatternMatch => "Command matches banned pattern",
            else => "Command validation failed",
        });
    };

    // Validate working directory
    const work_dir = sandbox.validatePath(args.working_dir) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Working directory is outside sandbox",
            else => "Invalid working directory",
        });
    };
    defer allocator.free(work_dir);

    // Execute command
    const result = runCommand(allocator, sandbox, args.command, work_dir, exec_config, proc_table) catch |err| {
        const msg = switch (err) {
            error.Timeout => "Command timed out",
            error.ForkFailed => "Failed to execute command",
            else => "Command execution failed",
        };
        return types.ToolOutput.error_result(allocator, msg);
    };

    return result;
}

/// Run command using fork/exec with process group management.
///
/// Audit (SHELL-CHILD): the child previously did `execve("/bin/sh",
/// ["sh", "-c", command, null])`, which is an RCE primitive — an
/// agent-controlled `command` containing `;`, `$()`, backticks,
/// pipes, or redirects would run those AS SHELL CODE. The fork now
/// runs the program directly via execvp: argv[0] resolves through
/// PATH, every subsequent argv element is opaque bytes to the
/// program. Shell metacharacters in argv items are inert.
///
/// Tokenization happens in the PARENT (before fork) so any
/// allocation failure surfaces as a clean tool error rather than
/// dying in the child after fork (when allocator state is fragile).
/// The argv arrays live in the parent's address space until execvp;
/// fork copies the whole address space so the pointers are valid in
/// the child without further allocation.
///
/// Audit (validator/executor tokenizer parity): argv is built from the
/// SAME quote/escape-aware `command_parser.parse` that `validateCommand`
/// used to approve the command — not a separate whitespace split. The
/// previous `tokenizeAny(u8, command, " \t")` re-tokenizer ignored
/// quotes/escapes, so a quoted command (e.g. `grep "a b" file`) would
/// validate as three tokens but exec as four, and the allowlist gate
/// could reason about a different token stream than the one handed to
/// execvp. Re-running the deterministic parser on the same immutable
/// `command` string yields exactly the argv the validator approved.
///
/// The sandbox's jail comes before the command's own argv: with it, zig-jail starts the command, and there
/// is no way back to a bare run when it can't.
fn runCommand(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    command: []const u8,
    work_dir: []const u8,
    exec_config: config.ExecuteCommandConfig,
    proc_table: ?*process_table.ProcessTable,
) !types.ToolOutput {
    // Tokenize the command into argv in the parent using the security
    // command parser — the identical routine (and identical input) that
    // `sandbox.validateCommand` ran, so the executed argv is guaranteed
    // to match the validated token stream. Shell features
    // (pipes/redirects/expansion) do not work; the agent must issue
    // multiple tool calls instead.
    var parser = security.command_parser.CommandParser.init(allocator);
    var parsed = parser.parse(command) catch return error.ForkFailed;
    defer parsed.deinit();

    var argv_storage: std.ArrayListUnmanaged([:0]u8) = .empty;
    defer {
        for (argv_storage.items) |s| allocator.free(s);
        argv_storage.deinit(allocator);
    }
    var argv_ptrs: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    defer argv_ptrs.deinit(allocator);

    const jail = sandbox.jail;
    for (jail) |x| try argv_ptrs.append(allocator, x.ptr);
    for (parsed.args) |tok| {
        const z = try allocator.allocSentinel(u8, tok.len, 0);
        @memcpy(z, tok);
        try argv_storage.append(allocator, z);
        try argv_ptrs.append(allocator, z.ptr);
    }
    try argv_ptrs.append(allocator, null);

    if (argv_storage.items.len == 0) return error.ForkFailed;

    // Null-terminate work_dir for chdir(2). Allocating in the
    // parent (not the child) keeps the post-fork window free of
    // allocator calls — async-signal-safety best-effort.
    const work_dir_z = try allocator.allocSentinel(u8, work_dir.len, 0);
    defer allocator.free(work_dir_z);
    @memcpy(work_dir_z, work_dir);

    const env = try sandbox.environment(allocator);
    defer allocator.free(env);

    // Create pipes for stdout/stderr
    var stdout_pipe: [2]c_int = undefined;
    var stderr_pipe: [2]c_int = undefined;

    if (std.c.pipe(&stdout_pipe) != 0 or std.c.pipe(&stderr_pipe) != 0) {
        return error.ForkFailed;
    }

    const pid = std.c.fork();
    if (pid < 0) {
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child process
        // A session of its own: a process group to kill, and no way to the terminal where
        // the user is asked for permission.
        _ = security.process.setsid();
        const none = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        _ = std.c.dup2(none, 0);

        // Close read ends
        _ = std.c.close(stdout_pipe[0]);
        _ = std.c.close(stderr_pipe[0]);

        // Redirect stdout/stderr
        _ = std.c.dup2(stdout_pipe[1], 1);
        _ = std.c.dup2(stderr_pipe[1], 2);
        _ = std.c.close(stdout_pipe[1]);
        _ = std.c.close(stderr_pipe[1]);

        // Change to working directory
        if (std.c.chdir(work_dir_z.ptr) != 0) {
            std.c._exit(1);
        }

        // execvp: PATH-resolved exec of argv[0]. The argv array is
        // built from the model-supplied command via the security
        // command parser (the same tokens the validator approved);
        // no shell is invoked, so shell metacharacters in argv items
        // are inert.
        std.c.environ = env.ptr;
        const prog: [*:0]const u8 = argv_ptrs.items[0].?;
        // execvp takes a non-const argv per POSIX signature, but
        // it does not modify the elements. The cast is required
        // to satisfy the type.
        _ = security.process.execvp(prog, @ptrCast(argv_ptrs.items.ptr));
        std.c._exit(127);
    }

    // Parent process
    // Close write ends
    _ = std.c.close(stdout_pipe[1]);
    _ = std.c.close(stderr_pipe[1]);

    // Register in process table
    if (proc_table) |pt| {
        pt.register(pid, pid, command) catch {};
    }

    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    var stderr_output: std.ArrayListUnmanaged(u8) = .empty;
    defer stderr_output.deinit(allocator);

    var pipes = [2]std.c.pollfd{
        .{ .fd = stdout_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = stderr_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
    };
    defer for (pipes) |p| {
        if (p.fd >= 0) _ = std.c.close(p.fd);
    };
    const into = [2]*std.ArrayListUnmanaged(u8){ &output, &stderr_output };
    const most = [2]usize{ exec_config.max_output_bytes, 4096 };

    const timeout_ns: i128 = @as(i128, exec_config.timeout_ms) * 1_000_000;
    const start_ns: i128 = getMonotonicNs();
    var status: c_int = 0;
    var ended = false;
    // What the command left in its pipes is at most this; a process that it left behind can
    // go on writing.
    var left: usize = 1 << 20;

    while (true) {
        if (!ended and getMonotonicNs() - start_ns > timeout_ns) {
            if (exec_config.kill_process_group) _ = std.c.kill(-pid, std.c.SIG.KILL);
            _ = std.c.kill(pid, std.c.SIG.KILL);
            _ = std.c.waitpid(pid, &status, 0);
            if (proc_table) |pt| {
                pt.updateStatus(pid, .timed_out, null);
            }
            return error.Timeout;
        }
        if (!ended) ended = std.c.waitpid(pid, &status, 1) == pid; // WNOHANG

        const ready = std.c.poll(&pipes, pipes.len, if (ended) 0 else 10);
        if (ready <= 0) {
            if (ended) break;
            continue;
        }
        for (&pipes, into, most) |*p, list, max| {
            if (p.fd < 0 or p.revents == 0) continue;
            var buf: [4096]u8 = undefined;
            const n = std.c.read(p.fd, &buf, buf.len);
            if (n <= 0) {
                _ = std.c.close(p.fd);
                p.fd = -1;
                continue;
            }
            const got = buf[0..@intCast(n)];
            try list.appendSlice(allocator, got[0..@min(got.len, max -| list.items.len)]);
            if (ended) left -|= got.len;
        }
        if (left == 0) break;
    }

    // Check exit status
    const signal = status & 0x7f;
    const exit_code = (status >> 8) & 0xFF;

    // Update process table
    if (proc_table) |pt| {
        pt.updateStatus(pid, if (signal == 0) .completed else .killed, @intCast(exit_code));
    }

    if (exit_code != 0 or signal != 0) {
        var error_msg: std.ArrayListUnmanaged(u8) = .empty;
        defer error_msg.deinit(allocator);

        const header = if (signal != 0)
            try std.fmt.allocPrint(allocator, "Command was killed by signal {d}", .{signal})
        else
            try std.fmt.allocPrint(allocator, "Command exited with code {d}", .{exit_code});
        defer allocator.free(header);
        try error_msg.appendSlice(allocator, header);
        if (jail.len > 0 and exit_code == 125) try error_msg.appendSlice(allocator, " (zig-jail's own code for a jail that could not be made; the command did not run)");

        if (stderr_output.items.len > 0) {
            try error_msg.appendSlice(allocator, "\nstderr: ");
            try error_msg.appendSlice(allocator, stderr_output.items);
        }

        if (output.items.len > 0) {
            try error_msg.appendSlice(allocator, "\nstdout: ");
            try error_msg.appendSlice(allocator, output.items);
        }

        return types.ToolOutput{
            .success = false,
            .content = try output.toOwnedSlice(allocator),
            .error_message = try error_msg.toOwnedSlice(allocator),
            .allocator = allocator,
        };
    }

    return types.ToolOutput{
        .success = true,
        .content = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !ExecuteCommandArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const command = obj.get("command") orelse return error.InvalidArguments;

    // Always allocate strings so they can be uniformly freed by caller
    return ExecuteCommandArgs{
        .command = try allocator.dupe(u8, try arguments.string(command)),
        .working_dir = if (obj.get("working_dir")) |w| try allocator.dupe(u8, try arguments.string(w)) else try allocator.dupe(u8, "."),
    };
}

// Needs a real zig-jail: ZIG_AI_JAIL is its path, ZIG_AI_JAIL_PROFILES its profiles.
test "commands in a jail" {
    const program = std.mem.span(std.c.getenv("ZIG_AI_JAIL") orelse return error.SkipZigTest);
    const profiles = std.mem.span(std.c.getenv("ZIG_AI_JAIL_PROFILES") orelse return error.SkipZigTest);
    const a = std.testing.allocator;
    const base = try std.fmt.allocPrintSentinel(a, "{s}/.zig-ai-jail.{d}", .{ std.mem.span(std.c.getenv("HOME").?), std.c.getpid() }, 0);
    defer a.free(base);
    const work = try std.fmt.allocPrintSentinel(a, "{s}/work", .{base}, 0);
    defer a.free(work);
    for ([_][:0]const u8{ base, work }) |d| try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(d, 0o700));
    defer {
        _ = std.c.rmdir(work);
        _ = std.c.rmdir(base);
    }

    var sandbox = try security.Sandbox.init(a, .{
        .root = base,
        .writable_paths = &.{"work"},
        .allowed_commands = &.{ "sh", "cat" },
        .isolation = .jail,
        .jail_program = program,
        .jail_profiles = profiles,
    });
    defer sandbox.deinit();
    try sandbox.isolate();
    try std.testing.expect(sandbox.hasStrongIsolation());

    const cases = [_]struct { command: []const u8, ok: bool, out: []const u8 = "" }{
        .{ .command = "sh -c 'pwd'", .ok = true, .out = base },
        .{ .command = "sh -c 'echo x > work/f && cat work/f && rm work/f'", .ok = true, .out = "x" },
        .{ .command = "sh -c 'echo x > f'", .ok = false },
        .{ .command = "sh -c 'echo x > $HOME/.zig-ai-out'", .ok = false },
        .{ .command = "sh -c 'grep -vq lo: /proc/net/dev; test $(grep -c : /proc/net/dev) = 1 && echo alone'", .ok = true, .out = "alone" },
        .{ .command = "sh -c 'exit 3'", .ok = false },
    };
    for (cases) |c| {
        var got = try execute(a, &sandbox, .{ .command = c.command }, .{}, null);
        defer got.deinit();
        try std.testing.expectEqual(c.ok, got.success);
        if (c.ok) try std.testing.expectEqualStrings(c.out, std.mem.trim(u8, got.content, "\n"));
    }

    // The jail is gone after it was tried: an error, and the command didn't run.
    a.free(sandbox.jail[0]);
    @constCast(sandbox.jail)[0] = try a.dupeSentinel(u8, "/nosuch/zig-jail", 0);
    var got = try execute(a, &sandbox, .{ .command = "sh -c 'echo ran'" }, .{}, null);
    defer got.deinit();
    try std.testing.expect(!got.success);
    try std.testing.expectEqualStrings("", got.content);
}
