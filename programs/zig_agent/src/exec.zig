//! `run_command` (spec 11 §1.11): an argv or a pipeline of argvs, never a
//! string and never a shell. Every stage is allowlisted, resolved on PATH and
//! screened by the guard; every stage runs in its own process group; output
//! is read with poll and a deadline, and a timeout kills the whole pipeline.

const std = @import("std");
const json = @import("json.zig");
const tools = @import("tools.zig");
const os = @import("agent_os");
const ws = @import("workspace.zig");
const guard = @import("guard.zig");
const permissions = @import("permissions.zig");
const builtins = @import("builtins.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const allowlist = [_][]const u8{ "ls", "cat", "head", "tail", "wc", "file", "stat", "du", "df", "echo", "pwd", "uname", "grep", "rg", "find", "fd", "mkdir", "cp", "mv", "trash", "touch", "chmod", "sed", "awk", "diff", "patch", "sort", "uniq", "tr", "cut", "paste", "tee", "curl", "jq", "git", "zigit", "make", "zmake", "zig", "cmake", "cargo", "rustc", "go", "swift", "xcodebuild", "xcrun", "npm", "npx", "yarn", "pnpm", "python3", "python", "node", "brew" };

const schema_text =
    \\{"type":"object","properties":{"argv":{"type":"array","items":{"type":"string"},"minItems":1,"description":"the program and each argument as separate items, e.g. [\"git\", \"log\", \"--oneline\", \"-5\"]"},"pipeline":{"type":"array","items":{"type":"array","items":{"type":"string"},"minItems":1},"minItems":2,"description":"two or more argv arrays joined by pipes: [[\"git\", \"status\", \"--short\"], [\"head\", \"-20\"]]"},"stderr":{"type":"string","enum":["merge","discard"],"description":"What to do with stderr: merge it into the output (default) or discard it"},"max_output_chars":{"type":"integer","minimum":0,"description":"Cap on the characters returned to you (default 30000); longer output keeps its start and its end. 0 removes the cap — pair it with output_file for very long output."},"output_file":{"type":"string","description":"Also write the FULL, uncapped output to this file (a path under the working directory), so a capped reply can be followed by read_file"},"timeout":{"type":"integer","minimum":1,"maximum":600,"description":"Seconds to wait before the command is stopped (default 60, at most 600)"}},"additionalProperties":false}
;

const description = "Run one program, or a pipeline of programs, in the working directory and return its exit status and output. Give the program and each argument as separate items: {\"argv\": [\"git\", \"log\", \"--oneline\", \"-5\"]}. For a pipe: {\"pipeline\": [[\"git\", \"status\", \"--short\"], [\"head\", \"-20\"]]}. No shell runs: globs, $VAR, ~, redirection, && and ; are not available, so make one call per step. Every program must be on the allowlist (ls, cat, grep, rg, find, git, sed, awk, diff, curl, jq, make, zig, cargo, npm, python3, node, …), or be a program in the working directory given by its relative path, such as zig-out/bin/app.";

const vt: tools.VTable = .{ .vet = vet, .describe = describe, .execute = execute };

pub fn tool(ar: Allocator, ctx: *builtins.Context) !tools.Tool {
    return .{
        .name = "run_command",
        .description = description,
        .schema = try json.parse(ar, schema_text),
        .class = .confirm,
        .ctx = ctx,
        .vtable = &vt,
    };
}

fn ctxOf(t: *const tools.Tool) *builtins.Context {
    return @ptrCast(@alignCast(t.ctx.?));
}

pub fn stagesOf(ar: Allocator, input: Value) ![]const []const []const u8 {
    var out: std.ArrayList([]const []const u8) = .empty;
    if (json.getArr(input, "argv")) |argv| {
        try out.append(ar, try strs(ar, argv));
    } else if (json.getArr(input, "pipeline")) |p| {
        for (p) |st| if (st == .array) try out.append(ar, try strs(ar, st.array.items));
    }
    return out.toOwnedSlice(ar);
}

fn strs(ar: Allocator, vs: []const Value) ![]const []const u8 {
    const out = try ar.alloc([]const u8, vs.len);
    for (vs, 0..) |v, i| out[i] = if (v == .string) v.string else "";
    return out;
}

fn base(w: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, w, '/')) |i| w[i + 1 ..] else w;
}

fn allowed(c: *builtins.Context, name: []const u8) bool {
    const b = base(name);
    for (allowlist) |x| if (std.mem.eql(u8, x, b)) return true;
    for (c.w.extra_allow) |x| {
        if (x.len > 0 and x[0] == '/') {
            if (std.mem.eql(u8, x, name)) return true;
        } else if (std.mem.eql(u8, x, b)) return true;
    }
    return false;
}

/// Find `name` on PATH (absolute entries only): the first regular file with
/// an x bit.
/// git and make are found under Zigix's names for them where they have no other.
fn findOnPath(ar: Allocator, c: *builtins.Context, name: []const u8) !?[]const u8 {
    if (try findFile(ar, c, name)) |p| return p;
    for (guard.zigix_names) |n| if (std.mem.eql(u8, name, n[0])) return findFile(ar, c, n[1]);
    return null;
}

fn findFile(ar: Allocator, c: *builtins.Context, name: []const u8) !?[]const u8 {
    const path = c.w.envGet("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const full = try std.fmt.allocPrint(ar, "{s}/{s}", .{ dir, name });
        const st = os.fstatat(os.AT_FDCWD, try ar.dupeSentinel(u8, full, 0), true) catch continue;
        if (st.kind == .file and (st.mode & 0o111) != 0) return full;
    }
    return null;
}

/// The file that a relative path such as `zig-out/bin/app` names: a program in the working directory,
/// like one that the model has just built. `guard.autoSafe` never takes such a path for a known program.
fn ownProgram(ar: Allocator, c: *builtins.Context, argv0: []const u8) !?[]const u8 {
    if (argv0[0] == '/' or std.mem.indexOfScalar(u8, argv0, '/') == null) return null;
    const real = switch (try ws.resolveRead(ar, &c.w, argv0)) {
        .ok => |r| r,
        .err => return null,
    };
    const st = os.fstatat(os.AT_FDCWD, try ar.dupeSentinel(u8, real, 0), false) catch return null;
    return if (st.kind == .file and (st.mode & 0o111) != 0) real else null;
}

/// The file a stage's argv[0] runs as, or a refusal.
fn resolveBinary(ar: Allocator, c: *builtins.Context, argv0: []const u8) !union(enum) { ok: []const u8, err: []const u8 } {
    const b = base(argv0);
    if (std.mem.indexOfScalar(u8, argv0, '/') == null) {
        const p = try findOnPath(ar, c, argv0) orelse return .{ .err = try std.fmt.allocPrint(ar, "run_command: executable not found on PATH: {s}", .{argv0}) };
        return .{ .ok = p };
    }
    if (try ownProgram(ar, c, argv0)) |p| return .{ .ok = p };
    if (argv0[0] != '/') return .{ .err = try std.fmt.allocPrint(ar, "run_command: {s}: a relative path names a file in the working directory, not an installed program — run `{s}` by name and it is found on PATH", .{ argv0, b }) };
    const want = ws.canonical(ar, argv0) catch argv0;
    const path = c.w.envGet("PATH") orelse "";
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const full = try std.fmt.allocPrint(ar, "{s}/{s}", .{ dir, b });
        const real = ws.canonical(ar, full) catch continue;
        if (std.mem.eql(u8, real, want)) return .{ .ok = full };
    }
    return .{ .err = try std.fmt.allocPrint(ar, "run_command: {s} is not the installed `{s}` (none of the `{s}` binaries on PATH is that file) — run `{s}` by name", .{ argv0, b, b, b }) };
}

/// Every spelling a binary might read an argument in (spec 07 §1.13).
fn operandSpellings(ar: Allocator, arg: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(ar, arg);
    if (std.mem.startsWith(u8, arg, "--")) {
        if (std.mem.indexOfScalar(u8, arg, '=')) |e| try out.append(ar, arg[e + 1 ..]);
    } else if (arg.len > 2 and arg[0] == '-') {
        var k: usize = 1;
        while (k < arg.len and std.ascii.isAlphanumeric(arg[k])) : (k += 1) try out.append(ar, arg[k + 1 ..]);
    }
    const n = out.items.len;
    for (out.items[0..n]) |s| if (s.len > 1 and s[0] == '@') try out.append(ar, s[1..]);
    for (out.items) |s| {
        if (std.mem.startsWith(u8, s, "file://localhost/")) try out.append(ar, s["file://localhost".len..]) else if (std.mem.startsWith(u8, s, "file:///")) try out.append(ar, s["file://".len..]);
    }
    return out.toOwnedSlice(ar);
}

fn absOperand(ar: Allocator, c: *builtins.Context, s: []const u8) !?[]const u8 {
    if (s.len == 0) return null;
    if (std.mem.eql(u8, s, "~")) return c.w.home;
    if (std.mem.startsWith(u8, s, "~/")) {
        const h = c.w.home orelse return null;
        return try std.fmt.allocPrint(ar, "{s}{s}", .{ h, s[1..] });
    }
    if (s[0] == '/') return s;
    return try std.fmt.allocPrint(ar, "{s}/{s}", .{ c.w.root, s });
}

/// The screening before any card (spec 11 §1.11 rules 1-3, spec 07 §1.13).
fn vet(t: *const tools.Tool, ar: Allocator, input: *Value) anyerror!?[]const u8 {
    const c = ctxOf(t);
    const has_argv = json.get(input.*, "argv") != null;
    const has_pipe = json.get(input.*, "pipeline") != null;
    if (has_argv == has_pipe) return "run_command needs exactly one of argv or pipeline";
    const stages = try stagesOf(ar, input.*);
    for (stages) |st| {
        if (st.len == 0) return "run_command needs exactly one of argv or pipeline";
        if (std.mem.indexOfAny(u8, st[0], " \t\r\n") != null)
            return try std.fmt.allocPrint(ar, "run_command: \"{s}\" is not a program name — pass the program and each argument as separate items, e.g. [\"cargo\", \"test\"], not one string", .{st[0]});
    }
    const display = try permissions.display(ar, stages);
    const verdict = try guard.evaluate(ar, stages, display, c.w.home, c.w.guard_rules);
    if (verdict == .deny) return try std.fmt.allocPrint(ar, "blocked (destructive): {s}. Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.", .{verdict.deny});
    if (json.get(input.*, "output_file")) |of| {
        if (of != .string) return try std.fmt.allocPrint(ar, "output_file must be a path string, got {s}", .{try json.stringify(ar, of)});
        const f = std.mem.trim(u8, of.string, " \t");
        if (f.len > 0) switch (try ws.resolveWrite(ar, &c.w, f)) {
            .err => |e| return try std.fmt.allocPrint(ar, "output_file {s}", .{e}),
            .ok => |real| if (os.fstatat(os.AT_FDCWD, try ar.dupeSentinel(u8, real, 0), true)) |st| {
                if (st.kind == .dir) return try std.fmt.allocPrint(ar, "output_file {s}: is a directory", .{f});
            } else |_| {},
        };
    }
    for (stages) |st| {
        if (!allowed(c, st[0]) and try ownProgram(ar, c, st[0]) == null) return try std.fmt.allocPrint(ar, "run_command: command not in allowlist: {s}", .{base(st[0])});
        switch (try resolveBinary(ar, c, st[0])) {
            .err => |e| return e,
            .ok => {},
        }
        // launched commands are held to the list
        const b = base(st[0]);
        if (std.mem.eql(u8, b, "find") or std.mem.eql(u8, b, "fd")) {
            var i: usize = 1;
            while (i < st.len) : (i += 1) {
                const flag = st[i];
                const launches = if (std.mem.eql(u8, b, "find")) std.mem.eql(u8, flag, "-exec") or std.mem.eql(u8, flag, "-execdir") or std.mem.eql(u8, flag, "-ok") or std.mem.eql(u8, flag, "-okdir") else std.mem.eql(u8, flag, "-x") or std.mem.eql(u8, flag, "-X") or std.mem.eql(u8, flag, "--exec") or std.mem.eql(u8, flag, "--exec-batch");
                if (launches and i + 1 < st.len and !allowed(c, st[i + 1]))
                    return try std.fmt.allocPrint(ar, "run_command: `{s} {s}` launches `{s}`, which is not in the allowlist — a command started by `{s}` is held to the list exactly as one on the line is", .{ b, flag, base(st[i + 1]), b });
            }
        }
        for (st[1..]) |arg| for (try operandSpellings(ar, arg)) |sp| {
            const abs = (try absOperand(ar, c, sp)) orelse continue;
            const real = ws.resolveLoose(ar, try @import("permissions.zig").lexical(ar, abs)) catch abs;
            if (ws.protectedRoot(ar, &c.w, real) != null) return try std.fmt.allocPrint(ar, "run_command: {s}: {s}", .{ arg, ws.protected_text });
            if (ws.isPosture(real)) return try std.fmt.allocPrint(ar, "run_command: {s}: {s}", .{ arg, ws.posture_text });
        };
    }
    return null;
}

fn describe(t: *const tools.Tool, ar: Allocator, input: Value) anyerror![]const u8 {
    const c = ctxOf(t);
    const stages = try stagesOf(ar, input);
    const display = try permissions.display(ar, stages);
    const verdict = try guard.evaluate(ar, stages, display, c.w.home, c.w.guard_rules);
    const scripts = if (verdict == .allow) try guard.namedScripts(ar, stages) else &[_][]const u8{};
    const of = json.getStr(input, "output_file");
    const ofile: ?[]const u8 = if (of) |x| (if (std.mem.trim(u8, x, " \t").len > 0) std.mem.trim(u8, x, " \t") else null) else null;
    return permissions.shellCard(ar, display, verdict, scripts, ofile);
}

const env_names = [_][]const u8{
    "PATH",                "HOME",            "USER",             "LOGNAME",            "SHELL",           "LANG",               "LANGUAGE",    "TERM",          "COLORTERM",       "TERM_PROGRAM",
    "NO_COLOR",            "CLICOLOR",        "FORCE_COLOR",      "TMPDIR",             "TMP",             "TEMP",               "TZ",          "CI",            "CARGO_HOME",      "RUSTUP_HOME",
    "RUSTUP_TOOLCHAIN",    "RUSTFLAGS",       "RUSTDOCFLAGS",     "CARGO_TARGET_DIR",   "CARGO_INCREMENTAL", "RUST_BACKTRACE",  "RUST_LOG",    "GOPATH",        "GOROOT",          "GOBIN",
    "GOCACHE",             "GOMODCACHE",      "GOFLAGS",          "GOPROXY",            "GOPRIVATE",       "GO111MODULE",        "CGO_ENABLED", "GOOS",          "GOARCH",          "JAVA_HOME",
    "ANDROID_HOME",        "ANDROID_SDK_ROOT", "ANDROID_NDK_HOME", "GRADLE_USER_HOME",  "MAVEN_OPTS",      "JAVA_OPTS",          "NVM_DIR",     "NODE_PATH",     "NODE_OPTIONS",    "NPM_CONFIG_PREFIX",
    "NPM_CONFIG_CACHE",    "YARN_CACHE_FOLDER", "PNPM_HOME",       "BUN_INSTALL",        "DENO_DIR",        "VIRTUAL_ENV",        "CONDA_PREFIX", "CONDA_DEFAULT_ENV", "PYTHONPATH",   "PYTHONHOME",
    "PYTHONDONTWRITEBYTECODE", "PYTHONUNBUFFERED", "PIP_INDEX_URL", "PIP_CACHE_DIR",     "UV_CACHE_DIR",    "POETRY_HOME",        "PYENV_ROOT",  "GEM_HOME",      "GEM_PATH",        "BUNDLE_PATH",
    "RBENV_ROOT",          "RUBYOPT",         "CC",               "CXX",                "CFLAGS",          "CXXFLAGS",           "CPPFLAGS",    "LDFLAGS",       "PKG_CONFIG_PATH", "MAKEFLAGS",
    "CMAKE_PREFIX_PATH",   "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR", "SDKROOT",     "DEVELOPER_DIR",   "MACOSX_DEPLOYMENT_TARGET", "HOMEBREW_PREFIX", "HOMEBREW_CELLAR", "HOMEBREW_REPOSITORY", "HTTP_PROXY",
    "HTTPS_PROXY",         "NO_PROXY",        "ALL_PROXY",        "http_proxy",         "https_proxy",     "no_proxy",           "all_proxy",   "SSL_CERT_FILE", "SSL_CERT_DIR",    "REQUESTS_CA_BUNDLE",
    "CURL_CA_BUNDLE",      "NODE_EXTRA_CA_CERTS", "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_EDITOR", "EDITOR",        "PAGER",           "AGENT_CONFIG_HOME",
    "SYSTEMROOT",          "SYSTEMDRIVE",     "WINDIR",           "COMSPEC",            "PATHEXT",         "PROGRAMDATA",        "PROGRAMFILES", "APPDATA",      "LOCALAPPDATA",    "USERPROFILE",
    "USERNAME",
};

fn secretNamed(up: []const u8) bool {
    const fixed = [_][]const u8{ "DATABASE_URL", "SSH_AUTH_SOCK" };
    // zig-lens-ignore: EQL-FOR-SECRETS compares environment variable names, never their values
    for (fixed) |f| if (std.mem.eql(u8, up, f)) return true;
    for ([_][]const u8{ "API_KEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL" }) |s| if (std.mem.indexOf(u8, up, s) != null) return true;
    for ([_][]const u8{ "_PASS", "_KEY", "_PAT", "_DSN" }) |s| if (std.mem.endsWith(u8, up, s)) return true;
    return false;
}

/// The child environment: cleared, then rebuilt from the host snapshot. `extra` is one more
/// `NAME=value`, whatever its name.
pub fn childEnv(ar: Allocator, c: *builtins.Context, extra: ?[]const u8) ![*:null]const ?[*:0]const u8 {
    var out: std.ArrayList(?[*:0]const u8) = .empty;
    var has_unbuffered = false;
    for (c.w.env) |kv| {
        const up = try std.ascii.allocUpperString(ar, kv[0]);
        var named = false;
        for (env_names) |n| if (std.ascii.eqlIgnoreCase(n, kv[0])) {
            named = true;
        };
        if (std.mem.startsWith(u8, up, "LC_") or std.mem.startsWith(u8, up, "XDG_") or std.mem.startsWith(u8, up, "BATON_")) named = true;
        if (!named or secretNamed(up)) continue;
        var value = kv[1];
        if (std.mem.eql(u8, kv[0], "PATH")) {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, kv[1], ':');
            while (it.next()) |p| if (p.len > 0 and p[0] == '/') try parts.append(ar, p);
            if (parts.items.len == 0) continue;
            value = try std.mem.join(ar, ":", parts.items);
        }
        if (std.mem.eql(u8, kv[0], "PYTHONUNBUFFERED")) has_unbuffered = true;
        try out.append(ar, try std.fmt.allocPrintSentinel(ar, "{s}={s}", .{ kv[0], value }, 0));
    }
    if (!has_unbuffered) try out.append(ar, "PYTHONUNBUFFERED=1");
    if (extra) |kv| try out.append(ar, try ar.dupeSentinel(u8, kv, 0));
    try out.append(ar, null);
    return @ptrCast(out.items.ptr);
}

const Result = struct { status: i32, out: []const u8, timed_out: bool, cancelled: bool };

fn runStages(ar: Allocator, c: *builtins.Context, ex: *const tools.Exec, binaries: []const []const u8, stages: []const []const []const u8, discard: bool, timeout_s: u64) !Result {
    const devnull = try os.openat(os.AT_FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    defer os.close(devnull);
    const envp = try childEnv(ar, c, null);
    const cwd = try ar.dupeSentinel(u8, c.w.root, 0);
    const n = stages.len;
    var pids = try ar.alloc(os.pid_t, n);
    var err_fds = try ar.alloc(os.fd_t, n);
    var errs = try ar.alloc(std.ArrayList(u8), n);
    for (errs) |*e| e.* = .empty;
    var out: std.ArrayList(u8) = .empty;
    var prev_read: ?os.fd_t = null;
    var out_fd: os.fd_t = -1;
    var spawned: usize = 0;
    errdefer for (pids[0..spawned]) |p| {
        os.killGroup(p);
        _ = os.waitpid(p, false) catch {};
    };
    for (stages, 0..) |st, i| {
        const last = i == n - 1;
        const opipe = try os.pipe();
        var epipe: [2]os.fd_t = .{ -1, -1 };
        if (!discard) epipe = try os.pipe();
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        for (c.w.launcher) |l| try argv.append(ar, try ar.dupeSentinel(u8, l, 0));
        try argv.append(ar, try ar.dupeSentinel(u8, binaries[i], 0));
        for (st[1..]) |a| try argv.append(ar, try ar.dupeSentinel(u8, a, 0));
        try argv.append(ar, null);
        const pid = os.spawn(.{
            .argv = @ptrCast(argv.items.ptr),
            .envp = envp,
            .cwd = cwd,
            .stdin = prev_read orelse devnull,
            .stdout = opipe[1],
            .stderr = if (discard) devnull else epipe[1],
        }) catch |e| {
            os.close(opipe[0]);
            os.close(opipe[1]);
            if (!discard) {
                os.close(epipe[0]);
                os.close(epipe[1]);
            }
            if (prev_read) |p| os.close(p);
            return e;
        };
        pids[i] = pid;
        spawned += 1;
        os.close(opipe[1]);
        if (!discard) os.close(epipe[1]);
        err_fds[i] = epipe[0];
        if (prev_read) |p| os.close(p);
        if (last) {
            out_fd = opipe[0];
            prev_read = null;
        } else prev_read = opipe[0];
    }
    // poll the pipes with a deadline; the wake pipe is the host's cancel
    const start = c.mono_ns(c.clock_ctx);
    const deadline = start + timeout_s * std.time.ns_per_s;
    var exited = try ar.alloc(?os.Status, n);
    for (exited) |*x| x.* = null;
    var last_byte = start;
    var timed_out = false;
    var cancelled = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        if (ex.cancelled.load(.acquire)) {
            cancelled = true;
            break;
        }
        var all_exited = true;
        for (pids, 0..) |p, i| if (exited[i] == null) {
            exited[i] = os.waitpid(p, true) catch .{ .signaled = 0 };
            if (exited[i] == null) all_exited = false;
        };
        var fds: std.ArrayList(os.pollfd) = .empty;
        if (out_fd >= 0) try fds.append(ar, .{ .fd = out_fd, .events = os.POLL.IN, .revents = 0 });
        for (err_fds) |fd| if (fd >= 0) try fds.append(ar, .{ .fd = fd, .events = os.POLL.IN, .revents = 0 });
        const now = c.mono_ns(c.clock_ctx);
        if (now >= deadline) {
            timed_out = true;
            break;
        }
        if (fds.items.len == 0) {
            if (all_exited) break;
            os.sleepMs(20);
            continue;
        }
        if (all_exited and now -| last_byte > 15 * std.time.ns_per_s) break;
        const got = os.poll(fds.items, 200) catch 0;
        if (got == 0) continue;
        for (fds.items) |pf| {
            if (pf.revents == 0) continue;
            const r = os.read(pf.fd, &buf) catch 0;
            if (r == 0) {
                os.close(pf.fd);
                if (pf.fd == out_fd) out_fd = -1 else for (err_fds) |*fd| if (fd.* == pf.fd) {
                    fd.* = -1;
                };
                continue;
            }
            last_byte = c.mono_ns(c.clock_ctx);
            if (pf.fd == out_fd) {
                try out.appendSlice(ar, buf[0..r]);
            } else for (err_fds, 0..) |fd, i| if (fd == pf.fd) try errs[i].appendSlice(ar, buf[0..r]);
        }
    }
    if (timed_out or cancelled) {
        for (pids, 0..) |p, i| if (exited[i] == null) os.killGroup(p);
        for (pids, 0..) |p, i| if (exited[i] == null) {
            exited[i] = os.waitpid(p, false) catch .{ .signaled = 9 };
        };
    }
    if (out_fd >= 0) os.close(out_fd);
    for (err_fds) |fd| if (fd >= 0) os.close(fd);
    var body: std.ArrayList(u8) = .empty;
    for (errs) |e| {
        if (std.mem.trim(u8, e.items, " \t\r\n").len == 0) continue;
        if (body.items.len > 0 and body.items[body.items.len - 1] != '\n') try body.append(ar, '\n');
        try body.appendSlice(ar, "[stderr]\n");
        try body.appendSlice(ar, e.items);
    }
    if (out.items.len > 0) {
        if (body.items.len > 0 and body.items[body.items.len - 1] != '\n') try body.append(ar, '\n');
        try body.appendSlice(ar, out.items);
    }
    const status: i32 = if (exited[n - 1]) |s| switch (s) {
        .exited => |code| code,
        .signaled => -1,
    } else -1;
    return .{ .status = status, .out = try json.lossy(ar, body.items), .timed_out = timed_out, .cancelled = cancelled };
}

fn capText(ar: Allocator, text: []const u8, cap: usize) ![]const u8 {
    const total = json.charCount(text);
    if (total <= cap) return text;
    const head = cap * 2 / 5;
    const tail = cap - head;
    const cut = total - cap;
    return std.fmt.allocPrint(ar, "{s}\n…[truncated: {d} of {d} characters cut from the middle; set output_file to keep all of it, or narrow the command]…\n{s}", .{ json.prefixChars(text, head), cut, total, text[json.charOffset(text, total - tail)..] });
}

fn execute(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const stages = try stagesOf(ar, input);
    if (stages.len == 0) return tools.errorOutput(ar, "run_command needs exactly one of argv or pipeline");
    const display = try permissions.display(ar, stages);
    var bins: std.ArrayList([]const u8) = .empty;
    for (stages) |st| switch (try resolveBinary(ar, c, st[0])) {
        .ok => |p| try bins.append(ar, p),
        .err => |e| return tools.errorOutput(ar, e),
    };
    const discard = if (json.getStr(input, "stderr")) |s| std.mem.eql(u8, s, "discard") else false;
    var timeout: u64 = if (json.get(input, "timeout")) |x| json.asU64(x) orelse 60 else 60;
    if (timeout > 3600) timeout /= 1000;
    timeout = std.math.clamp(timeout, 1, 600);
    var cap: usize = if (json.get(input, "max_output_chars")) |x| @intCast(json.asU64(x) orelse 30_000) else 30_000;
    if (cap == 0 or cap > 200_000) cap = 200_000;
    const res = runStages(ar, c, ex, bins.items, stages, discard, timeout) catch |e| return tools.errorOutput(ar, try std.fmt.allocPrint(ar, "exec failed: {s}", .{ws.osErr(ar, e)}));
    var body = res.out;
    var file_note: []const u8 = "";
    if (json.getStr(input, "output_file")) |of| {
        const f = std.mem.trim(u8, of, " \t");
        if (f.len > 0) switch (try ws.resolveWrite(ar, &c.w, f)) {
            .ok => |real| {
                ws.makeParents(ar, real) catch {};
                const z = try ar.dupeSentinel(u8, real, 0);
                const r = blk: {
                    const fd = os.openat(os.AT_FDCWD, z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o666) catch |e| break :blk e;
                    defer os.close(fd);
                    os.writeAll(fd, body) catch |e| break :blk e;
                };
                file_note = if (r) |_| try std.fmt.allocPrint(ar, "\n[full output: {s} ({d} chars)]", .{ real, json.charCount(body) }) else |e| try std.fmt.allocPrint(ar, "\n[output_file {s}: {s}]", .{ f, ws.osErr(ar, e) });
            },
            .err => |e| file_note = try std.fmt.allocPrint(ar, "\n[output_file {s}]", .{e}),
        };
    }
    body = try std.fmt.allocPrint(ar, "{s}{s}", .{ try capText(ar, body, cap), file_note });
    if (res.cancelled) return tools.errorOutput(ar, "cancelled");
    var client = json.obj(ar);
    try json.put(&client, ar, "command", .{ .string = display });
    if (res.timed_out) {
        const msg = try std.fmt.allocPrint(ar, "timed out after {d}s and was stopped, with every process it started", .{timeout});
        try json.put(&client, ar, "timed_out", .{ .bool = true });
        try json.put(&client, ar, "output", .{ .string = body });
        try json.put(&client, ar, "error", .{ .string = msg });
        return .{ .for_model = try std.fmt.allocPrint(ar, "{s}\n{s}", .{ msg, body }), .for_client = .{ .object = client } };
    }
    try json.put(&client, ar, "status", .{ .integer = res.status });
    try json.put(&client, ar, "output", .{ .string = body });
    try json.put(&client, ar, "timed_out", .{ .bool = false });
    return .{ .for_model = try std.fmt.allocPrint(ar, "exit {d}\n{s}", .{ res.status, body }), .for_client = .{ .object = client } };
}
