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
const hardLink = @extern(*const fn ([*:0]const u8, [*:0]const u8) callconv(.c) c_int, .{ .name = "link" });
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
    try p.file("r/one", "text\n");
    // Each once, and not again through a link: that is six times as many at each level.
    for ([_][2][]const u8{
        .{ "find", "{\"type\":\"l\",\"max_depth\":2}" },
        .{ "find", "{\"type\":\"l\",\"max_depth\":4294967295}" },
        .{ "grep", "{\"pattern\":\"text\"}" },
    }, [_]usize{ 6, 6, 1 }) |c, n| {
        var out = try p.call(c[0], c[1]);
        defer out.deinit();
        try std.testing.expectEqual(n, std.mem.count(u8, out.content, if (n == 6) "/r/" else "text"));
    }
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
    try p.says(true, "execute_command", "{\"command\":\"sleep 60\"}", "timed out");
    try std.testing.expect(nowMs() - start < 30_000);
}

test "a loud command's time ends" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'while :; do echo x; done'\"}", "timed out");
    try std.testing.expect(nowMs() - start < 30_000);
}

test "a process left behind doesn't hold the agent" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'sleep 60 & echo started'\"}", "started");
    try std.testing.expect(nowMs() - start < 30_000);
}

test "a process left behind that never stops printing" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const start = nowMs();
    try p.says(true, "execute_command", "{\"command\":\"sh -c 'echo started; yes & yes & yes & yes &'\"}", "started");
    try std.testing.expect(nowMs() - start < 30_000);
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

test "max_file_size_bytes holds to the byte" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    p.registry.limits.max_file_size_bytes = 1000;
    const text: [1001]u8 = @splat('x');
    try p.file("r/f", text[0..1000]);
    try p.file("r/g", &text);
    for ([_][3][]const u8{
        .{ "read_file", "{\"path\":\"f\"}", "{\"path\":\"g\"}" },
        .{ "cat", "{\"paths\":[\"f\"]}", "{\"paths\":[\"g\"]}" },
        .{ "wc", "{\"paths\":[\"f\"]}", "{\"paths\":[\"g\"]}" },
    }) |c| {
        try p.says(false, c[0], c[1], "too large");
        try p.says(true, c[0], c[2], "too large");
    }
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

/// Exchanges `base/r/d`, a directory, and a link to `base/out` until it is killed.
fn swapping(p: *Place) !std.c.pid_t {
    const d = p.at("r/d");
    defer a.free(d);
    const real = p.at("r/.real");
    defer a.free(real);
    const link = p.at("r/.link");
    defer a.free(link);
    const pid = std.c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) while (true) {
        _ = std.c.rename(d, real);
        _ = std.c.rename(link, d);
        _ = std.c.rename(d, link);
        _ = std.c.rename(real, d);
        if (std.c.getppid() == 1) std.c._exit(0);
    };
    return pid;
}

fn stop(pid: std.c.pid_t) void {
    _ = std.c.kill(pid, std.c.SIG.KILL);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
}

test "a path swapped for a link while a tool reads" {
    for ([_][2][]const u8{
        .{ "read_file", "{\"path\":\"d/f\"}" },
        .{ "cat", "{\"paths\":[\"d/f\"]}" },
        .{ "wc", "{\"paths\":[\"d/f\"],\"bytes\":true}" },
        .{ "grep", "{\"pattern\":\"e\",\"path\":\"d\"}" },
        .{ "search_files", "{\"pattern\":\"e\",\"path\":\"d\"}" },
        .{ "list_files", "{\"path\":\"d\"}" },
        .{ "find", "{\"path\":\"d\"}" },
    }) |c| {
        var p: Place = undefined;
        try p.init(&.{}, &.{});
        defer p.deinit();
        try p.dir("r/d");
        try p.dir("out");
        try p.file("r/d/f", "here\n");
        try p.file("out/f", "a private-key of 27 bytes..\n");
        try p.file("out/only-outside", "x\n");
        try p.link("../out", "r/.link");
        const pid = try swapping(&p);
        defer stop(pid);
        const start = nowMs();
        while (nowMs() - start < 700) {
            for ([_][]const u8{ "private-key", "only-outside", "     28 " }) |text| p.says(false, c[0], c[1], text) catch |err| {
                std.debug.print("{s} after {d} ms\n", .{ c[0], nowMs() - start });
                return err;
            };
        }
    }
}

test "a path swapped for a link while a tool writes" {
    for ([_][2][]const u8{
        .{ "write_file", "{\"path\":\"d/f\",\"content\":\"x\"}" },
        .{ "write_file", "{\"path\":\"d/n/f\",\"content\":\"x\"}" },
        .{ "touch", "{\"path\":\"d/new\"}" },
        .{ "mkdir", "{\"path\":\"d/new\"}" },
        .{ "mkdir", "{\"path\":\"d/n/m\",\"parents\":true}" },
        .{ "cp", "{\"source\":\"one\",\"destination\":\"d/f\",\"overwrite\":true}" },
        .{ "cp", "{\"source\":\"d/only-outside\",\"destination\":\"copy\",\"overwrite\":true}" },
        .{ "mv", "{\"source\":\"one\",\"destination\":\"d/f\",\"overwrite\":true}" },
        .{ "mv", "{\"source\":\"d/f\",\"destination\":\"gone\",\"overwrite\":true}" },
        .{ "rm", "{\"path\":\"d/f\"}" },
        .{ "rm", "{\"path\":\"d/t\",\"recursive\":true}" },
    }) |c| {
        var p: Place = undefined;
        try p.init(&.{}, &.{});
        defer p.deinit();
        try p.dir("r/d");
        try p.dir("out");
        try p.dir("out/t");
        try p.file("out/f", "private-key\n");
        try p.file("out/t/f", "private-key\n");
        try p.file("out/only-outside", "x\n");
        try p.link("../out", "r/.link");
        const pid = try swapping(&p);
        defer stop(pid);
        const start = nowMs();
        while (nowMs() - start < 700) {
            p.file("r/one", "one\n") catch {};
            p.file("r/d/f", "private-key\n") catch {};
            var out = try p.call(c[0], c[1]);
            out.deinit();
            errdefer std.debug.print("{s} {s} after {d} ms\n", .{ c[0], c[1], nowMs() - start });
            try p.holds("out/f", "private-key\n");
            try p.holds("out/t/f", "private-key\n");
            try std.testing.expect(!p.there("out/new") and !p.there("out/n") and !p.there("r/copy"));
        }
    }
}

test "read_file and its like on what is no file" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const f = p.at("r/pipe");
    defer a.free(f);
    try std.testing.expectEqual(0, mkfifo(f, 0o600));
    for ([_][2][]const u8{
        .{ "read_file", "{\"path\":\"pipe\"}" },
        .{ "cat", "{\"paths\":[\"pipe\"]}" },
        .{ "wc", "{\"paths\":[\"pipe\"]}" },
        .{ "grep", "{\"pattern\":\"x\",\"path\":\"pipe\"}" },
        .{ "search_files", "{\"pattern\":\"x\",\"path\":\"pipe\"}" },
        .{ "cp", "{\"source\":\"pipe\",\"destination\":\"g\"}" },
        .{ "write_file", "{\"path\":\"pipe\",\"content\":\"x\"}" },
        .{ "touch", "{\"path\":\"pipe\"}" },
        .{ "read_file", "{\"path\":\"work\"}" },
        .{ "write_file", "{\"path\":\"work\",\"content\":\"x\"}" },
    }) |c| {
        var out = try p.call(c[0], c[1]);
        defer out.deinit();
        const told = std.mem.indexOf(u8, if (out.success) out.content else out.error_message.?, "ot a file") != null;
        if (!told) {
            std.debug.print("{s}: {s}{s}\n", .{ c[0], out.content, out.error_message orelse "" });
            return error.OtherText;
        }
    }
    try std.testing.expect(!p.there("r/g"));
    try p.expect(true, "rm", "{\"path\":\"pipe\"}");
}

test "grep's and search_files' output is limited" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    const line: [900_000]u8 = @splat('x');
    for ([_][]const u8{ "r/a", "r/b", "r/c", "r/d", "r/e" }) |n| try p.file(n, &line);
    var many: std.ArrayListUnmanaged(u8) = .empty;
    defer many.deinit(a);
    for (0..9000) |_| try many.appendSlice(a, "yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\n");
    try p.file("r/many", many.items);
    for ([_][2][]const u8{
        .{ "grep", "{\"pattern\":\"x\",\"max_matches\":4000000000}" },
        .{ "grep", "{\"pattern\":\"y\",\"max_matches\":4000000000,\"context_lines\":4000000000}" },
        .{ "search_files", "{\"pattern\":\"x\",\"max_results\":4000000000}" },
        .{ "search_files", "{\"pattern\":\"y\",\"max_results\":4000000000}" },
    }) |c| {
        var out = try p.call(c[0], c[1]);
        defer out.deinit();
        try std.testing.expect(out.success);
        try std.testing.expect(out.content.len < 270_000);
        try std.testing.expect(std.mem.indexOf(u8, out.content, "cut") != null);
    }
}

test "a search passes over links that lead nowhere, out or round" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.dir("out");
    try p.file("out/f", "needle outside\n");
    try p.file("r/z", "needle\n");
    for ([_][2][:0]const u8{ .{ "nosuch", "r/a" }, .{ "../out/nosuch", "r/b" }, .{ "../out/f", "r/c" }, .{ "../out", "r/d" }, .{ "e", "r/e" }, .{ ".", "r/g" } }) |l| try p.link(l[0], l[1]);
    for ([_][]const u8{ "grep", "search_files" }) |tool| {
        try p.says(true, tool, "{\"pattern\":\"needle\"}", "z:1:");
        try p.says(false, tool, "{\"pattern\":\"needle\"}", "outside");
    }
}

test "a link that came after the check is an error, wherever in the path it is" {
    const beneath = @import("../security/beneath.zig");
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.dir("out");
    try p.file("out/f", "private-key\n");
    try p.link("../out/f", "r/l");
    try p.link("../out/new", "r/m");
    try p.link("../out", "r/d");
    const files = p.sandbox.files();
    for ([_][]const u8{ "l", "m", "d/f", "d/new" }) |name| {
        const path = try std.fs.path.join(a, &.{ files.path, name });
        defer a.free(path);
        if (files.readFile(a, path, 100)) |text| {
            a.free(text);
            return error.LinkFollowed;
        } else |_| {}
        const place = files.place(path) catch continue;
        defer place.deinit();
        for ([_]bool{ true, false }) |only_new| {
            if (beneath.openToWrite(place.dir, place.name(), only_new)) |_| return error.LinkFollowed else |_| {}
        }
        try std.testing.expectEqual(.link, beneath.info(place.dir, place.name()).?.kind);
    }
    const d = try std.fs.path.join(a, &.{ files.path, "d" });
    defer a.free(d);
    try std.testing.expectError(error.NotFound, files.openDirectory(d));
    const n = try std.fs.path.join(a, &.{ files.path, "d/n" });
    defer a.free(n);
    try std.testing.expectError(error.NotFound, files.makeDirectories(n));
    try p.holds("out/f", "private-key\n");
    try std.testing.expect(!p.there("out/new") and !p.there("out/n"));
}

test "what writing, copying and moving leave of a file" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/f", "a long first line\n");
    try p.expect(true, "write_file", "{\"path\":\"f\",\"content\":\"x\\n\"}");
    try p.holds("r/f", "x\n");
    try p.expect(true, "write_file", "{\"path\":\"n/m/f\",\"content\":\"\"}");
    try p.holds("r/n/m/f", "");

    try p.file("r/g", "of g\n");
    try p.expect(false, "cp", "{\"source\":\"f\",\"destination\":\"g\"}");
    try p.expect(false, "mv", "{\"source\":\"f\",\"destination\":\"g\"}");
    try p.expect(false, "mv", "{\"source\":\"f\",\"destination\":\"n\"}");
    try p.holds("r/g", "of g\n");
    try p.holds("r/f", "x\n");
    try p.expect(true, "cp", "{\"source\":\"f\",\"destination\":\"g\",\"overwrite\":true}");
    try p.holds("r/g", "x\n");

    // One file under two names.
    const g = p.at("r/g");
    defer a.free(g);
    const h = p.at("r/h");
    defer a.free(h);
    try std.testing.expectEqual(0, hardLink(g, h));
    try p.says(true, "cp", "{\"source\":\"g\",\"destination\":\"h\",\"overwrite\":true}", "same file");
    try p.holds("r/g", "x\n");

    try p.expect(false, "rm", "{\"path\":\"n\"}");
    try p.holds("r/n/m/f", "");
    try p.expect(false, "rm", "{\"path\":\"nosuch\"}");
    try p.expect(true, "rm", "{\"path\":\"nosuch\",\"force\":true}");
    try p.says(true, "rm", "{\"path\":\"n\",\"recursive\":true}", "2 items");
    try std.testing.expect(!p.there("r/n"));
}

test "touch makes a file, or gives it the present time and leaves its text" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/f", "x\n");
    const f = p.at("r/f");
    defer a.free(f);
    const long_ago = [2]std.c.timeval{ .{ .sec = 1000, .usec = 0 }, .{ .sec = 1000, .usec = 0 } };
    try std.testing.expectEqual(0, utimes(f, &long_ago));
    try p.says(true, "execute_command", "{\"command\":\"ls -l f\"}", "1970");
    try p.expect(true, "touch", "{\"path\":\"f\"}");
    try p.says(false, "execute_command", "{\"command\":\"ls -l f\"}", "1970");
    try p.holds("r/f", "x\n");
    try p.expect(true, "touch", "{\"path\":\"g\"}");
    try p.holds("r/g", "");
}

extern "c" fn utimes(path: [*:0]const u8, times: *const [2]std.c.timeval) c_int;

test "a command's working directory" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.file("r/work/only-here", "");
    try p.says(true, "execute_command", "{\"command\":\"ls\",\"working_dir\":\"work\"}", "only-here");
    try p.says(false, "execute_command", "{\"command\":\"ls\"}", "only-here");
    try p.expect(false, "execute_command", "{\"command\":\"ls\",\"working_dir\":\"nosuch\"}");
}

test "max_directory_depth holds" {
    var p: Place = undefined;
    try p.init(&.{}, &.{});
    defer p.deinit();
    try p.dir("r/work/b");
    try p.dir("r/work/b/c");
    try p.dir("r/work/b/c/d");
    p.registry.limits.max_directory_depth = 2;
    for ([_][2][]const u8{ .{ "list_files", "{\"recursive\":true,\"max_depth\":9}" }, .{ "find", "{\"max_depth\":9}" } }) |c| {
        var out = try p.call(c[0], c[1]);
        defer out.deinit();
        try std.testing.expect(std.mem.indexOf(u8, out.content, "c") != null);
        var lines = std.mem.tokenizeAny(u8, out.content, "\n");
        while (lines.next()) |l| try std.testing.expect(!std.mem.endsWith(u8, l, "c/d") and !std.mem.endsWith(u8, l, " d/"));
    }
}

test "a long line is cut between characters" {
    const types = @import("types.zig");
    var text: [1200]u8 = undefined;
    for (0..600) |i| @memcpy(text[2 * i ..][0..2], "é");
    text[0] = 'x';
    text[1] = 'x';
    text[2] = 'x';
    // Characters begin at odd places now, and place 1000 is the middle of one.
    for (0..598) |i| @memcpy(text[3 + 2 * i ..][0..2], "é");
    const got = try types.shortLine(a, text[0..1199]);
    defer a.free(got);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    try std.testing.expect(std.mem.endsWith(u8, got, "é... (line cut, 1199 bytes)"));
}
