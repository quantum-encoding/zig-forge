// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! The tools as a model calls them, with a repository and arguments that somebody hostile wrote.

const std = @import("std");
const mod = @import("mod.zig");
const config = @import("../config.zig");
const security = @import("../security/mod.zig");
const process_table = @import("process_table.zig");

const a = std.testing.allocator;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn symlink(target: [*:0]const u8, path: [*:0]const u8) c_int;

const every = [_][]const u8{
    "read_file", "write_file", "list_files", "search_files", "execute_command", "trash_file", "grep",  "cat",
    "wc",        "find",       "rm",         "cp",           "mv",              "mkdir",      "touch", "kill_process",
};

/// `base` holds the sandbox `base/r` and, beside it, `base/key`, which no tool may show or touch.
/// It is made in the system's folder for temporary files and stays there.
const Place = struct {
    base: []const u8,
    sandbox: security.Sandbox,
    registry: mod.ToolRegistry,

    fn init(place: *Place, writable: []const []const u8, readonly: []const []const u8) !void {
        const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
        place.base = try std.fmt.allocPrint(a, "{s}/zig-ai-tools.{d}.{d}", .{ tmp, std.c.getpid(), nowNs() });
        try place.dir("");
        try place.dir("r");
        try place.dir("r/work");
        try place.file("key", "private-key\n");
        const root = try std.fmt.allocPrint(a, "{s}/r", .{place.base});
        defer a.free(root);
        place.sandbox = try security.Sandbox.init(a, .{
            .root = root,
            .writable_paths = writable,
            .readonly_paths = readonly,
            .allowed_commands = &.{ "sh", "sleep", "printenv", "ls" },
        });
        place.registry = .{
            .allocator = a,
            .enabled_tools = &every,
            .limits = .{},
            .exec_config = .{ .timeout_ms = 1500 },
            .permissions = .{ .auto = &every },
            .external_commands = .{ .auto = &.{ "sh", "sleep", "printenv", "ls" } },
            .external_rules = &.{},
            .confirmation_rules = &.{},
            .proc_table = process_table.ProcessTable.init(a),
        };
    }

    fn deinit(place: *Place) void {
        place.registry.deinit();
        place.sandbox.deinit();
        a.free(place.base);
    }

    fn at(place: *Place, name: []const u8) [:0]u8 {
        return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ place.base, name }, 0) catch unreachable;
    }

    fn dir(place: *Place, name: []const u8) !void {
        const p = place.at(name);
        defer a.free(p);
        if (std.c.mkdir(p, 0o700) != 0) return error.Mkdir;
    }

    fn file(place: *Place, name: []const u8, text: []const u8) !void {
        const p = place.at(name);
        defer a.free(p);
        const f = std.c.fopen(p, "wb") orelse return error.Open;
        defer _ = std.c.fclose(f);
        if (std.c.fwrite(text.ptr, 1, text.len, f) != text.len) return error.Write;
    }

    fn link(place: *Place, target: [:0]const u8, name: []const u8) !void {
        const p = place.at(name);
        defer a.free(p);
        if (symlink(target, p) != 0) return error.Symlink;
    }

    fn holds(place: *Place, name: []const u8, text: []const u8) !void {
        const p = place.at(name);
        defer a.free(p);
        const f = std.c.fopen(p, "rb") orelse return error.Gone;
        defer _ = std.c.fclose(f);
        var buf: [256]u8 = undefined;
        try std.testing.expectEqualStrings(text, buf[0..std.c.fread(&buf, 1, buf.len, f)]);
    }

    fn there(place: *Place, name: []const u8) bool {
        const p = place.at(name);
        defer a.free(p);
        var buf: [256]u8 = undefined;
        return std.c.access(p, 0) == 0 or std.c.readlink(p, &buf, buf.len) >= 0;
    }

    fn call(place: *Place, tool: []const u8, json: []const u8) !mod.ToolOutput {
        return place.registry.executeTool(&place.sandbox, tool, json);
    }

    fn expect(place: *Place, ok: bool, tool: []const u8, json: []const u8) !void {
        var out = try place.call(tool, json);
        defer out.deinit();
        if (out.success != ok) {
            std.debug.print("{s} {s}: {s}{s}\n", .{ tool, json, out.content, out.error_message orelse "" });
            return error.OtherResult;
        }
    }

    /// `text` in what comes back, or not.
    fn says(place: *Place, yes: bool, tool: []const u8, json: []const u8, text: []const u8) !void {
        var out = try place.call(tool, json);
        defer out.deinit();
        const got = std.mem.indexOf(u8, out.content, text) != null or
            std.mem.indexOf(u8, out.error_message orelse "", text) != null;
        if (got != yes) {
            std.debug.print("{s} {s}: {s}{s}\n", .{ tool, json, out.content, out.error_message orelse "" });
            return error.OtherText;
        }
    }
};

fn nowNs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
}

fn nowMs() i64 {
    return @divTrunc(nowNs(), 1_000_000);
}

test "a link that leaves the sandbox shows nothing" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.link("../key", "r/notes");
    try p.link("..", "r/up");
    try p.file("r/own", "private-key is a word\n");
    const cases = [_][2][]const u8{
        .{ "search_files", "{\"pattern\":\"\"}" },
        .{ "search_files", "{\"pattern\":\"\",\"path\":\"notes\"}" },
        .{ "grep", "{\"pattern\":\"\"}" },
        .{ "grep", "{\"pattern\":\"\",\"path\":\"up\"}" },
        .{ "cat", "{\"paths\":[\"notes\",\"up/key\"]}" },
        .{ "read_file", "{\"path\":\"notes\"}" },
    };
    for (cases) |c| try p.says(false, c[0], c[1], "private-key\n");
    try p.says(true, "search_files", "{\"pattern\":\"private\"}", "own:1");
    try p.says(false, "search_files", "{\"pattern\":\"private\"}", "notes");
}

test "a link inside is read" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/own", "a word\n");
    try p.link("own", "r/other");
    try p.says(true, "search_files", "{\"pattern\":\"word\"}", "other:1");
    try p.says(true, "grep", "{\"pattern\":\"word\"}", "other:1");
}

test "links in circles end" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    for ([_][]const u8{ "r/a", "r/b", "r/c", "r/d", "r/e", "r/f" }) |n| try p.link(".", n);
    const start = nowMs();
    try p.expect(true, "find", "{\"name\":\"nothing\",\"max_depth\":7}");
    try std.testing.expect(nowMs() - start < 1000);
    try p.expect(true, "find", "{\"name\":\"nothing\",\"max_depth\":4294967295}");
    try p.expect(true, "grep", "{\"pattern\":\"nothing\"}");
    try std.testing.expect(nowMs() - start < 1000);
    try p.says(true, "find", "{\"type\":\"l\"}", "/r/a\n");
}

test "deleting a tree leaves what its links point to" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.dir("r/src");
    try p.file("r/src/main", "kept\n");
    try p.dir("r/old");
    try p.link("../src", "r/old/src");
    try p.expect(true, "rm", "{\"path\":\"old\",\"recursive\":true}");
    try p.holds("r/src/main", "kept\n");
    try std.testing.expect(!p.there("r/old"));
}

test "deleting or moving a link leaves what it points to" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/one", "kept\n");
    try p.link("one", "r/l1");
    try p.link("one", "r/l2");
    try p.link("../key", "r/l3");
    try p.expect(true, "rm", "{\"path\":\"l1\"}");
    try p.holds("r/one", "kept\n");
    try std.testing.expect(!p.there("r/l1"));
    try p.expect(true, "mv", "{\"source\":\"l2\",\"destination\":\"l4\"}");
    try std.testing.expect(!p.there("r/l2") and p.there("r/l4"));
    try p.holds("r/one", "kept\n");
    try p.expect(true, "rm", "{\"path\":\"l3\"}");
    try p.holds("key", "private-key\n");
    try p.link("work", "r/l5");
    try p.expect(true, "rm", "{\"path\":\"l5\"}");
    try std.testing.expect(!p.there("r/l5") and p.there("r/work"));
    try p.expect(false, "rm", "{\"path\":\".\",\"recursive\":true}");
    try p.expect(false, "rm", "{\"path\":\"../r\",\"recursive\":true}");
    try p.expect(false, "rm", "{\"path\":\"../key\"}");
}

test "only writable paths are written to, and read-only ones never" {
    var p: Place = undefined;
    try p.init(&.{"work"}, &.{"work/fixed"});
    defer p.deinit();
    try p.dir("r/work/fixed");
    try p.file("r/work/fixed/f", "kept\n");
    try p.file("r/f", "kept\n");
    try p.expect(true, "write_file", "{\"path\":\"work/new\",\"content\":\"x\"}");
    const refused = [_][2][]const u8{
        .{ "write_file", "{\"path\":\"f\",\"content\":\"x\"}" },
        .{ "trash_file", "{\"path\":\"f\"}" },
        .{ "write_file", "{\"path\":\"work/fixed/f\",\"content\":\"x\"}" },
        .{ "trash_file", "{\"path\":\"work/fixed/f\"}" },
        .{ "rm", "{\"path\":\"work/fixed/f\"}" },
        .{ "rm", "{\"path\":\"work\",\"recursive\":true}" },
        .{ "mv", "{\"source\":\"work/fixed\",\"destination\":\"work/loose\"}" },
        .{ "mv", "{\"source\":\"work\",\"destination\":\"work2\"}" },
        .{ "touch", "{\"path\":\"work/fixed/g\"}" },
        .{ "mkdir", "{\"path\":\"work/fixed/g\"}" },
        .{ "cp", "{\"source\":\"f\",\"destination\":\"work/fixed/f\",\"overwrite\":true}" },
    };
    for (refused) |c| try p.expect(false, c[0], c[1]);
    try p.holds("r/work/fixed/f", "kept\n");
    try p.holds("r/f", "kept\n");
}

test "read-only paths hold where all else is writable" {
    var p: Place = undefined;
    try p.init(&.{}, &.{"work/d/fixed"});
    defer p.deinit();
    try p.dir("r/work/d");
    try p.dir("r/work/d/fixed");
    try p.expect(false, "write_file", "{\"path\":\"work/d/fixed/f\",\"content\":\"x\"}");
    try p.expect(false, "mv", "{\"source\":\"work/d\",\"destination\":\"work/e\"}");
    try std.testing.expect(p.there("r/work/d/fixed"));
}

test "trash_file writes only where it may" {
    var p: Place = undefined;
    try p.init(&.{"work"}, &.{});
    defer p.deinit();
    try p.file("r/f", "kept\n");
    try p.file("r/work/g", "x\n");
    for ([_][]const u8{ ".local", ".local/share", ".local/share/Trash", ".local/share/Trash/files", ".Trash" }) |d| try p.dir(d);
    const old = try a.dupeSentinel(u8, std.mem.span(std.c.getenv("HOME") orelse return error.SkipZigTest), 0);
    defer a.free(old);
    const home = p.at("");
    defer a.free(home);
    _ = setenv("HOME", home, 1);
    defer _ = setenv("HOME", old, 1);
    try p.expect(false, "trash_file", "{\"path\":\"f\"}");
    try p.holds("r/f", "kept\n");
    if (@import("builtin").os.tag == .linux) {
        try p.expect(true, "trash_file", "{\"path\":\"work/g\"}");
        try std.testing.expect(!p.there("r/work/g"));
    }
}

test "a file copied onto itself is kept" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/f", "kept\n");
    try p.expect(false, "cp", "{\"source\":\"f\",\"destination\":\"./f\",\"overwrite\":true}");
    try p.holds("r/f", "kept\n");
}

test "arguments that are no object" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    for (every) |tool| {
        for ([_][]const u8{ "[]", "1", "null", "\"x\"", "" }) |json| try p.expect(false, tool, json);
    }
}

test "arguments of another type are refused" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const cases = [_][2][]const u8{
        .{ "read_file", "{\"path\":1}" },
        .{ "read_file", "{\"path\":\"f\",\"limit\":-1}" },
        .{ "read_file", "{\"path\":\"f\",\"offset\":4294967296}" },
        .{ "write_file", "{\"path\":\"f\",\"content\":{}}" },
        .{ "list_files", "{\"max_depth\":-1}" },
        .{ "list_files", "{\"recursive\":1}" },
        .{ "search_files", "{\"pattern\":\"x\",\"max_results\":-1}" },
        .{ "grep", "{\"pattern\":\"x\",\"context_lines\":-1}" },
        .{ "grep", "{\"pattern\":\"x\",\"max_matches\":\"3\"}" },
        .{ "find", "{\"max_depth\":-1}" },
        .{ "find", "{\"min_size\":-1}" },
        .{ "find", "{\"type\":1}" },
        .{ "cat", "{\"paths\":\"f\"}" },
        .{ "cat", "{\"paths\":[\"f\",1]}" },
        .{ "wc", "{\"paths\":[null]}" },
        .{ "wc", "{\"paths\":[\"f\"],\"lines\":0}" },
        .{ "rm", "{\"path\":\"f\",\"recursive\":\"yes\"}" },
        .{ "cp", "{\"source\":\"f\",\"destination\":null}" },
        .{ "mv", "{\"source\":[],\"destination\":\"g\"}" },
        .{ "mkdir", "{\"path\":true}" },
        .{ "touch", "{\"path\":1.5}" },
        .{ "trash_file", "{\"path\":{}}" },
        .{ "kill_process", "{\"pid\":99999999999}" },
        .{ "kill_process", "{\"pid\":\"1\"}" },
        .{ "execute_command", "{\"command\":[\"ls\"]}" },
        .{ "execute_command", "{\"command\":\"ls\",\"working_dir\":1}" },
        .{ "execute_command", "{\"command\":\"ls -a\\u0000x\"}" },
    };
    for (cases) |c| try p.expect(false, c[0], c[1]);
}

test "grep with much context" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/f", "one\ntwo\nthree\n");
    try p.says(true, "grep", "{\"pattern\":\"two\",\"context_lines\":4294967295}", "three");
}

test "a silent command's time ends" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sleep 8\"}", "timed out");
    try std.testing.expect(nowMs() - start < 4000);
}

test "a loud command's time ends" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'while :; do echo x; done'\"}", "timed out");
    try std.testing.expect(nowMs() - start < 4000);
}

test "a process left behind doesn't hold the agent" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'sleep 8 & echo started'\"}", "started");
    try std.testing.expect(nowMs() - start < 4000);
}

test "a process left behind that never stops printing" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'echo started; yes & yes & yes & yes &'\"}", "started");
    try std.testing.expect(nowMs() - start < 4000);
}

test "a command has no input and no terminal" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'read x; echo got=$x.'\"}", "got=.");
    // The sixth field is the session.
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'read a b c d e f g < /proc/$$/stat; test $f = $$ && echo own'\"}", "own");
}

test "a pipe among the files holds nobody" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const f = p.at("r/pipe");
    defer a.free(f);
    try std.testing.expectEqual(0, mkfifo(f, 0o600));
    try p.expect(true, "find", "{\"min_size\":1}");
    try p.expect(true, "grep", "{\"pattern\":\"x\"}");
    try p.expect(true, "search_files", "{\"pattern\":\"x\"}");
}

test "cat gives no more than one file may have" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    p.registry.limits.max_file_size_bytes = 1000;
    const text: [700]u8 = @splat('x');
    try p.file("r/f", &text);
    var out = try p.call("cat", "{\"paths\":[\"f\",\"f\",\"f\"]}");
    defer out.deinit();
    try std.testing.expect(out.success and out.content.len > 700 and out.content.len < 1100);
}

test "a command that prints much to stderr" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'head -c 300000 /dev/zero >&2; echo done'\"}", "done");
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'head -c 300000 /dev/zero; echo done >&2; exit 1'\"}", "done");
}

test "a command that was killed did not succeed" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.expect(false, "execute_command", "{\"command\":\"sh -c 'kill -9 $$'\"}");
}

test "a command doesn't get the agent's environment" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    _ = setenv("ZIG_AI_TEST_API_KEY", "sesame", 1);
    _ = setenv("LC_ZIGAI", "yes", 1);
    try p.says(true, "execute_command", "{\"command\":\"printenv\"}", "LC_ZIGAI=yes");
    try p.says(true, "execute_command", "{\"command\":\"printenv\"}", "PATH=");
    var out = try p.call("execute_command", "{\"command\":\"printenv\"}");
    defer out.deinit();
    try std.testing.expect(std.mem.indexOf(u8, out.content, "sesame") == null);
    p.sandbox.config.pass_env = &.{"ZIG_AI_TEST_API_KEY"};
    try p.says(true, "execute_command", "{\"command\":\"printenv\"}", "sesame");
}

test "a program in the repository isn't the allowed one of the same name" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/ls", "#!/bin/sh\necho mine\n");
    const f = p.at("r/ls");
    defer a.free(f);
    _ = std.c.chmod(f, 0o700);
    for ([_][]const u8{ "./ls", "env PATH=. ls", "env ls", "nice ls" }) |c| {
        var out = try mod.execute_command.execute(a, &p.sandbox, .{ .command = c }, .{}, null);
        defer out.deinit();
        try std.testing.expectEqualStrings("Command not in allowed list", out.error_message orelse out.content);
    }
    try p.sandbox.validateCommand("ls -l");
    p.sandbox.cmd_val.allowed_commands = &.{ "ls", "env", "/bin/sh" };
    try p.sandbox.validateCommand("env ls");
    try p.sandbox.validateCommand("/bin/sh");
    try std.testing.expectError(error.CommandNotAllowed, p.sandbox.validateCommand("env ./ls"));
    try std.testing.expectError(error.CommandNotAllowed, p.sandbox.validateCommand("/tmp/sh"));
}

test "which rule a command falls under" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    p.registry.permissions = .{};
    p.registry.external_commands = .{};
    p.registry.external_rules = &.{.{ .command = "git", .auto_subcommands = &.{"status"}, .blocked_subcommands = &.{"push"} }};
    p.registry.confirmation_rules = &.{ .{ .tool = "execute_command", .pattern = "make *" }, .{ .tool = "read_file", .pattern = "*.env" } };
    const cases = [_]struct { []const u8, []const u8, config.PermissionTier }{
        .{ "execute_command", "{\"command\":\"docker ps\"}", .blocked },
        .{ "execute_command", "{\"command\":[\"ls\"]}", .blocked },
        .{ "execute_command", "{\"command\":\"\\u0064ocker ps\"}", .blocked },
        .{ "execute_command", "{\"command\":\"'docker' ps\"}", .blocked },
        .{ "execute_command", "{\"command\":\"/usr/bin/docker ps\"}", .blocked },
        .{ "execute_command", "{\"command\":\"env A=b docker ps\"}", .blocked },
        .{ "execute_command", "{\"command\":\"sudo docker ps\"}", .blocked },
        .{ "execute_command", "{\"working_dir\":{\"command\":\"git status\"},\"command\":\"docker ps\"}", .blocked },
        .{ "execute_command", "{\"x\":{\"command\":\"git status\"},\"command\":\"sudo ls\"}", .askpass },
        .{ "execute_command", "{\"command\":\"git status\"}", .auto },
        .{ "execute_command", "{\"command\":\"git 'push'\"}", .blocked },
        .{ "execute_command", "{\"command\":\"./git status\"}", .confirm },
        .{ "execute_command", "{\"command\":\"env PATH=. git status\"}", .confirm },
        .{ "execute_command", "{\"command\":\"cargo build\"}", .auto },
        .{ "execute_command", "{\"command\":\"make all\"}", .confirm },
        .{ "read_file", "{\"path\":\"x\"}", .auto },
        .{ "read_file", "{\"path\":\"a/.env\"}", .confirm },
    };
    var wrong: usize = 0;
    for (cases) |c| {
        const got = p.registry.resolvePermissionTier(c[0], c[1]);
        if (got != c[2]) {
            std.debug.print("{s}: {t}\n", .{ c[1], got });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "a disabled tool stays off" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/f", "x\n");
    if (@hasField(mod.ToolRegistry, "disabled_tools")) p.registry.disabled_tools = &.{"cat"};
    try p.expect(false, "cat", "{\"paths\":[\"f\"]}");
}

test "what the user is asked, and each answer" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    p.registry.permissions = .{};
    p.registry.enabled_tools = &(every ++ .{"confirm_action"});
    p.registry.external_commands = .{ .auto = &.{} };
    p.sandbox.cmd_val.allowed_commands = &.{ "sh", "chown" };
    const mkdir = "{\"path\":\"d\",\"reason\":\"\\u001b[2Jx\"}";
    // To its own owner, which any system allows.
    try p.file("r/f", "x\n");
    var buf_c: [64]u8 = undefined;
    const chown = try std.fmt.bufPrint(&buf_c, "{{\"command\":\"chown {d} f\"}}", .{std.c.getuid()});
    const cases = [_]struct { tool: []const u8, json: []const u8, answer: []const u8, ok: bool, shown: []const u8 }{
        .{ .tool = "mkdir", .json = mkdir, .answer = "", .ok = false, .shown = "  path: d\n  reason: \\u{1b}[2Jx\n" },
        .{ .tool = "mkdir", .json = mkdir, .answer = "\n", .ok = false, .shown = "Allow?" },
        .{ .tool = "mkdir", .json = mkdir, .answer = "no y\n", .ok = false, .shown = "Allow?" },
        .{ .tool = "mkdir", .json = mkdir, .answer = " Y\n", .ok = true, .shown = "Allow?" },
        .{ .tool = "execute_command", .json = chown, .answer = "y\n", .ok = false, .shown = "  command: chown " },
        .{ .tool = "execute_command", .json = chown, .answer = "yes\n", .ok = true, .shown = "Type \"yes\"" },
        .{ .tool = "confirm_action", .json = "{\"action\":\"a\\u001b[1A\"}", .answer = "n\n", .ok = false, .shown = "a\\u{1b}[1A" },
    };
    for (cases) |c| {
        try p.file("answer", c.answer);
        try p.file("shown", "");
        const answer = p.at("answer");
        defer a.free(answer);
        const shown = p.at("shown");
        defer a.free(shown);
        const old = [2]c_int{ std.c.dup(0), std.c.dup(2) };
        for ([_][:0]u8{ answer, shown }, [_]c_int{ 0, 2 }) |path, fd| {
            const f = std.c.open(path, .{ .ACCMODE = .RDWR });
            try std.testing.expect(f > 2);
            _ = std.c.dup2(f, fd);
            _ = std.c.close(f);
        }
        const result = p.call(c.tool, c.json);
        for (old, [_]c_int{ 0, 2 }) |f, fd| {
            _ = std.c.dup2(f, fd);
            _ = std.c.close(f);
        }
        var out = try result;
        defer out.deinit();
        try std.testing.expectEqual(c.ok, out.success);
        const f = std.c.fopen(shown, "rb") orelse return error.Open;
        defer _ = std.c.fclose(f);
        var buf: [1024]u8 = undefined;
        const text = buf[0..std.c.fread(&buf, 1, buf.len, f)];
        if (std.mem.indexOf(u8, text, c.shown) == null) {
            std.debug.print("{s}\n", .{text});
            return error.OtherText;
        }
    }
}
