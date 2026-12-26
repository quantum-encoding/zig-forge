//! zterm — standalone mux server + CLI for zterm_plex, mirroring the `wezterm cli` verbs so the agent
//! ecosystem (mac-drive / imsg bridge / the roster / baton) can drive the Zig terminal exactly as it drives
//! WezTerm — with no WezTerm installed.
//!
//! One binary, `zterm` (zterm_plex):
//!   - `zterm` / `zterm new` — the VISIBLE multiplexer in this terminal
//!     (src/main.zig). It binds the control socket too (src/ctl.zig), so
//!     `zterm cli` drives it: list/send/enter/capture plus `split h|v`,
//!     `new-window`, `focus <pane>` — the wezterm-cli model.
//!   - `zterm server` — a HEADLESS pane pool (this file), for agents that need
//!     invisible shells. It is also a baton RUNNER (see "Runner door" below).
//!   Neither takes a path another zterm still answers on; $ZTERM_SOCKET names
//!   the path to use.
//!
//! Persistent sessions (the tmux detach guarantee): the SERVER owns the
//! shells; `zterm attach <pane>` is a disposable raw window onto one. Close
//! the terminal, reattach later — the shell never notices. Ctrl-b d detaches.
//!
//! Test loop (two terminals):
//!     zterm server                 # headless pool (or run bare `zterm` for the visible mux)
//!     zterm attach 1               # raw window onto pane 1; Ctrl-b d detaches
//!     zterm cli list               # → [{"pane":1,...}]
//!     zterm cli spawn              # → {"ok":true,"pane":2}
//!     zterm cli send <id> "ls -la" # type into a pane (no implicit Enter)
//!     zterm cli send <id> -- ls -la  # JSON path: binary-safe, submits with Enter
//!     zterm cli capture <id>       # dump the pane's grid as text  (get-text)
//!     zterm cli kill <id>
//!
//! ## Wire protocol — one request line in, one response, then close
//!
//! Three request shapes share every socket this server listens on; the first
//! byte and the first key decide which:
//!
//!   * line   `"<cmd> <args...>\n"` — hand-typed use. list/spawn/send/enter/
//!            capture/kill/attach. `attach` turns the connection into a raw
//!            PTY relay instead of closing it.
//!   * `{"cmd":...}` — the JSON control protocol, shared with ctl.zig (the
//!            visible mux). Binary-safe text, options, JSON answers:
//!              list
//!              spawn   {cwd?, name?, run?, argv?, env?, rows?, cols?} → {ok, pane, exec?}
//!                      argv: the pane runs that program itself (argv[0] absolute;
//!                      no shell, nothing typed) and the reply carries exec:true
//!              send    {pane, text, paste?, enter?}           → {ok, bytes, entered}
//!              enter   {pane}
//!              capture {pane, lines?, escapes?}              → plain text
//!              kill    {pane}
//!              title   {pane, title}                          (sets the designation)
//!              resize  {pane, rows, cols}
//!            Every command but spawn may name its pane by designation
//!            (`"name":…`, any case) instead of `"pane":<id>`; so may `view`,
//!            and `zterm attach <name>`. Ids renumber when the server restarts.
//!   * `{"verb":...}` — baton's RUNNER CONTRACT (baton src/runner/contract.rs):
//!              hello, status, list, send, stop.
//!
//! The server never waits for a client. A connection may say nothing for 5 s;
//! 256 may be silent or unfinished at a time, then the oldest goes. A request
//! without its newline is taken as it is 0.5 s after its last byte. Requests
//! still arriving may hold 64 MiB together, then the largest goes, one that has
//! gone quiet first. An answer is sent as its client reads, and given up when
//! it takes nothing for 2 s; an attached client that falls 256 KiB behind has
//! 0.25 s to catch up.
//!
//! Nor does it wait for the program in a pane. Input the program does not read
//! yet waits its turn, up to 16 MiB. When the terminal has taken none of it for
//! 0.25 s, all that still waits is DROPPED: keys and pastes from an attach or a
//! viewer without a word, a JSON or runner `send` with an error that says so.
//!
//! ## Running it
//!
//! As a SERVICE, not from inside an agent's session. baton's Linux payload
//! installs it as the `baton-zterm.service` systemd user unit (see baton's
//! scripts/install-linux.sh); anything equivalent works. Two reasons:
//!   * On a box with Guardian Shield in agent-containment mode, a process
//!     started from an agent's tree inherits the agent tag and cannot unlink
//!     under $HOME — so zterm could not remove its own socket on shutdown and
//!     the next start would find the door taken. Started by systemd it can.
//!   * It owns the shells agents run in. Its lifetime is the host's, not the
//!     lifetime of whichever session happened to start it.
//! With no $SHELL (a service need not have one) panes get the account's login
//! shell from passwd. Every pane gets `ZTERM_PANE=<id>` so a program inside
//! it (an agent's SessionStart hook) can name the pane it is in; baton
//! addresses zterm pane n as 1000000+n (baton src/wez/zterm.rs).
//!
//! ## Runner door
//!
//! baton finds runner `<name>` at `<fleet home>/var/<name>.sock`, where the
//! fleet home is `$BATON_HOME`, else `~/.baton` if that directory exists
//! (baton src/config/home.rs `home_base_live`). `zterm server` binds
//! `zterm.sock` there as well as its control socket, so `baton runner list`
//! sees it with zero configuration. `--no-runner` opts out; `--runner-socket`
//! or `$ZTERM_RUNNER_SOCKET` names another path.
//!
//! What the runner declares, and does not:
//!   * It hosts no transcript, so it never claims `observe_consumption`. A
//!     delivery tops out at `written` — bytes the PTY accepted — which is a
//!     true statement about a weaker door.
//!   * `send` goes only to a pane whose FOREGROUND process is an agent
//!     (claude, codex, agy, rust-agent-tui; `$BATON_AGENT_EXES` replaces the
//!     list, exactly as in baton). A pane sitting at a shell prompt FAILS with
//!     the door named: a peer's prose must never land in a shell as commands.
//!   * It does not `dispatch`. Launching a harness is baton's knowledge, and
//!     baton already does it through the pane verbs (spawn + send), which this
//!     server answers.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const capi = @import("capi.zig");
const pty = @import("pty.zig");
const ctl = @import("ctl.zig");
const session = @import("session.zig");
const visible = @import("main.zig");
const view = @import("view.zig");
const config = @import("config.zig");
const sys = @import("sys.zig");
const fdlimit = @import("fdlimit.zig");
const winpty = if (sys.is_windows) @import("pty_windows.zig") else struct {};

pub const VERSION = "0.3.0";

const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();

/// The foreground process group of the terminal behind `fd`. On a PTY master
/// this is the slave's foreground job — the program the user would be typing
/// into — on both Linux and Darwin.
extern "c" fn tcgetpgrp(fd: c_int) sys.pid_t;
/// libproc (Darwin): a process's short name. Only referenced on Darwin.
extern "c" fn proc_name(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
/// libproc (Darwin): a process's executable path. Only referenced on Darwin.
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
/// std.c has no signal(3) on this toolchain; same declaration as main.zig.
const SignalHandler = ?*const fn (c_int) callconv(.c) void;
extern "c" fn signal(sig: c_int, handler: SignalHandler) SignalHandler;

pub const RUNNER_NAME = "zterm";
/// The runner-contract version this server speaks (baton's TestRunner is 2).
pub const CONTRACT_VERSION = 2;
/// Largest request line accepted. A brief pasted through `send` is the big
/// case; anything past this is a mistake or an attack, not a message.
const MAX_REQUEST: usize = 8 << 20;
/// Designations are addresses, not prose.
const NAME_MAX: usize = 64;
/// baton's DEFAULT_AGENT_EXES (src/wez/driver.rs), verbatim. Interpreters such
/// as `node` are deliberately absent: an injected message would run as code.
const DEFAULT_AGENT_EXES = [_][]const u8{
    "claude",         "claude.exe",
    "codex",          "codex.exe",
    "agy",            "agy.exe",
    "rust-agent-tui", "rust-agent-tui.exe",
};

// ══ small I/O helpers ═════════════════════════════════════════════════════════════════════════════════

// std.posix (zig 0.16) only exposes read/poll for these; accept/write/close live in std.c.
fn pwrite(fd: sys.fd_t, bytes: []const u8) !usize {
    const r = sys.write(fd, bytes.ptr, bytes.len);
    if (r < 0) return error.WriteFailed;
    return @intCast(r);
}

/// Standard input as the descriptor the attach client passes to the terminal
/// calls (the Windows versions ignore it and use the console).
const STDIN: sys.fd_t = if (sys.is_windows) 0 else posix.STDIN_FILENO;

/// Everything to standard output.
fn outWrite(bytes: []const u8) void {
    if (sys.is_windows) return winpty.writeStdout(bytes);
    cwrite(posix.STDOUT_FILENO, bytes);
}

/// Write everything or give up. Waits: for a client's own output, not the server's.
fn cwrite(fd: sys.fd_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const r = sys.write(fd, bytes.ptr + off, bytes.len - off);
        if (r <= 0) return;
        off += @intCast(r);
    }
}

/// Connections the kernel queues for the server while its single-threaded
/// loop is busy. A front end opens one `view` stream per visible pane, all at
/// once, and on macOS a connect to a full unix-socket queue fails at once with
/// ECONNREFUSED, which a client reads as "zterm is not running". The kernel
/// takes less if its own limit is lower: kern.ipc.somaxconn is 128 on macOS,
/// net.core.somaxconn 4096 on Linux.
const listen_backlog = 1024;

/// How long the loop goes on accepting clients that wait, or serving requests,
/// before it looks after the panes again.
const accept_ns: u64 = 5 * std.time.ns_per_ms;

fn paccept(lfd: sys.fd_t) !sys.fd_t {
    // Windows: no process inherits a socket (panes start with bInheritHandles
    // FALSE), so there is no close-on-exec race to guard.
    if (sys.is_windows) return sys.acceptConn(lfd);
    const f = pty.cloexecUnderLock(c.accept, .{ lfd, null, null });
    if (f < 0) return error.AcceptFailed;
    return f;
}
// Server sockets stay out of spawned shells: `spawn` forks a shell while the
// client connection is open; without CLOEXEC the child inherits the socket,
// the server's close is no longer the last close, and the client — which
// frames the response by EOF — hangs until that shell exits. macOS has no
// accept4/SOCK_CLOEXEC, so every socket is created through
// `pty.cloexecUnderLock`, which holds the lock `Pty.spawnIn` forks under.
fn pclose(fd: sys.fd_t) void {
    _ = sys.close(fd);
}

fn nowNs() u64 {
    if (sys.is_windows) return @as(u64, @intCast(sys.monotonicMs())) * std.time.ns_per_ms;
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn envSlice(name: [:0]const u8) ?[]const u8 {
    return sys.getenv(name);
}

/// The user's home directory: `$HOME`, and on Windows, where only Git bash
/// invents one, `%USERPROFILE%` (a logon task has no HOME at all).
fn homeDir() ?[]const u8 {
    if (envSlice("HOME")) |h| return h;
    if (sys.is_windows) return envSlice("USERPROFILE");
    return null;
}

/// The platform's path separator, for paths this file assembles.
const SEP = std.fs.path.sep_str;

fn isDirectory(path: []const u8) bool {
    if (sys.is_windows) return sys.isDirectoryW(path);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len > std.fs.max_path_bytes) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const fd = c.open(@ptrCast(&buf), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd < 0) return false;
    _ = c.close(fd);
    return true;
}

// ══ pure protocol logic (unit-tested below, no PTY needed) ════════════════════════════════════════════

/// Where baton looks for this runner, given the environment it would see.
/// Mirrors baton's `home_base` (src/config/home.rs) exactly: `$BATON_HOME`
/// when set and non-empty, else `$HOME/.baton` when that directory EXISTS,
/// else no fleet home. An explicit override wins over both.
pub fn runnerSocketPathFrom(
    alloc: std.mem.Allocator,
    override: ?[]const u8,
    baton_home: ?[]const u8,
    home: ?[]const u8,
    baton_dir_present: bool,
) !?[:0]u8 {
    if (override) |o| return try alloc.dupeSentinel(u8, o, 0);
    if (baton_home) |b| return try std.fmt.allocPrintSentinel(alloc, "{s}" ++ SEP ++ "var" ++ SEP ++ "{s}.sock", .{ b, RUNNER_NAME }, 0);
    if (baton_dir_present) {
        if (home) |h| return try std.fmt.allocPrintSentinel(alloc, "{s}" ++ SEP ++ ".baton" ++ SEP ++ "var" ++ SEP ++ "{s}.sock", .{ h, RUNNER_NAME }, 0);
    }
    return null;
}

/// What a paste may carry — baton's `scrub_for_paste` (src/wez/driver.rs),
/// ported so a message typed by THIS door obeys the same rule as one typed by
/// baton's: printable text, `\n` and `\t`. ESC, the other C0 controls, DEL and
/// the C1 range are dropped (they include the bracketed-paste terminator that
/// would end a paste early and let the rest arrive as keystrokes); `\r\n` and
/// `\r` become `\n`. Invalid UTF-8 bytes are dropped rather than guessed at.
pub fn scrubForPaste(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, text.len); // output never exceeds input
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            switch (b) {
                '\r' => {
                    if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                    try out.append(alloc, '\n');
                },
                '\n', '\t' => try out.append(alloc, b),
                0...0x08, 0x0B...0x0C, 0x0E...0x1F, 0x7F => {},
                else => try out.append(alloc, b),
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            continue;
        };
        if (cp < 0x80 or (cp >= 0x80 and cp <= 0x9F)) {
            i += len; // C1 control (or an overlong ASCII) — never typed
            continue;
        }
        try out.appendSlice(alloc, text[i .. i + len]);
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

/// baton's `format_injection`: the provenance header every injected federation
/// message carries, so the agent reading it knows who is speaking.
pub fn formatInjection(alloc: std.mem.Allocator, from_node: []const u8, from_agent: []const u8, body: []const u8) ![]u8 {
    if (from_node.len > 0 and from_agent.len > 0)
        return std.fmt.allocPrint(alloc, "[federation msg — {s}/{s}] {s}", .{ from_node, from_agent, body });
    if (from_node.len > 0) return std.fmt.allocPrint(alloc, "[federation msg — {s}] {s}", .{ from_node, body });
    if (from_agent.len > 0) return std.fmt.allocPrint(alloc, "[federation msg — {s}] {s}", .{ from_agent, body });
    return std.fmt.allocPrint(alloc, "[federation msg — unknown] {s}", .{body});
}

/// baton's `settle_micros`: the CEILING on how long to wait between a paste
/// and its submitting CR. A too-early CR is absorbed into a large bracketed
/// paste and the message stages but never sends. 250ms + 0.3ms/byte, capped
/// at 1.2s. Evidence (`pasteLanded`) usually ends the wait far sooner.
pub fn settleNs(text_len: usize) u64 {
    const us = std.math.clamp(@as(u64, text_len) * 300, 250_000, 1_200_000);
    return us * std.time.ns_per_us;
}

/// Collapse every whitespace run to one space and trim — the composer wraps
/// long lines, so raw substring matching fails on anything wide.
pub fn normalizeWs(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n\x0b\x0c");
    var first = true;
    while (it.next()) |w| {
        if (!first) try out.append(alloc, ' ');
        try out.appendSlice(alloc, w);
        first = false;
    }
    return out.toOwnedSlice(alloc);
}

/// The last 48 codepoints of an already-normalized payload — what must appear
/// on screen for a paste to count as landed.
pub fn tailOf(norm: []const u8) []const u8 {
    var count: usize = 0;
    var i: usize = norm.len;
    while (i > 0 and count < 48) {
        i -= 1;
        // Step back over continuation bytes to the start of the codepoint.
        while (i > 0 and (norm[i] & 0xC0) == 0x80) i -= 1;
        count += 1;
    }
    return norm[i..];
}

/// baton's `paste_landed`, against normalized screens: the payload's tail is
/// visible now and was not before, or a Claude Code paste placeholder
/// appeared. "Was not before" is what makes it evidence rather than a guess.
pub fn pasteLanded(before: []const u8, now: []const u8, tail: []const u8) bool {
    const placeholder = "[Pasted text";
    if (std.mem.count(u8, now, placeholder) > std.mem.count(u8, before, placeholder)) return true;
    if (tail.len == 0) return true;
    return std.mem.indexOf(u8, now, tail) != null and std.mem.indexOf(u8, before, tail) == null;
}

/// A designation: 1..64 bytes of `[A-Za-z0-9._@-]`. It is an address typed
/// into CLIs and messages, and `pid:` is reserved for baton's process form.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    if (std.ascii.startsWithIgnoreCase(name, "pid:")) return false;
    for (name) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '@', '-' => {},
        else => return false,
    };
    return true;
}

/// Bounds on a spawn's `env`: a front end passes a handful of variables
/// (shell integration), not an environment.
pub const SPAWN_ENV_MAX_VARS: usize = 32;
pub const SPAWN_ENV_MAX_KEY: usize = 64;
pub const SPAWN_ENV_MAX_VALUE: usize = 4096;

/// An environment variable name a spawn may set: `[A-Z_][A-Z0-9_]*`, at most
/// SPAWN_ENV_MAX_KEY bytes, and not a pane-identity variable (`ZTERM_PANE` is
/// the server's to set; `WEZTERM_PANE` would name somebody else's pane).
pub fn validEnvKey(key: []const u8) bool {
    if (key.len == 0 or key.len > SPAWN_ENV_MAX_KEY) return false;
    if (!(std.ascii.isUpper(key[0]) or key[0] == '_')) return false;
    for (key[1..]) |ch| if (!(std.ascii.isUpper(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    if (std.mem.eql(u8, key, "ZTERM_PANE") or std.mem.eql(u8, key, "WEZTERM_PANE")) return false;
    return true;
}

/// A spawn request's `env` object as owned "KEY=value" entries for the
/// child's environment, or null with `why` set. Everything is checked before
/// anything is kept: a request is applied whole or refused whole.
pub fn parseSpawnEnv(alloc: std.mem.Allocator, env: std.json.Value, why: *[]const u8) ?[][:0]u8 {
    if (env != .object) {
        why.* = "env must be an object of string values";
        return null;
    }
    const map = env.object;
    if (map.count() > SPAWN_ENV_MAX_VARS) {
        why.* = "env has more than 32 variables";
        return null;
    }
    var it = map.iterator();
    while (it.next()) |kv| {
        if (!validEnvKey(kv.key_ptr.*)) {
            why.* = "env keys must be 1-64 characters of [A-Z0-9_], not starting with a digit, and not ZTERM_PANE or WEZTERM_PANE";
            return null;
        }
        const val = switch (kv.value_ptr.*) {
            .string => |x| x,
            else => {
                why.* = "env values must be strings";
                return null;
            },
        };
        if (val.len > SPAWN_ENV_MAX_VALUE or std.mem.indexOfScalar(u8, val, 0) != null) {
            why.* = "env values must be at most 4096 bytes with no NUL";
            return null;
        }
    }
    const out = alloc.alloc([:0]u8, map.count()) catch {
        why.* = "out of memory";
        return null;
    };
    var made: usize = 0;
    it = map.iterator();
    while (it.next()) |kv| : (made += 1) {
        out[made] = std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.string }, 0) catch {
            freeSpawnEnv(alloc, out[0..made]);
            alloc.free(out);
            why.* = "out of memory";
            return null;
        };
    }
    return out;
}

pub fn freeSpawnEnv(alloc: std.mem.Allocator, entries: []const [:0]u8) void {
    for (entries) |e| alloc.free(e);
}

/// Bounds on a spawn's `argv`: a program and its arguments, not a payload.
pub const SPAWN_ARGV_MAX: usize = 256;
pub const SPAWN_ARGV_MAX_BYTES: usize = 256 * 1024;

/// A spawn request's `argv` array as owned NUL-terminated strings, or null
/// with `why` set. `argv[0]` must be an absolute path (it is exec'd without a
/// PATH search); every entry is a string with no NUL. Applied whole or refused
/// whole, like `env`.
pub fn parseSpawnArgv(alloc: std.mem.Allocator, argv: std.json.Value, why: *[]const u8) ?[][:0]u8 {
    const items = switch (argv) {
        .array => |a| a.items,
        else => {
            why.* = "argv must be an array of strings";
            return null;
        },
    };
    if (items.len == 0 or items.len > SPAWN_ARGV_MAX) {
        why.* = "argv must hold 1-256 strings";
        return null;
    }
    var total: usize = 0;
    for (items, 0..) |it, i| {
        const s = switch (it) {
            .string => |x| x,
            else => {
                why.* = "argv must be an array of strings";
                return null;
            },
        };
        if (std.mem.indexOfScalar(u8, s, 0) != null) {
            why.* = "argv entries must not contain NUL";
            return null;
        }
        if (i == 0 and !std.fs.path.isAbsolute(s)) {
            why.* = "argv[0] must be an absolute path";
            return null;
        }
        total += s.len + 1;
    }
    if (total > SPAWN_ARGV_MAX_BYTES) {
        why.* = "argv is larger than 256 KiB";
        return null;
    }
    const out = alloc.alloc([:0]u8, items.len) catch {
        why.* = "out of memory";
        return null;
    };
    for (items, 0..) |it, made| {
        out[made] = alloc.dupeSentinel(u8, it.string, 0) catch {
            freeSpawnEnv(alloc, out[0..made]);
            alloc.free(out);
            why.* = "out of memory";
            return null;
        };
    }
    return out;
}

/// baton's `Session::answers_to`: a designation (any case), or `pid:<n>` for
/// the session whose process is n. A bare number is a designation, never a
/// pid, and pid 0 ("unknown") answers to nothing.
pub fn answersTo(designation: []const u8, pid: i64, address: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(address, "pid:")) {
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, address[4..], " "), 10) catch return false;
        return n > 0 and n == pid;
    }
    return std.ascii.eqlIgnoreCase(designation, address);
}

/// Is `comm` one of the allowed agent executables? Basename compare; an empty
/// name never matches. `allowed` is `$BATON_AGENT_EXES` (comma-separated) when
/// set, else baton's default list — one rule for both doors.
pub fn isAgentComm(comm: []const u8, env_list: ?[]const u8) bool {
    const base_full = std.mem.trim(u8, comm, " \t\r\n");
    const base = if (std.mem.lastIndexOfScalar(u8, base_full, '/')) |k| base_full[k + 1 ..] else base_full;
    if (base.len == 0) return false;
    if (env_list) |list| {
        var it = std.mem.tokenizeScalar(u8, list, ',');
        while (it.next()) |raw| {
            if (std.mem.eql(u8, std.mem.trim(u8, raw, " "), base)) return true;
        }
        return false;
    }
    for (DEFAULT_AGENT_EXES) |a| if (std.mem.eql(u8, a, base)) return true;
    return false;
}

/// Is `path` a Claude Code release binary, `<anything>/claude/versions/<semver>`
/// (optionally `.exe`)? Claude Code's native installer runs each release from
/// that folder, so the process's short name is its version (`2.1.294`), which
/// no allowlist names. The version must be dotted digits with an optional
/// `-prerelease`, so a stray binary dropped into the folder under another name
/// is not admitted. baton's `is_versioned_claude` (src/wez/driver.rs), verbatim.
pub fn isVersionedClaude(path: []const u8) bool {
    var it = std.mem.splitBackwardsAny(u8, path, "/\\");
    const file = it.next() orelse return false;
    const versions = it.next() orelse return false;
    const claude = it.next() orelse return false;
    if (!std.mem.eql(u8, versions, "versions") or !std.mem.eql(u8, claude, "claude")) return false;
    const ver = if (std.mem.endsWith(u8, file, ".exe")) file[0 .. file.len - 4] else file;
    var core = ver;
    if (std.mem.indexOfScalar(u8, ver, '-')) |k| {
        const pre = ver[k + 1 ..];
        if (pre.len == 0) return false;
        for (pre) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.')) return false;
        core = ver[0..k];
    }
    var parts = std.mem.splitScalar(u8, core, '.');
    var n: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
        n += 1;
    }
    return n == 3;
}

/// Is the process `pid`, whose short name is `comm`, an allowed agent? The
/// name decides, except for Claude Code's native install, whose name is its
/// version: there the executable's path is checked with [`isVersionedClaude`],
/// and it counts only while `claude` itself is allowed. An unreadable path is
/// not an agent (fail closed).
pub fn isAgentProc(pid: sys.pid_t, comm: []const u8, env_list: ?[]const u8) bool {
    if (isAgentComm(comm, env_list)) return true;
    if (!isAgentComm("claude", env_list) and !isAgentComm("claude.exe", env_list)) return false;
    var pb: [4096]u8 = undefined;
    const path = procPath(pid, &pb) orelse return false;
    return isVersionedClaude(path);
}

// ══ process introspection ═════════════════════════════════════════════════════════════════════════════

/// A process's short name (Linux /proc/<pid>/comm, Darwin proc_name). Null
/// when unreadable — callers treat that as "not an agent" (fail closed).
fn procComm(pid: sys.pid_t, buf: []u8) ?[]const u8 {
    if (pid <= 0) return null;
    if (comptime is_linux) {
        var pb: [48]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/comm", .{pid}, 0) catch return null;
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = c.close(fd);
        const n = c.read(fd, buf.ptr, buf.len);
        if (n <= 0) return null;
        return std.mem.trimEnd(u8, buf[0..@intCast(n)], "\n");
    } else if (comptime is_darwin) {
        const n = proc_name(pid, buf.ptr, @intCast(buf.len));
        if (n <= 0) return null;
        return buf[0..@intCast(n)];
    } else if (comptime sys.is_windows) {
        // The image file name ("claude.exe"), which is what Windows calls a
        // process by.
        const path = winpty.processImagePath(pid, buf) orelse return null;
        const base = std.fs.path.basename(path);
        std.mem.copyForwards(u8, buf[0..base.len], base);
        return buf[0..base.len];
    } else {
        return null;
    }
}

/// A process's executable path (Linux /proc/<pid>/exe, Darwin proc_pidpath).
/// Null when unreadable.
fn procPath(pid: sys.pid_t, buf: []u8) ?[]const u8 {
    if (pid <= 0) return null;
    if (comptime is_linux) {
        var pb: [48]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/exe", .{pid}, 0) catch return null;
        const n = c.readlink(path.ptr, buf.ptr, buf.len);
        if (n <= 0) return null;
        return buf[0..@intCast(n)];
    } else if (comptime is_darwin) {
        const n = proc_pidpath(pid, buf.ptr, @intCast(buf.len));
        if (n <= 0) return null;
        return buf[0..@intCast(n)];
    } else if (comptime sys.is_windows) {
        return winpty.processImagePath(pid, buf);
    } else {
        return null;
    }
}

/// A process's live working directory. Linux only (/proc); elsewhere the
/// caller falls back to the directory the pane was spawned in.
fn procCwd(pid: sys.pid_t, buf: []u8) ?[]const u8 {
    if (comptime !is_linux) return null;
    if (pid <= 0) return null;
    var pb: [48]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/cwd", .{pid}, 0) catch return null;
    const n = c.readlink(path.ptr, buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

/// Windows has no foreground process group. Its nearest equivalent: on the
/// chain from the pane's own process through each newest child (the program
/// the user last started), the first agent; with no agent on the chain, its
/// end — what a keystroke would reach. 0 when the pane's process is gone.
fn windowsForeground(root: sys.pid_t) sys.pid_t {
    var chain_buf: [16]winpty.ProcEntry = undefined;
    const chain = winpty.processChain(root, &chain_buf);
    if (chain.len == 0) return 0;
    const env_list = envSlice("BATON_AGENT_EXES");
    for (chain) |*e| {
        if (isAgentProc(e.pid, e.name(), env_list)) return e.pid;
    }
    return chain[chain.len - 1].pid;
}

// ══ SERVER ════════════════════════════════════════════════════════════════════════════════════════════

const Pane = struct {
    id: u64,
    handle: *capi.ZtermSession,
    fd: sys.fd_t,
    /// The designation, when one was given (spawn `name`, or `title`). Owned.
    name: ?[]u8 = null,
    /// The master reported EOF/HUP: stop polling it (it would report HUP on
    /// every poll forever and spin the loop). Exit status is read lazily.
    hup: bool = false,
    /// When `hup` was first seen (monotonic ms), to bound the wait for the
    /// child to be reaped before viewers are told it exited.
    hup_ms: i64 = 0,
    /// Counts the inputs, focus changes and resizes clients have sent this
    /// pane. A viewer whose last frame predates the latest one is owed an
    /// unpaced frame: someone is waiting to see the result.
    input_seq: u64 = 0,
    /// When a runner's message was last submitted here (`nowNs`; 0 = never).
    submitted_ns: u64 = 0,
    /// The last focus report a viewer sent.
    focused: bool = false,

    /// Input the terminal has not taken yet, from `in_off`.
    in: std.ArrayList(u8) = .empty,
    in_off: usize = 0,
    /// Bytes ever queued, and how many of them are out of the queue again.
    in_given: u64 = 0,
    in_taken: u64 = 0,
    /// When the terminal last took some.
    in_moved_ns: u64 = 0,
    /// poll says there is room, a write says there is none (macOS): then poll
    /// is no help, and the queue is tried every `FLAP_NS`.
    in_flaps: bool = false,

    fn owed(self: *const Pane) usize {
        return self.in.items.len - self.in_off;
    }

    /// Give the terminal `bytes`, behind what still waits. Never waits itself:
    /// what does not fit now goes in as the program reads (`Server.tendInput`).
    /// False if they cannot be typed at all.
    fn push(self: *Pane, alloc: std.mem.Allocator, bytes: []const u8) bool {
        self.spane().terminal.scrollback_offset = 0; // typing snaps the view to the live bottom
        var rest = bytes;
        if (self.owed() == 0) {
            const n = writeNow(self.fd, rest) orelse return false;
            self.in_given += n;
            self.in_taken += n;
            self.in_moved_ns = nowNs();
            rest = rest[n..];
        }
        if (rest.len == 0) return true;
        if (self.owed() + rest.len > PANE_IN_CAP) return false;
        self.in.appendSlice(alloc, rest) catch return false;
        self.in_given += rest.len;
        return true;
    }

    /// Paste `text`, in brackets if the application asked for them.
    fn paste(self: *Pane, alloc: std.mem.Allocator, text: []const u8) void {
        const bracketed = self.spane().terminal.modes.bracketed_paste;
        if (bracketed) _ = self.push(alloc, PASTE_START);
        _ = self.push(alloc, text);
        if (bracketed) _ = self.push(alloc, PASTE_END);
    }

    /// Whether something small can be written past the queue.
    fn takesInput(self: *Pane) bool {
        if (self.owed() > 0) return false;
        var pfd = [1]sys.pollfd{.{ .fd = self.fd, .events = sys.POLL.OUT, .revents = 0 }};
        return (sys.poll(&pfd, 0) catch 0) > 0 and pfd[0].revents & sys.POLL.OUT != 0;
    }

    /// Give up what waits in the queue. A bracketed paste that has begun is
    /// still ended, or the application would take all that is typed later for
    /// pasted text.
    fn dropInput(self: *Pane, alloc: std.mem.Allocator) void {
        const rest = self.in.items[self.in_off..];
        const end = std.mem.indexOf(u8, rest, PASTE_END);
        const begun = if (end) |e|
            std.mem.indexOf(u8, rest[0..e], PASTE_START) == null
        else
            rest.len < PASTE_END.len and std.mem.endsWith(u8, PASTE_END, rest);
        const tail = if (!begun) "" else if (end == null) PASTE_END[PASTE_END.len - rest.len ..] else PASTE_END;
        self.in_taken = self.in_given;
        self.in.clearRetainingCapacity();
        self.in_off = 0;
        if (tail.len > 0) {
            self.in.appendSlice(alloc, tail) catch return;
            self.in_given += tail.len;
        }
    }

    /// Take one byte out of the queue, the one that was given as number `at`
    /// (from 0), unless the terminal has it already.
    fn takeOut(self: *Pane, at: u64) void {
        if (at < self.in_taken) return;
        _ = self.in.orderedRemove(self.in_off + @as(usize, @intCast(at - self.in_taken)));
        self.in_taken += 1;
    }

    fn noteInput(self: *Pane) void {
        self.input_seq +%= 1;
    }

    fn spane(self: *const Pane) *session.Pane {
        return self.handle.sess.getActiveWindow().getActivePane();
    }

    fn childPid(self: *const Pane) sys.pid_t {
        const p = self.spane();
        if (p.pty) |pt| if (pt.child_pid) |cp| return cp;
        return 0;
    }

    fn alive(self: *const Pane) bool {
        return self.spane().isAlive();
    }

    fn foregroundPgid(self: *const Pane) sys.pid_t {
        if (sys.is_windows) return windowsForeground(self.childPid());
        const pg = tcgetpgrp(self.fd);
        return if (pg > 0) pg else 0;
    }

    fn designation(self: *const Pane, buf: []u8) []const u8 {
        if (self.name) |n| return n;
        return std.fmt.bufPrint(buf, "zterm-{d}", .{self.id}) catch "zterm-?";
    }
};

/// Input that may wait for one pane: a message of the largest size, and what is
/// typed behind it.
const PANE_IN_CAP: usize = 2 * MAX_REQUEST;
/// Input a program does not begin to read by then is given up, as `Pty.write`
/// does: typed at last much later, it could go to another program.
const INPUT_PATIENCE_NS: u64 = @as(u64, pty.Pty.WRITE_STALL_BUDGET_MS) * std.time.ns_per_ms;
const FLAP_NS: u64 = 5 * std.time.ns_per_ms;

/// Write what a terminal takes at once. Null when it takes nothing ever.
fn writeNow(fd: sys.fd_t, bytes: []const u8) ?usize {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = sys.write(fd, bytes.ptr + off, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n < 0 and sys.errno(n) == .INTR) continue;
        if (n == 0 or sys.errno(n) == .AGAIN) break;
        return null;
    }
    return off;
}

/// A live `zterm attach` connection: raw PTY passthrough for one pane. The
/// pane's output broadcasts to every attach; attach input writes to the pane.
/// conn == -1 marks a dead entry awaiting the sweep.
const Attach = struct {
    conn: sys.fd_t,
    pane_id: u64,
    /// Bytes owed to the client, from `out_off`. Its stream cannot have a gap.
    out: std.ArrayList(u8) = .empty,
    out_off: usize = 0,
    /// Since when more is owed than `ATTACH_FULL` (`nowNs`; 0 = it is not).
    full_ns: u64 = 0,

    fn owed(self: *const Attach) usize {
        return self.out.items.len - self.out_off;
    }

    fn deinit(self: *Attach, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) pclose(self.conn);
        self.conn = -1;
        self.out.deinit(alloc);
        self.out = .empty;
        self.out_off = 0;
    }
};

/// With this much owed to an attached client, its pane is not read until the
/// client has caught up: the program waits for the slowest terminal, as it
/// would for a real one. The other panes go on.
const ATTACH_FULL: usize = 256 << 10;
/// A client that has not caught up by then is dropped. It can attach again and
/// gets a fresh picture.
const ATTACH_PATIENCE_NS: u64 = 250 * std.time.ns_per_ms;

/// A connection that has not said yet what it wants. Accepting one never waits
/// for it: it is read when it has something to read.
const Caller = struct {
    conn: sys.fd_t,
    since_ns: u64,
    /// When its last bytes came; meaningless while `in` is empty.
    heard_ns: u64 = 0,
    in: std.ArrayList(u8) = .empty,
    /// The request is complete, or never will be.
    ready: bool = false,

    fn deinit(self: *Caller, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) pclose(self.conn);
        self.conn = -1;
        self.in.deinit(alloc);
        self.in = .empty;
    }
};

/// How many callers may be waited for. One more takes the place of the oldest
/// that has said nothing, so a caller that speaks always gets in.
const MAX_CALLERS: usize = 256;
/// When descriptors are short, a client is let go after this long without a
/// sign of life. Between connecting and speaking a client needs far less.
const IDLE_NS: u64 = 100 * std.time.ns_per_ms;
/// How long a caller may say nothing.
const SILENCE_NS: u64 = 5 * std.time.ns_per_s;
/// A request need not end in a newline (hand-typed `nc -U` often omits it):
/// after this long without another byte it is taken as it is.
const REQUEST_PAUSE_NS: u64 = 500 * std.time.ns_per_ms;
/// How long one request may take to arrive.
const REQUEST_NS: u64 = 30 * std.time.ns_per_s;

/// What requests that are still arriving may hold together. One of the largest
/// size always fits.
const MAX_ARRIVING_BYTES: usize = 64 << 20;

/// The answer to a request, sent once it is complete.
const Answer = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn put(self: *Answer, bytes: []const u8) void {
        self.bytes.appendSlice(self.alloc, bytes) catch {};
    }

    fn json(self: *Answer, value: anytype) void {
        const j = std.json.Stringify.valueAlloc(self.alloc, value, .{}) catch
            return self.put("{\"ok\":false,\"error\":\"out of memory\"}\n");
        defer self.alloc.free(j);
        self.put(j);
        self.put("\n");
    }
};

/// An answer its client has not taken yet. The connection is closed behind it.
const Sending = struct {
    conn: sys.fd_t,
    out: std.ArrayList(u8),
    out_off: usize = 0,
    /// When the client last took some of it.
    moved_ns: u64,

    fn deinit(self: *Sending, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) pclose(self.conn);
        self.conn = -1;
        self.out.deinit(alloc);
        self.out = .empty;
    }
};

/// A client that takes nothing of its answer for this long is dropped.
const ANSWER_PATIENCE_NS: u64 = 2 * std.time.ns_per_s;
/// Limits on answers that wait for their clients; the oldest goes first.
const MAX_SENDING: usize = 256;
const MAX_SENDING_BYTES: usize = 64 << 20;

/// Write what is owed from `off`, as far as the socket takes it. False when
/// the connection is broken.
fn flushOut(conn: sys.fd_t, out: *std.ArrayList(u8), off: *usize) bool {
    while (off.* < out.items.len) {
        const rest = out.items[off.*..];
        const n = sys.write(conn, rest.ptr, rest.len);
        if (n > 0) {
            off.* += @intCast(n);
            continue;
        }
        if (n < 0 and sys.errno(n) == .INTR) continue;
        if (n < 0 and sys.errno(n) == .AGAIN) return true;
        return false;
    }
    out.clearRetainingCapacity();
    off.* = 0;
    return true;
}

/// Take entries whose connection is gone out of a list.
fn sweep(list: anytype, alloc: std.mem.Allocator) void {
    var kept: usize = 0;
    for (list.items) |*x| {
        if (x.conn < 0) {
            x.deinit(alloc);
            continue;
        }
        list.items[kept] = x.*;
        kept += 1;
    }
    list.items.len = kept;
}

/// A `view` connection (docs/VIEW-PROTOCOL.md): frames out, input in, on one
/// non-blocking socket. STATE-SYNCED: a frame is built only when the previous
/// one is fully written, and changes made meanwhile accumulate in `dirty`, so
/// a slow client never blocks the server, is never dropped, and converges on
/// the latest state. conn == -1 marks a dead entry awaiting the sweep.
const Viewer = struct {
    conn: sys.fd_t,
    pane_id: u64,
    /// Opened with `"watch":true`: frames out, nothing in. A watcher never
    /// resizes the pane, its input/focus/resize messages are ignored (it may
    /// still ask for `history`), and it is not counted in `viewers` — a
    /// dashboard watching a pane must not read as someone driving it.
    watch: bool = false,
    seq: u64 = 0,
    /// Bytes owed to the client, from `out_off`.
    out: std.ArrayList(u8) = .empty,
    out_off: usize = 0,
    /// An input line still arriving.
    inbuf: std.ArrayList(u8) = .empty,
    /// Rows changed since this client's last frame.
    dirty: std.DynamicBitSetUnmanaged = .{},
    /// Next frame carries every row (first frame, resize, overflow).
    full: bool = true,
    /// Something visible (rows, cursor, modes, title) may have moved.
    changed: bool = true,
    exit_sent: bool = false,
    /// Close once `out` drains (the pane was killed).
    closing: bool = false,
    /// When this client's last frame was built (monotonic ms; 0 = never), for
    /// frame pacing (`Server.frame_ms`).
    last_frame_ms: i64 = 0,
    /// The pane's `input_seq` when this client's last frame was built.
    answered_input: u64 = 0,
    /// OSC 133 marks this client is owed: every mark on lines >= this, sent
    /// ahead of the next frame (docs/VIEW-PROTOCOL.md `marks`). Starts at the
    /// bottom of i64 — the whole set — and returns there when a backlog that
    /// may have held a `marks` message is discarded.
    marks_from: ?i64 = std.math.minInt(i64),

    /// Close and release. Idempotent: a viewer can die where it is found
    /// dead and again at the sweep.
    fn deinit(self: *Viewer, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) pclose(self.conn);
        self.conn = -1;
        self.out.deinit(alloc);
        self.out = .empty;
        self.out_off = 0;
        self.inbuf.deinit(alloc);
        self.inbuf = .empty;
        self.dirty.deinit(alloc);
        self.dirty = .{};
    }

    fn pending(self: *const Viewer) bool {
        return self.out.items.len > self.out_off;
    }
};

/// Unsent output a viewer may accumulate from events (bell, clipboard,
/// history) before the backlog is discarded and the client is resynced with
/// a full frame. Frames themselves never pile up — see `Viewer`.
const VIEW_OUT_CAP: usize = 8 << 20;
/// Longest input line a viewer may send (a large paste).
const VIEW_IN_CAP: usize = 8 << 20;

/// A text delivery in flight: paste now, submit (CR) once the paste has
/// visibly landed or the settle ceiling passes. Held on the event loop rather
/// than slept through, so one slow submit never freezes the other panes. The
/// requester's connection stays open and gets its answer only when the CR is
/// written — a reply that says "written" before the submit would be a claim
/// about something that has not happened yet.
const Submit = struct {
    pane_id: u64,
    conn: sys.fd_t,
    proto: enum { runner, cmd },
    /// What to type. Owned.
    payload: []u8,
    paste: bool,
    enter: bool,
    /// Runner sends: the agent process the message was accepted for. It is
    /// typed only while that process holds the terminal. 0 = a control
    /// `send`, which types into whatever is there.
    agent: sys.pid_t = 0,
    state: enum { queued, probed, typing, pasted, entering } = .queued,
    /// `Pane.in_taken` once the terminal has all that was typed for this, and
    /// how much of it is a closing bracket.
    end: u64 = 0,
    closing: usize = 0,
    /// Agent messages: a bracketed paste has been opened and not closed.
    bracket_open: bool = false,
    deadline: u64 = 0,
    next_check: u64 = 0,
    /// Normalized screen before the paste, and the normalized payload tail. Owned.
    before: []u8 = &.{},
    tail: []u8 = &.{},
    landed: bool = false,
    written: usize = 0,
};

/// Bracketed paste (DEC 2004).
const PASTE_START = "\x1b[200~";
const PASTE_END = "\x1b[201~";
/// How often a message to an agent is moved on. Also the time a write has to
/// reach the reader's side before `unread == 0` is taken to mean "read".
const INPUT_CHECK_NS: u64 = 20 * std.time.ns_per_ms;
/// How long an agent may take to read what is typed before the message is
/// taken back: a busy TUI blocks for a second or two, not for this.
const READ_LIMIT_NS: u64 = 5 * std.time.ns_per_s;
/// The same for the text itself, past its settle ceiling. Shorter: the agent
/// was reading a moment before, and unread text is what a shell would get.
const TEXT_READ_LIMIT_NS: u64 = 1 * std.time.ns_per_s;
/// The gap between one message's submit and the next message to that pane.
const AFTER_SUBMIT_NS: u64 = 500 * std.time.ns_per_ms;

/// A bound socket. `ident` is the (dev, inode) of the path as bound, so
/// shutdown can tell whether the path is still OURS (`ctl.unlinkIfOurs`).
const Listener = struct { fd: sys.fd_t, path: [:0]u8, kind: enum { control, runner }, ident: ?ctl.PathIdent };

pub const ServerOptions = struct {
    /// false = never bind a runner door (`--no-runner`).
    runner: bool = true,
    /// An explicit runner socket path (`--runner-socket`), else resolved.
    runner_path: ?[]const u8 = null,
    /// Minimum ms between two frames to one viewer (`--frame-ms`); 0 = a
    /// frame for every read of pane output, the pre-pacing behaviour.
    frame_ms: u32 = DEFAULT_FRAME_MS,
};

/// ~120 Hz: at or above most displays' refresh, so pacing costs no visible
/// latency, while a pane streaming output is sent as ~120 frames a second
/// instead of one per PTY read (2000-5000/s measured: bench/runs).
pub const DEFAULT_FRAME_MS: u32 = 8;


var stop_requested = std.atomic.Value(bool).init(false);
fn onStopSignal(_: c_int) callconv(.c) void {
    stop_requested.store(true, .monotonic);
}

/// Set once the server has closed its doors and hung up its panes.
var server_stopped = std.atomic.Value(bool).init(false);

/// Windows' console control handler. It runs on its own thread; for the
/// close, logoff and shutdown events the process ends as soon as it returns,
/// so it waits (up to ~2 s) for the loop to finish its teardown first.
fn onConsoleCtrl(event: sys.win.DWORD) callconv(.winapi) sys.win.BOOL {
    stop_requested.store(true, .monotonic);
    if (event >= sys.win.CTRL_CLOSE_EVENT) {
        var waited: u32 = 0;
        while (!server_stopped.load(.acquire) and waited < 2000) : (waited += 50) sys.win.Sleep(50);
    }
    return sys.win.TRUE;
}

/// The process's current directory as UTF-8 into `buf`; its length, 0 when
/// unavailable.
fn currentDirWindows(buf: []u8) usize {
    var wbuf: [1024]u16 = undefined;
    const n = sys.win.GetCurrentDirectoryW(wbuf.len, &wbuf);
    if (n == 0 or n >= wbuf.len) return 0;
    return std.unicode.utf16LeToUtf8(buf, wbuf[0..n]) catch 0;
}

const Server = struct {
    alloc: std.mem.Allocator,
    pid: sys.pid_t,
    panes: std.ArrayList(Pane) = .empty,
    attaches: std.ArrayList(Attach) = .empty,
    submits: std.ArrayList(Submit) = .empty,
    viewers: std.ArrayList(Viewer) = .empty,
    listeners: std.ArrayList(Listener) = .empty,
    /// In the order they came.
    callers: std.ArrayList(Caller) = .empty,
    sending: std.ArrayList(Sending) = .empty,
    agent_env: ?[]const u8,
    /// Frame pacing interval (ServerOptions.frame_ms).
    frame_ms: i64 = DEFAULT_FRAME_MS,
    /// Bytes a client sent after its request line, for a request that turns
    /// the connection into a stream (`view`): they are its first input.
    trailing: []const u8 = &.{},
    /// Let go to serve a request; panes, viewers and attaches never use it up.
    reserve: fdlimit.Reserve = .{},
    /// The descriptor limit in force, for messages.
    fd_limit: u64 = 0,
    /// Holds the sentence of `tooMany`.
    why_buf: [240]u8 = undefined,
    /// The last accept failed: the log has been told.
    accept_failed: bool = false,

    fn deinit(self: *Server) void {
        self.reserve.release();
        // Doors first: once the loop has stopped nothing answers them, and a
        // pane teardown that stalls or dies must not leave a dead door that
        // callers keep probing.
        for (self.listeners.items) |l| {
            pclose(l.fd);
            ctl.unlinkIfOurs(l.path, l.ident);
        }
        for (self.submits.items) |*s| self.finishSubmit(s, false, "zterm server is shutting down");
        self.submits.deinit(self.alloc);
        for (self.callers.items) |*x| x.deinit(self.alloc);
        self.callers.deinit(self.alloc);
        for (self.sending.items) |*x| x.deinit(self.alloc);
        self.sending.deinit(self.alloc);
        for (self.attaches.items) |*a| a.deinit(self.alloc);
        self.attaches.deinit(self.alloc);
        for (self.viewers.items) |*v| v.deinit(self.alloc);
        self.viewers.deinit(self.alloc);
        for (self.panes.items) |*p| {
            p.in.deinit(self.alloc);
            capi.zterm_destroy(p.handle);
            if (p.name) |n| self.alloc.free(n);
        }
        self.panes.deinit(self.alloc);
        for (self.listeners.items) |l| self.alloc.free(l.path);
        self.listeners.deinit(self.alloc);
    }

    // ── listeners ────────────────────────────────────────────────────────────────────────────────────

    fn listenOn(self: *Server, path: [:0]u8, kind: @FieldType(Listener, "kind")) !void {
        if (ctl.socketIsLive(path)) {
            std.debug.print("zterm server: another zterm already answers at {s}; stop it, or name another path in $ZTERM_SOCKET\n", .{path});
            return error.SocketInUse;
        }
        if (sys.is_windows) {
            // Winsock AF_UNIX. The socket file takes its directory's ACL, and
            // every path zterm binds (%TEMP%, the fleet home) is the user's own.
            const lfd = sys.unixListen(path) catch |e| {
                std.debug.print("zterm server: cannot bind {s} ({s})\n", .{ path, @errorName(e) });
                return e;
            };
            try self.listeners.append(self.alloc, .{ .fd = lfd, .path = path, .kind = kind, .ident = null });
            return;
        }
        var addr = ctl.fillAddr(path) catch |e| {
            std.debug.print("zterm server: socket path is {d} bytes, longer than sun_path allows: {s}\n", .{ path.len, path });
            return e;
        };
        // Clear a stale socket. A refusal here (EPERM from a filesystem
        // policy such as Guardian Shield) would otherwise surface as an
        // opaque BindFailed; name it instead.
        if (c.unlink(path.ptr) != 0) switch (posix.errno(-1)) {
            .NOENT => {},
            else => |e| {
                std.debug.print("zterm server: a stale socket at {s} cannot be removed ({s}); remove it and restart\n", .{ path, @tagName(e) });
                return error.StaleSocketUnremovable;
            },
        };
        const lfd = pty.cloexecUnderLock(c.socket, .{ c.AF.UNIX, c.SOCK.STREAM, @as(c_uint, 0) });
        if (lfd < 0) return error.SocketCreateFailed;
        errdefer pclose(lfd);
        if (c.bind(lfd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) {
            std.debug.print("zterm server: cannot bind {s} ({s})\n", .{ path, @tagName(posix.errno(-1)) });
            return error.BindFailed;
        }
        // Owner-only (matches ctl.zig): any local user on a 0755 socket could
        // spawn shells and type into them.
        _ = c.chmod(path.ptr, 0o600);
        if (c.listen(lfd, listen_backlog) < 0) return error.ListenFailed;
        try self.listeners.append(self.alloc, .{ .fd = lfd, .path = path, .kind = kind, .ident = ctl.pathIdent(path.ptr) });
    }

    /// Bind the runner door, unless another zterm already holds it: that one
    /// goes on running its sessions, and taking its door would hide them from
    /// baton. This server serves without a runner door then.
    fn bindRunnerDoor(self: *Server, opts: ServerOptions) !void {
        if (!opts.runner) return;
        const home = homeDir();
        const baton_home = envSlice("BATON_HOME");
        const present = if (home) |h| blk: {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const d = std.fmt.bufPrint(&pb, "{s}" ++ SEP ++ ".baton", .{h}) catch break :blk false;
            break :blk isDirectory(d);
        } else false;
        const override = opts.runner_path orelse envSlice("ZTERM_RUNNER_SOCKET");
        const path = (try runnerSocketPathFrom(self.alloc, override, baton_home, home, present)) orelse {
            std.debug.print("zterm server: no baton fleet home ($BATON_HOME or ~/.baton) — serving without a runner door\n", .{});
            return;
        };
        errdefer self.alloc.free(path);
        // baton creates var/ on init; make sure it exists before binding into it.
        if (std.fs.path.dirname(path)) |dir| {
            var db: [std.fs.max_path_bytes + 1]u8 = undefined;
            if (sys.is_windows) {
                sys.makeDir(dir);
            } else if (dir.len <= std.fs.max_path_bytes) {
                @memcpy(db[0..dir.len], dir);
                db[dir.len] = 0;
                _ = c.mkdir(@ptrCast(&db), 0o700);
            }
        }
        if (ctl.socketIsLive(path)) {
            std.debug.print("zterm server: another runner already answers at {s} — not taking the runner door\n", .{path});
            self.alloc.free(path);
            return;
        }
        try self.listenOn(path, .runner);
        std.debug.print("zterm server: runner door (baton) on {s}\n", .{path});
    }

    // ── descriptors ──────────────────────────────────────────────────────────────────────────────────

    /// Accept a connection, with one of the reserve let go: a client is
    /// answered even when panes and viewers have used up every other
    /// descriptor. Without it accept() fails, and macOS drops the client
    /// without a word.
    fn acceptClient(self: *Server, lfd: sys.fd_t) ?sys.fd_t {
        // With none left the client waits in the kernel's queue.
        while (self.reserve.fill() == 0) if (!self.dropIdle()) return null;
        self.reserve.releaseOne();
        defer while (self.reserve.fill() < fdlimit.Reserve.size) if (!self.dropIdle()) break;
        const conn = paccept(lfd) catch {
            if (!self.accept_failed) std.debug.print("zterm server: a client could not be accepted ({s})\n", .{if (sys.is_windows) "accept failed" else @tagName(posix.errno(-1))});
            self.accept_failed = true;
            return null;
        };
        self.accept_failed = false;
        return conn;
    }

    /// Whether `n` more descriptors can be had for good, beside one that a
    /// client holds already.
    fn makeRoom(self: *Server, comptime n: usize) bool {
        while (!self.reserve.roomFor(n)) {
            if (self.dropIdle()) continue;
            // What else is missing from the reserve are clients that come and
            // go, for whom it is there.
            var passing: usize = 0;
            for (self.callers.items) |x| passing += @intFromBool(x.conn >= 0);
            for (self.sending.items) |x| passing += @intFromBool(x.conn >= 0);
            const held = self.reserve.fill();
            if (held < n or held + passing < fdlimit.Reserve.size + n) return false;
            for (0..n) |_| self.reserve.releaseOne();
            return true;
        }
        return true;
    }

    /// Descriptors are short: let go of a client that has said or taken
    /// nothing for `IDLE_NS`. False if there is none.
    fn dropIdle(self: *Server) bool {
        const now = nowNs();
        if (self.dropCaller(now -| IDLE_NS)) return true;
        for (self.sending.items) |*x| if (x.conn >= 0 and x.moved_ns <= now -| IDLE_NS) {
            x.deinit(self.alloc);
            return true;
        };
        return false;
    }

    /// Drop the oldest caller that has said nothing, or else the oldest whose
    /// request is not complete; only one that was last heard of, or came, by
    /// `before`. Each is listened to once more first.
    fn dropCaller(self: *Server, before: u64) bool {
        var partial: ?*Caller = null;
        for (self.callers.items) |*x| {
            if (x.conn < 0 or x.ready or x.since_ns > before) continue;
            self.hear(x);
            if (x.conn < 0) return true;
            if (x.ready) continue;
            if (x.in.items.len == 0) {
                x.deinit(self.alloc);
                return true;
            }
            if (partial == null and x.heard_ns <= before) partial = x;
        }
        const x = partial orelse return false;
        x.deinit(self.alloc);
        return true;
    }

    /// Why one more pane, viewer or attach cannot be had.
    fn tooMany(self: *Server) []const u8 {
        return std.fmt.bufPrint(&self.why_buf, "too many panes and viewers: {d} panes and {d} clients use up this server's {d} descriptors; close some, or start it with a higher limit", .{
            self.panes.items.len, self.viewers.items.len + self.attaches.items.len, self.fd_limit,
        }) catch "too many panes and viewers for this server's descriptor limit";
    }

    /// What a message being typed keeps back for other requests.
    const reserve_for_others = fdlimit.Reserve.size / 2;

    /// Whether a sender's connection may stay open until its text is typed.
    /// These end by themselves within seconds and may use half of the reserve.
    fn mayWait(self: *Server) bool {
        while (self.reserve.fill() < reserve_for_others) if (!self.dropIdle()) return false;
        return true;
    }

    const busy_now = "too many open connections and panes to take a message now; try again";

    // ── panes ────────────────────────────────────────────────────────────────────────────────────────

    fn findPane(self: *Server, id: u64) ?*Pane {
        for (self.panes.items) |*p| if (p.id == id) return p;
        return null;
    }

    /// The id of the pane with this designation (any case), or 0 for none.
    fn paneIdNamed(self: *Server, name: []const u8) u64 {
        var db: [32]u8 = undefined;
        for (self.panes.items) |*p| {
            if (std.ascii.eqlIgnoreCase(p.designation(&db), name)) return p.id;
        }
        return 0;
    }

    fn nameTaken(self: *Server, name: []const u8, except: u64) bool {
        var db: [32]u8 = undefined;
        for (self.panes.items) |*p| {
            if (p.id == except) continue;
            if (std.ascii.eqlIgnoreCase(p.designation(&db), name)) return true;
        }
        return false;
    }

    const SpawnOpts = struct {
        rows: u16 = 40,
        cols: u16 = 120,
        cwd: ?[]const u8 = null,
        name: ?[]const u8 = null,
        run: ?[]const u8 = null,
        /// Extra "KEY=value" entries for this pane's environment only
        /// (`parseSpawnEnv`).
        env: []const [:0]const u8 = &.{},
        /// The pane's own program (`parseSpawnArgv`). Empty = a login shell.
        argv: []const [:0]const u8 = &.{},
    };

    /// Spawn a pane. Returns the pane id, or a sentence saying why not.
    fn spawn(self: *Server, o: SpawnOpts, why: *[]const u8) ?u64 {
        // Both ends of the terminal. The first look, as a folder cannot be
        // told from a file either without a descriptor.
        if (!self.makeRoom(2)) {
            why.* = self.tooMany();
            return null;
        }
        if (o.cwd) |d| {
            if (!std.fs.path.isAbsolute(d) or !isDirectory(d)) {
                why.* = "cwd is not an absolute path to an existing directory";
                return null;
            }
        }
        if (o.name) |n| {
            if (!validName(n)) {
                why.* = "name must be 1-64 characters of [A-Za-z0-9._@-] and not start with 'pid:'";
                return null;
            }
            if (self.nameTaken(n, 0)) {
                why.* = "that name is already a designation here";
                return null;
            }
        }
        if (o.run) |r| if (r.len > 1024) {
            why.* = "run command longer than 1024 bytes (send it after spawn instead)";
            return null;
        };
        if (o.run != null and o.argv.len > 0) {
            why.* = "argv and run are exclusive: argv starts the program itself, run types into a shell";
            return null;
        }
        const name_copy: ?[]u8 = if (o.name) |n| (self.alloc.dupe(u8, n) catch {
            why.* = "out of memory";
            return null;
        }) else null;
        var id: u64 = 0;
        const h = capi.createInArgv(o.rows, o.cols, o.argv, o.cwd, true, o.env, &id) orelse {
            if (name_copy) |n| self.alloc.free(n);
            why.* = if (pty.noneLeft())
                "too many panes: the system has no more terminals to give (macOS: sysctl kern.tty.ptmx_max; Linux: kernel.pty.max)"
            else if (o.argv.len > 0) "could not start the program in a new PTY" else "could not start a shell in a new PTY";
            return null;
        };
        const fd = capi.zterm_pty_fd(h);
        self.panes.append(self.alloc, .{ .id = id, .handle = h, .fd = fd, .name = name_copy }) catch {
            capi.zterm_destroy(h);
            if (name_copy) |n| self.alloc.free(n);
            why.* = "out of memory";
            return null;
        };
        const sp = h.sess.getActiveWindow().getActivePane();
        if (o.cwd == null) {
            // Inherited: record where the shell actually started, so `list`
            // has an answer where the live cwd cannot be read (no /proc on
            // Darwin; /proc/<pid>/cwd can be denied by policy on Linux).
            if (sys.is_windows) {
                sp.cwd_len = currentDirWindows(&sp.cwd);
            } else if (c.getcwd(&sp.cwd, sp.cwd.len)) |_| {
                sp.cwd_len = std.mem.indexOfScalar(u8, &sp.cwd, 0) orelse 0;
            }
        }
        if (o.run) |r| if (r.len > 0) sp.setBootCommand(r);
        return id;
    }

    fn killPane(self: *Server, id: u64) bool {
        for (self.panes.items, 0..) |p, idx| {
            if (p.id != id) continue;
            // Anything still waiting to be typed into it fails by name.
            for (self.submits.items) |*s| if (s.pane_id == id) self.finishSubmit(s, false, "the pane was killed before the message was submitted");
            self.dropFinishedSubmits();
            for (self.viewers.items) |*v| {
                if (v.conn < 0 or v.pane_id != id) continue;
                self.viewerEvent(v, .{ .t = "exit", .pane = id, .killed = true });
                v.exit_sent = true;
                v.closing = true;
            }
            capi.zterm_destroy(p.handle);
            if (p.name) |n| self.alloc.free(n);
            var gone = self.panes.orderedRemove(idx);
            gone.in.deinit(self.alloc);
            return true;
        }
        return false;
    }

    // ── the loop ─────────────────────────────────────────────────────────────────────────────────────

    fn run(self: *Server) !void {
        var pfds: std.ArrayList(sys.pollfd) = .empty;
        defer pfds.deinit(self.alloc);
        var polled_panes: std.ArrayList(u64) = .empty;
        defer polled_panes.deinit(self.alloc);
        var io_buf: [65536]u8 = undefined;

        while (!stop_requested.load(.monotonic)) {
            const input_wake = self.tendInput(nowNs());
            self.advanceSubmits(nowNs());
            var wake = @min(input_wake, self.tendClients(nowNs()));
            // Viewers: flush owed bytes, build frames that are due.
            if (self.pumpViewers()) |ms| wake = @min(wake, ms);
            sweep(&self.attaches, self.alloc);
            sweep(&self.viewers, self.alloc);
            sweep(&self.callers, self.alloc);
            sweep(&self.sending, self.alloc);

            pfds.clearRetainingCapacity();
            polled_panes.clearRetainingCapacity();
            // No descriptor for another client: look again soon.
            const can_accept = self.reserve.fill() > 0;
            if (!can_accept) wake = @min(wake, 10);
            for (self.listeners.items) |l| try pfds.append(self.alloc, .{ .fd = l.fd, .events = if (can_accept) sys.POLL.IN else 0, .revents = 0 });
            for (self.panes.items) |p| {
                if (p.hup) continue;
                const want_in: i16 = if (self.waitsForAttach(p.id)) 0 else sys.POLL.IN;
                const want_out: i16 = if (p.owed() > 0 and !p.in_flaps) sys.POLL.OUT else 0;
                if (want_in | want_out == 0) continue;
                try pfds.append(self.alloc, .{ .fd = p.fd, .events = want_in | want_out, .revents = 0 });
                try polled_panes.append(self.alloc, p.id);
            }
            for (self.attaches.items) |a| {
                const want_out: i16 = if (a.owed() > 0) sys.POLL.OUT else 0;
                try pfds.append(self.alloc, .{ .fd = a.conn, .events = sys.POLL.IN | want_out, .revents = 0 });
            }
            for (self.viewers.items) |v| {
                const want_out: i16 = if (v.pending()) sys.POLL.OUT else 0;
                // One that asks for more and more without reading what it got
                // is not listened to until it does.
                const want_in: i16 = if (v.out.items.len - v.out_off <= VIEW_OUT_CAP) sys.POLL.IN else 0;
                try pfds.append(self.alloc, .{ .fd = v.conn, .events = want_in | want_out, .revents = 0 });
            }
            for (self.callers.items) |x| try pfds.append(self.alloc, .{ .fd = x.conn, .events = if (x.ready) 0 else sys.POLL.IN, .revents = 0 });
            for (self.sending.items) |x| try pfds.append(self.alloc, .{ .fd = x.conn, .events = sys.POLL.OUT, .revents = 0 });
            const nl = self.listeners.items.len;
            const np = polled_panes.items.len;
            const attach_count = self.attaches.items.len;
            const viewer_count = self.viewers.items.len;
            const caller_count = self.callers.items.len;

            // A viewer's held frame wakes the loop when it falls due (pacing,
            // a synchronized update, a pane awaiting its reap), and so does a
            // client's deadline and a pane's input; a pending submit is watched
            // for evidence every ~50ms; otherwise wake once a second so a stop
            // signal is noticed.
            var timeout: i32 = if (self.submits.items.len > 0) 50 else 1000;
            for (self.submits.items) |s| if (s.agent != 0) {
                timeout = INPUT_CHECK_NS / std.time.ns_per_ms;
            };
            timeout = @min(timeout, @as(i32, @intCast(std.math.clamp(wake, 0, 1000))));
            _ = sys.poll(pfds.items, timeout) catch continue;

            // Pane output: read the raw bytes ONCE — feed the VT grid (so capture/
            // list stay live) and mirror them to every attached client.
            for (polled_panes.items, 0..) |pid, k| {
                const rev = pfds.items[nl + k].revents;
                if (rev == 0) continue;
                const p = self.findPane(pid) orelse continue;
                if (rev & sys.POLL.IN == 0) {
                    // HUP/ERR with nothing to read: the slave side is closed.
                    // While an attach is waited for there may be.
                    if (pfds.items[nl + k].events & sys.POLL.IN != 0 and rev & (sys.POLL.HUP | sys.POLL.ERR) != 0) self.paneHungUp(p);
                    continue;
                }
                // Linux reports a dead child as EIO on the master, macOS as 0
                // bytes; both mean "stop polling this pane".
                const r = sys.read(p.fd, &io_buf) catch |err| {
                    if (err != error.WouldBlock) self.paneHungUp(p);
                    continue;
                };
                if (r == 0) {
                    self.paneHungUp(p);
                    continue;
                }
                p.spane().processOutput(io_buf[0..r]);
                // zterm is this pane's terminal: answer its DA/CPR/OSC 10-11
                // queries — unless a raw-relay attach is open on it, whose own
                // terminal already received the query and answers it. Replies
                // owed to that terminal are dropped, never sent late.
                if (self.hasRawAttach(p.id)) {
                    p.spane().terminal.resp_len = 0;
                } else {
                    const t = &p.spane().terminal;
                    if (t.resp_len > 0) _ = p.push(self.alloc, t.resp_pending[0..t.resp_len]);
                    t.resp_len = 0;
                }
                self.notePaneOutput(p);
                for (self.attaches.items) |*a| {
                    if (a.conn < 0 or a.pane_id != p.id) continue;
                    // What the socket does not take waits for the client,
                    // and `waitsForAttach` for both.
                    a.out.appendSlice(self.alloc, io_buf[0..r]) catch {
                        a.deinit(self.alloc);
                        continue;
                    };
                    if (!flushOut(a.conn, &a.out, &a.out_off)) a.deinit(self.alloc);
                }
            }

            // Attached clients' keystrokes → their pane. EOF = detach; the pane
            // and its shell keep running — that's the whole point.
            for (self.attaches.items[0..attach_count], 0..) |*a, k| {
                if (a.conn < 0) continue;
                const pf = pfds.items[nl + np + k];
                if (pf.revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) == 0) continue;
                const r = sys.read(a.conn, &io_buf) catch |err| {
                    if (err == error.WouldBlock) continue; // spurious wakeup on a non-blocking conn
                    a.deinit(self.alloc);
                    continue;
                };
                if (r == 0) {
                    a.deinit(self.alloc);
                    continue;
                }
                if (self.findPane(a.pane_id)) |p| {
                    _ = p.push(self.alloc, io_buf[0..r]);
                    p.noteInput();
                } else {
                    a.deinit(self.alloc);
                }
            }

            // Viewers: input lines in; POLLOUT is served by the next pump.
            for (self.viewers.items[0..viewer_count], 0..) |*v, k| {
                if (v.conn < 0) continue;
                const pf = pfds.items[nl + np + attach_count + k];
                if (pf.revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) == 0) continue;
                const r = sys.read(v.conn, &io_buf) catch |err| {
                    if (err == error.WouldBlock) continue;
                    v.deinit(self.alloc);
                    continue;
                };
                if (r == 0) {
                    v.deinit(self.alloc);
                    continue;
                }
                self.viewerInput(v, io_buf[0..r]);
            }

            // Callers: those that speak are heard, new ones let in, and those
            // whose request is complete served.
            const callers_at = nl + np + attach_count + viewer_count;
            for (self.callers.items[0..caller_count], 0..) |*x, k| {
                if (pfds.items[callers_at + k].revents != 0 and x.conn >= 0 and !x.ready) self.hear(x);
            }
            for (self.listeners.items[0..nl], 0..) |l, k| {
                if ((pfds.items[k].revents & sys.POLL.IN) != 0) self.letIn(l.fd);
            }
            self.serveReady();
        }
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────────────

    /// Hand every terminal the input it has room for now, and give up what a
    /// program does not read. Returns in how many ms the loop must come back.
    fn tendInput(self: *Server, now: u64) i64 {
        var next: u64 = std.time.ns_per_s;
        for (self.panes.items) |*p| {
            if (p.owed() == 0) continue;
            if (p.hup) {
                p.dropInput(self.alloc);
                p.in.clearRetainingCapacity();
                continue;
            }
            // A message for an agent goes to nobody else: before each part of
            // it the agent is looked for again.
            for (self.submits.items) |*s| {
                if (s.agent == 0 or s.conn == -2 or s.pane_id != p.id or p.in_taken >= s.end) continue;
                if (s.state != .typing and s.state != .entering) continue;
                const raw = if (p.spane().pty) |*pt| (if (pt.inputState()) |i| i.raw else false) else false;
                if (!raw or !self.recipientPresent(s, p)) self.takeBack(s, p, GONE);
                break;
            }
            if (p.owed() == 0) continue;
            const n = writeNow(p.fd, p.in.items[p.in_off..]) orelse {
                self.inputLost(p);
                continue;
            };
            p.in_off += n;
            p.in_taken += n;
            if (n > 0) p.in_moved_ns = now;
            p.in_flaps = n == 0;
            if (p.owed() == 0) {
                p.in.clearRetainingCapacity();
                p.in_off = 0;
                continue;
            }
            const still = now -| p.in_moved_ns;
            // The end of a paste alone waits for as long as it takes.
            if (still < INPUT_PATIENCE_NS) {
                next = @min(next, if (p.in_flaps) FLAP_NS else INPUT_PATIENCE_NS - still);
            } else if (p.owed() > PASTE_END.len) {
                self.inputLost(p);
            } else next = @min(next, 100 * std.time.ns_per_ms);
        }
        return @intCast((next + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }

    /// The program does not read: tell whoever waits for its input to go in.
    fn inputLost(self: *Server, p: *Pane) void {
        for (self.submits.items) |*s| {
            if (s.conn == -2 or s.pane_id != p.id or p.in_taken >= s.end) continue;
            if (s.state == .entering) {
                self.finishSubmit(s, false, "the paste was written but the submitting CR was not");
            } else if (s.state == .typing) {
                const left: usize = @intCast(s.end - p.in_taken);
                s.written = s.payload.len -| (left -| s.closing);
                var wb: [160]u8 = undefined;
                const why = std.fmt.bufPrint(&wb, "the pane stopped reading after {d} of {d} bytes; NOT submitted", .{ s.written, s.payload.len }) catch "short write; not submitted";
                if (s.agent != 0) self.takeBack(s, p, why) else self.finishSubmit(s, false, why);
            }
        }
        p.dropInput(self.alloc);
    }

    // ── callers ──────────────────────────────────────────────────────────────────────────────────────

    /// Accept the clients that wait, for as long as `accept_ns`.
    fn letIn(self: *Server, lfd: sys.fd_t) void {
        const start = nowNs();
        while (true) {
            var waiting: usize = 0;
            for (self.callers.items) |x| waiting += @intFromBool(x.conn >= 0);
            if (waiting >= MAX_CALLERS and !self.dropCaller(nowNs())) return; // all are about to be served
            const conn = self.acceptClient(lfd) orelse return;
            sys.setNonblock(conn);
            self.callers.append(self.alloc, .{ .conn = conn, .since_ns = nowNs() }) catch {
                pclose(conn);
                return;
            };
            // Most have their request behind them already.
            self.hear(&self.callers.items[self.callers.items.len - 1]);
            if (nowNs() -% start >= accept_ns) return;
            var more = [1]sys.pollfd{.{ .fd = lfd, .events = sys.POLL.IN, .revents = 0 }};
            if ((sys.poll(&more, 0) catch 0) == 0 or more[0].revents & sys.POLL.IN == 0) return;
        }
    }

    /// Read what a caller has sent. Never waits.
    fn hear(self: *Server, x: *Caller) void {
        while (!x.ready) {
            if (x.in.capacity - x.in.items.len < 4096 and !self.mayGrow(x)) return x.deinit(self.alloc);
            x.in.ensureUnusedCapacity(self.alloc, 4096) catch return x.deinit(self.alloc);
            const room = x.in.unusedCapacitySlice();
            const n = sys.read(x.conn, room[0..@min(room.len, MAX_REQUEST - x.in.items.len)]) catch |err| {
                if (err != error.WouldBlock) x.deinit(self.alloc);
                return;
            };
            if (n == 0) { // the end of the connection ends the request
                if (x.in.items.len == 0) return x.deinit(self.alloc);
                x.ready = true;
                return;
            }
            x.heard_ns = nowNs();
            x.ready = std.mem.indexOfScalar(u8, room[0..n], '\n') != null or x.in.items.len + n >= MAX_REQUEST;
            x.in.items.len += n;
        }
    }

    /// Keep what callers hold together within `MAX_ARRIVING_BYTES` before `x`
    /// takes more: the largest unfinished request goes, one that has gone quiet
    /// before one that still arrives. False if there is none beside `x`.
    fn mayGrow(self: *Server, x: *const Caller) bool {
        const quiet = nowNs() -| IDLE_NS;
        while (true) {
            var held: usize = 0;
            var largest: ?*Caller = null;
            for (self.callers.items) |*o| {
                held += o.in.capacity;
                if (o == x or o.conn < 0 or o.ready or o.in.items.len == 0) continue;
                if (largest) |l| {
                    const o_quiet = o.heard_ns <= quiet;
                    const l_quiet = l.heard_ns <= quiet;
                    if (if (o_quiet == l_quiet) o.in.capacity <= l.in.capacity else l_quiet) continue;
                }
                largest = o;
            }
            if (held < MAX_ARRIVING_BYTES) return true;
            (largest orelse return false).deinit(self.alloc);
        }
    }

    /// Serve the requests that are complete, the oldest first, for as long as
    /// `accept_ns`; the others have their turn after the panes.
    fn serveReady(self: *Server) void {
        const start = nowNs();
        var i: usize = 0;
        while (i < self.callers.items.len) : (i += 1) {
            if (self.callers.items[i].conn < 0 or !self.callers.items[i].ready) continue;
            // Out of the list first: serving it may drop other callers.
            var x = self.callers.items[i];
            self.callers.items[i] = .{ .conn = -1, .since_ns = 0 };
            defer x.in.deinit(self.alloc);
            self.serve(x.conn, x.in.items);
            if (nowNs() -% start >= accept_ns) return;
        }
    }

    /// Flush what clients are owed, and end the patience with those that say
    /// or take nothing. Returns in how many ms the loop must come back.
    fn tendClients(self: *Server, now: u64) i64 {
        var next: u64 = std.time.ns_per_s;
        const until = struct {
            /// Whether `since` is `limit` ago; if not, when it will be.
            fn f(soonest: *u64, t: u64, since: u64, limit: u64) bool {
                const gone = t -| since;
                if (gone >= limit) return true;
                soonest.* = @min(soonest.*, limit - gone);
                return false;
            }
        }.f;
        for (self.callers.items) |*x| {
            if (x.conn < 0) continue;
            if (x.ready) {
                next = 0;
                continue;
            }
            // What came while the loop was busy counts.
            if (x.in.items.len == 0) {
                if (now -| x.since_ns >= SILENCE_NS) self.hear(x);
                if (x.conn >= 0 and x.in.items.len == 0 and until(&next, now, x.since_ns, SILENCE_NS)) x.deinit(self.alloc);
            } else {
                if (now -| x.heard_ns >= REQUEST_PAUSE_NS) self.hear(x);
                if (x.conn >= 0 and !x.ready) {
                    if (until(&next, now, x.since_ns, REQUEST_NS)) {
                        x.deinit(self.alloc);
                    } else if (until(&next, now, x.heard_ns, REQUEST_PAUSE_NS)) x.ready = true;
                }
            }
            if (x.ready) next = 0;
        }
        for (self.sending.items) |*x| {
            if (x.conn < 0) continue;
            const before = x.out_off;
            if (!flushOut(x.conn, &x.out, &x.out_off) or x.out.items.len == 0) {
                x.deinit(self.alloc);
                continue;
            }
            if (x.out_off != before) x.moved_ns = now;
            if (until(&next, now, x.moved_ns, ANSWER_PATIENCE_NS)) x.deinit(self.alloc);
        }
        for (self.attaches.items) |*a| {
            if (a.conn < 0 or a.owed() == 0) continue;
            if (!flushOut(a.conn, &a.out, &a.out_off)) {
                a.deinit(self.alloc);
                continue;
            }
            // What was sent makes room for what comes.
            if (a.out_off >= ATTACH_FULL) {
                std.mem.copyForwards(u8, a.out.items, a.out.items[a.out_off..]);
                a.out.items.len -= a.out_off;
                a.out_off = 0;
            }
            if (a.owed() < ATTACH_FULL) {
                a.full_ns = 0;
            } else if (a.full_ns == 0) {
                a.full_ns = now;
                next = @min(next, ATTACH_PATIENCE_NS);
            } else if (until(&next, now, a.full_ns, ATTACH_PATIENCE_NS)) a.deinit(self.alloc);
        }
        return @intCast((next + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }

    /// Whether a pane's next output has no place to go yet.
    fn waitsForAttach(self: *Server, pane_id: u64) bool {
        for (self.attaches.items) |*a| if (a.conn >= 0 and a.pane_id == pane_id and a.owed() >= ATTACH_FULL) return true;
        return false;
    }

    /// Send an answer and close behind it. What the client does not take at
    /// once is sent as it takes it. `ans` is used up.
    fn sendAndClose(self: *Server, conn: sys.fd_t, ans: *Answer) void {
        var x: Sending = .{ .conn = conn, .out = ans.bytes, .moved_ns = nowNs() };
        ans.bytes = .empty;
        if (!flushOut(x.conn, &x.out, &x.out_off) or x.out.items.len == 0) return x.deinit(self.alloc);
        self.sending.append(self.alloc, x) catch return x.deinit(self.alloc);
        var n: usize = 0;
        var bytes: usize = 0;
        for (self.sending.items) |s| if (s.conn >= 0) {
            n += 1;
            bytes += s.out.items.len;
        };
        // The newest stays, however long it is.
        for (self.sending.items[0 .. self.sending.items.len - 1]) |*s| {
            if (n <= MAX_SENDING and bytes <= MAX_SENDING_BYTES) return;
            if (s.conn < 0) continue;
            n -= 1;
            bytes -= s.out.items.len;
            s.deinit(self.alloc);
        }
    }

    // ── requests ─────────────────────────────────────────────────────────────────────────────────────

    const Disposition = enum { close, keep };

    /// Serve one request: a line, or all that came if it has no end.
    fn serve(self: *Server, conn: sys.fd_t, request: []const u8) void {
        // Serving may take descriptors for a moment.
        self.reserve.release();
        defer _ = self.reserve.fill();
        var ans: Answer = .{ .alloc = self.alloc };
        const keep = self.handle(conn, &ans, request) catch |e| failed: {
            ans.json(.{ .ok = false, .@"error" = @errorName(e) });
            break :failed .close;
        };
        if (keep == .close) return self.sendAndClose(conn, &ans);
        ans.bytes.deinit(self.alloc);
    }

    fn handle(self: *Server, conn: sys.fd_t, ans: *Answer, request: []const u8) !Disposition {
        var line = request;
        if (std.mem.indexOfScalar(u8, request, '\n')) |nl| {
            line = std.mem.cutSuffix(u8, request[0..nl], "\r") orelse request[0..nl];
            self.trailing = request[nl + 1 ..];
        } else if (request.len >= MAX_REQUEST) {
            ans.put("{\"ok\":false,\"error\":\"request larger than 8 MiB\"}\n");
            return .close;
        }
        defer self.trailing = &.{};
        if (line.len == 0) return .close;
        if (line[0] == '{') return self.handleJson(conn, ans, line);
        return self.handleLine(conn, ans, line, self.trailing);
    }

    /// The hand-typed line protocol. Answers are unchanged from before the
    /// JSON protocol existed, so existing scripts keep working.
    fn handleLine(self: *Server, conn: sys.fd_t, ans: *Answer, line: []const u8, trailing: []const u8) !Disposition {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const cmd = it.next() orelse return .close;

        if (std.mem.eql(u8, cmd, "list")) {
            try self.writeList(ans);
        } else if (std.mem.eql(u8, cmd, "spawn")) {
            var why: []const u8 = "";
            if (self.spawn(.{}, &why)) |id| {
                ans.json(.{ .ok = true, .pane = id });
            } else ans.json(.{ .ok = false, .@"error" = why });
        } else if (std.mem.eql(u8, cmd, "send")) {
            const id = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
                ans.put("err usage: send <id> <text>\n");
                return .close;
            };
            const text = it.rest(); // the remainder of the line after "send <id> "
            const p = self.findPane(id) orelse {
                ans.put("err no such pane\n");
                return .close;
            };
            if (text.len > 0) _ = p.push(self.alloc, text);
            ans.put("ok\n");
        } else if (std.mem.eql(u8, cmd, "enter")) {
            const id = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
                ans.put("err usage: enter <id>\n");
                return .close;
            };
            const p = self.findPane(id) orelse {
                ans.put("err no such pane\n");
                return .close;
            };
            _ = p.push(self.alloc, "\r");
            ans.put("ok\n");
        } else if (std.mem.eql(u8, cmd, "capture")) {
            const id = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
                ans.put("err usage: capture <id>\n");
                return .close;
            };
            const p = self.findPane(id) orelse {
                ans.put("err no such pane\n");
                return .close;
            };
            try ctl.appendCapture(&ans.bytes, p.spane(), self.alloc, 0, false);
        } else if (std.mem.eql(u8, cmd, "kill")) {
            const id = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
                ans.put("err usage: kill <id>\n");
                return .close;
            };
            ans.put(if (self.killPane(id)) "ok\n" else "err no such pane\n");
        } else if (std.mem.eql(u8, cmd, "attach")) {
            // attach <id> [rows cols] — the connection becomes a raw PTY relay
            // until the client hangs up; the pane (and its shell) outlive it.
            const id = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
                ans.put("err usage: attach <id> [rows cols]\n");
                return .close;
            };
            const p = self.findPane(id) orelse {
                ans.put("err no such pane\n");
                return .close;
            };
            if (!self.makeRoom(0)) {
                ans.put("err ");
                ans.put(self.tooMany());
                ans.put("\n");
                return .close;
            }
            if (it.next()) |rows_s| {
                if (it.next()) |cols_s| {
                    const rows = std.fmt.parseInt(u16, rows_s, 10) catch 0;
                    const cols = std.fmt.parseInt(u16, cols_s, 10) catch 0;
                    if (rows > 1 and cols > 1) self.resizePane(p, rows, cols);
                }
            }
            var a: Attach = .{ .conn = conn, .pane_id = id };
            errdefer a.out.deinit(self.alloc);
            try appendSnapshot(&a.out, p.handle, self.alloc);
            // Keystrokes that raced in behind the attach line belong to the pane.
            if (trailing.len > 0) _ = p.push(self.alloc, trailing);
            try self.attaches.append(self.alloc, a);
            return .keep;
        } else {
            ans.put("err unknown command\n");
        }
        return .close;
    }

    fn handleJson(self: *Server, conn: sys.fd_t, ans: *Answer, line: []const u8) !Disposition {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch {
            ans.put("{\"ok\":false,\"error\":\"bad json\"}\n");
            return .close;
        };
        defer parsed.deinit();
        const v = parsed.value;
        if (v != .object) {
            ans.put("{\"ok\":false,\"error\":\"expected object\"}\n");
            return .close;
        }
        if (jsonStr(v, "verb")) |verb| return self.handleRunner(conn, ans, v, verb);
        if (jsonStr(v, "cmd")) |cmd| return self.handleCmd(conn, ans, v, cmd);
        ans.put("{\"ok\":false,\"error\":\"missing cmd or verb\"}\n");
        return .close;
    }

    /// The JSON control protocol (shared vocabulary with ctl.zig).
    fn handleCmd(self: *Server, conn: sys.fd_t, ans: *Answer, v: std.json.Value, cmd: []const u8) !Disposition {
        // A pane is addressed by id, or — for every command but spawn, where
        // `name` names the NEW pane — by its designation in `name`. A name
        // survives a server restart renumbering the panes; an id does not.
        const pane_id: u64 = if (jsonInt(v, "pane")) |n|
            @intCast(@max(n, 0))
        else if (!std.mem.eql(u8, cmd, "spawn"))
            (if (jsonStr(v, "name")) |n| self.paneIdNamed(n) else 0)
        else
            0;

        if (std.mem.eql(u8, cmd, "list")) {
            try self.writeList(ans);
        } else if (std.mem.eql(u8, cmd, "view")) {
            return self.openViewer(conn, ans, v, pane_id);
        } else if (std.mem.eql(u8, cmd, "spawn")) {
            var why: []const u8 = "";
            var env: [][:0]u8 = &.{};
            if (v == .object) if (v.object.get("env")) |e| if (e != .null) {
                env = parseSpawnEnv(self.alloc, e, &why) orelse {
                    ans.json(.{ .ok = false, .@"error" = why });
                    return .close;
                };
            };
            defer {
                freeSpawnEnv(self.alloc, env);
                if (env.len > 0) self.alloc.free(env);
            }
            var argv: [][:0]u8 = &.{};
            if (v.object.get("argv")) |a| if (a != .null) {
                argv = parseSpawnArgv(self.alloc, a, &why) orelse {
                    ans.json(.{ .ok = false, .@"error" = why });
                    return .close;
                };
            };
            defer {
                freeSpawnEnv(self.alloc, argv);
                if (argv.len > 0) self.alloc.free(argv);
            }
            const o = SpawnOpts{
                .rows = clampDim(jsonInt(v, "rows"), 40),
                .cols = clampDim(jsonInt(v, "cols"), 120),
                .cwd = jsonStr(v, "cwd"),
                .name = jsonStr(v, "name"),
                .run = jsonStr(v, "run"),
                .env = env,
                .argv = argv,
            };
            if (self.spawn(o, &why)) |id| {
                // `exec` tells a client the program was started as the pane's
                // own process; a server without argv support never says it.
                if (argv.len > 0) {
                    ans.json(.{ .ok = true, .pane = id, .exec = true });
                } else ans.json(.{ .ok = true, .pane = id });
            } else ans.json(.{ .ok = false, .@"error" = why });
        } else if (std.mem.eql(u8, cmd, "send")) {
            const p = self.findPane(pane_id) orelse {
                ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
                return .close;
            };
            if (p.hup) {
                ans.put("{\"ok\":false,\"error\":\"pane has exited\"}\n");
                return .close;
            }
            if (!self.mayWait()) {
                ans.json(.{ .ok = false, .@"error" = busy_now });
                return .close;
            }
            const text = jsonStr(v, "text") orelse "";
            const payload = try self.alloc.dupe(u8, text);
            errdefer self.alloc.free(payload);
            try self.submits.append(self.alloc, .{
                .pane_id = p.id,
                .conn = conn,
                .proto = .cmd,
                .payload = payload,
                .paste = jsonBool(v, "paste") orelse false,
                .enter = jsonBool(v, "enter") orelse false,
            });
            // Answered from advanceSubmits once the text (and any CR) is typed.
            self.advanceSubmits(nowNs());
            return .keep;
        } else if (std.mem.eql(u8, cmd, "enter")) {
            const p = self.findPane(pane_id) orelse {
                ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
                return .close;
            };
            _ = p.push(self.alloc, "\r");
            ans.put("{\"ok\":true}\n");
        } else if (std.mem.eql(u8, cmd, "capture")) {
            const p = self.findPane(pane_id) orelse {
                ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
                return .close;
            };
            const lines: usize = @intCast(@max(jsonInt(v, "lines") orelse 0, 0));
            try ctl.appendCapture(&ans.bytes, p.spane(), self.alloc, lines, jsonBool(v, "escapes") orelse false);
        } else if (std.mem.eql(u8, cmd, "kill")) {
            ans.put(if (self.killPane(pane_id)) "{\"ok\":true}\n" else "{\"ok\":false,\"error\":\"no such pane\"}\n");
        } else if (std.mem.eql(u8, cmd, "title")) {
            const p = self.findPane(pane_id) orelse {
                ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
                return .close;
            };
            const t = jsonStr(v, "title") orelse "";
            if (!validName(t)) {
                ans.put("{\"ok\":false,\"error\":\"title must be 1-64 characters of [A-Za-z0-9._@-] and not start with 'pid:'\"}\n");
                return .close;
            }
            if (self.nameTaken(t, p.id)) {
                ans.put("{\"ok\":false,\"error\":\"that name is already a designation here\"}\n");
                return .close;
            }
            const copy = try self.alloc.dupe(u8, t);
            if (p.name) |old| self.alloc.free(old);
            p.name = copy;
            ans.put("{\"ok\":true}\n");
        } else if (std.mem.eql(u8, cmd, "resize")) {
            const p = self.findPane(pane_id) orelse {
                ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
                return .close;
            };
            const rows = clampDim(jsonInt(v, "rows"), 0);
            const cols = clampDim(jsonInt(v, "cols"), 0);
            if (rows < 2 or cols < 2) {
                ans.put("{\"ok\":false,\"error\":\"rows and cols must be 2..1000\"}\n");
                return .close;
            }
            // Through resizePane, so every viewer is resynced at the new size.
            self.resizePane(p, rows, cols);
            ans.put("{\"ok\":true}\n");
        } else {
            ans.put("{\"ok\":false,\"error\":\"unknown cmd\"}\n");
        }
        return .close;
    }

    /// baton's runner contract (src/runner/contract.rs).
    fn handleRunner(self: *Server, conn: sys.fd_t, ans: *Answer, v: std.json.Value, verb_raw: []const u8) !Disposition {
        var vb: [32]u8 = undefined;
        const verb = std.ascii.lowerString(vb[0..@min(verb_raw.len, vb.len)], verb_raw[0..@min(verb_raw.len, vb.len)]);

        if (std.mem.eql(u8, verb, "hello")) {
            ans.json(.{
                .ok = true,
                .runner = RUNNER_NAME,
                .pid = @as(i64, self.pid),
                .version = CONTRACT_VERSION,
                // No transcript here, so no `observe_consumption`; no dispatch
                // (see the file header). Declared, never assumed.
                .capabilities = [_][]const u8{ "list", "send", "status", "stop" },
            });
        } else if (std.mem.eql(u8, verb, "status")) {
            var busy: usize = 0;
            for (self.panes.items) |*p| {
                var cb: [64]u8 = undefined;
                if (!p.hup and isAgentProc(p.foregroundPgid(), procComm(p.foregroundPgid(), &cb) orelse "", self.agent_env)) busy += 1;
            }
            ans.json(.{ .ok = true, .busy = busy, .sessions = self.panes.items.len });
        } else if (std.mem.eql(u8, verb, "list")) {
            try self.writeSessions(ans);
        } else if (std.mem.eql(u8, verb, "send")) {
            const to = jsonStr(v, "to") orelse "";
            const p = self.resolveAddress(to) orelse {
                const why = try std.fmt.allocPrint(self.alloc, "no session called '{s}' is hosted here", .{to});
                defer self.alloc.free(why);
                ans.json(.{ .ok = false, .receipt = "failed", .@"error" = why, .door = "zterm" });
                return .close;
            };
            var door_buf: [96]u8 = undefined;
            const door = self.doorOf(p, &door_buf);
            var db: [32]u8 = undefined;
            const desig = p.designation(&db);
            if (p.hup or !p.alive()) {
                const why = try std.fmt.allocPrint(self.alloc, "session '{s}' is not accepting input (its shell has exited)", .{desig});
                defer self.alloc.free(why);
                ans.json(.{ .ok = false, .receipt = "failed", .@"error" = why, .door = door });
                return .close;
            }
            var cb: [64]u8 = undefined;
            const fg_pid = p.foregroundPgid();
            const fg = procComm(fg_pid, &cb) orelse "";
            if (!isAgentProc(fg_pid, fg, self.agent_env)) {
                // The contract's hard rule: a failure never falls through to
                // shell input. A pane at a prompt is not an agent.
                const why = try std.fmt.allocPrint(self.alloc, "session '{s}' is not accepting input (no agent in the foreground; '{s}' is)", .{ desig, if (fg.len > 0) fg else "unknown" });
                defer self.alloc.free(why);
                ans.json(.{ .ok = false, .receipt = "failed", .@"error" = why, .door = door });
                return .close;
            }
            if (!self.mayWait()) {
                ans.json(.{ .ok = false, .receipt = "failed", .@"error" = busy_now, .door = door });
                return .close;
            }
            const formatted = try formatInjection(self.alloc, jsonStr(v, "from_node") orelse "", jsonStr(v, "from_agent") orelse "", jsonStr(v, "text") orelse "");
            defer self.alloc.free(formatted);
            const payload = try scrubForPaste(self.alloc, formatted);
            errdefer self.alloc.free(payload);
            try self.submits.append(self.alloc, .{
                .pane_id = p.id,
                .conn = conn,
                .proto = .runner,
                .payload = payload,
                .paste = true,
                .enter = true,
                .agent = fg_pid,
            });
            self.advanceSubmits(nowNs());
            return .keep;
        } else if (std.mem.eql(u8, verb, "stop")) {
            const to = jsonStr(v, "to") orelse "";
            const p = self.resolveAddress(to) orelse {
                const why = try std.fmt.allocPrint(self.alloc, "no session called '{s}'", .{to});
                defer self.alloc.free(why);
                ans.json(.{ .ok = false, .@"error" = why });
                return .close;
            };
            _ = self.killPane(p.id);
            ans.json(.{ .ok = true, .stopped = to });
        } else {
            const why = try std.fmt.allocPrint(self.alloc, "unknown verb '{s}' — the zterm runner speaks version {d} (hello, list, send, status, stop)", .{ verb_raw, CONTRACT_VERSION });
            defer self.alloc.free(why);
            ans.json(.{ .ok = false, .@"error" = why });
        }
        return .close;
    }

    fn resolveAddress(self: *Server, address: []const u8) ?*Pane {
        if (address.len == 0) return null;
        for (self.panes.items) |*p| {
            var db: [32]u8 = undefined;
            if (answersTo(p.designation(&db), self.sessionPid(p), address)) return p;
        }
        return null;
    }

    /// The process a session IS: the agent when one holds the foreground,
    /// else the pane's shell.
    fn sessionPid(self: *Server, p: *const Pane) i64 {
        var cb: [64]u8 = undefined;
        const fg = p.foregroundPgid();
        if (fg > 0 and isAgentProc(fg, procComm(fg, &cb) orelse "", self.agent_env)) return fg;
        return p.childPid();
    }

    fn doorOf(self: *Server, p: *const Pane, buf: []u8) []const u8 {
        _ = self;
        const sp = p.spane();
        const tty = if (sp.pty) |*pt| pt.getSlavePath() else "";
        return std.fmt.bufPrint(buf, "zterm pane {d} ({s})", .{ p.id, tty }) catch "zterm";
    }

    // ── viewers (docs/VIEW-PROTOCOL.md) ──────────────────────────────────────────────────────────────

    fn viewerCount(self: *Server, pane_id: u64) usize {
        var n: usize = 0;
        for (self.viewers.items) |v| {
            if (v.conn >= 0 and v.pane_id == pane_id and !v.watch) n += 1;
        }
        for (self.attaches.items) |a| {
            if (a.conn >= 0 and a.pane_id == pane_id) n += 1;
        }
        return n;
    }

    fn hasRawAttach(self: *Server, pane_id: u64) bool {
        for (self.attaches.items) |a| if (a.conn >= 0 and a.pane_id == pane_id) return true;
        return false;
    }

    fn openViewer(self: *Server, conn: sys.fd_t, ans: *Answer, v: std.json.Value, pane_id: u64) !Disposition {
        const p = self.findPane(pane_id) orelse {
            ans.put("{\"t\":\"error\",\"error\":\"no such pane\"}\n");
            return .close;
        };
        if (!self.makeRoom(0)) {
            ans.json(.{ .t = "error", .@"error" = self.tooMany() });
            return .close;
        }
        const watch = jsonBool(v, "watch") orelse false;
        const rows = clampDim(jsonInt(v, "rows"), 0);
        const cols = clampDim(jsonInt(v, "cols"), 0);
        if (!watch and rows >= 2 and cols >= 2) self.resizePane(p, rows, cols);
        try self.viewers.append(self.alloc, .{ .conn = conn, .pane_id = p.id, .watch = watch });
        const vw = &self.viewers.items[self.viewers.items.len - 1];
        // hello carries the theme: the colours every palette index and
        // "default" resolve to — the same theme zterm answers OSC 10/11 from.
        {
            var aw: std.Io.Writer.Allocating = .fromArrayList(self.alloc, &vw.out);
            defer vw.out = aw.toArrayList();
            var s: std.json.Stringify = .{ .writer = &aw.writer };
            view.writeHello(&s, p.id, &config.active_theme) catch {};
            aw.writer.writeByte('\n') catch {};
        }
        // Anything the client sent right behind its request is its first input.
        if (self.trailing.len > 0) self.viewerInput(vw, self.trailing);
        return .keep;
    }

    /// Resize a pane and resync everyone viewing it: the grid has new
    /// dimensions, so only a full frame describes it.
    fn resizePane(self: *Server, p: *Pane, rows: u16, cols: u16) void {
        _ = capi.zterm_resize(p.handle, rows, cols);
        // The resize marks every row dirty. Every viewer of the pane gets a
        // full frame, which carries those rows; left set, they would be
        // folded into the frame after it (at the pane's next output) and
        // re-sent though nothing in them changed.
        p.spane().terminal.clearDirty();
        p.noteInput(); // a window being dragged wants its frames now
        for (self.viewers.items) |*v| {
            if (v.conn < 0 or v.pane_id != p.id) continue;
            v.full = true;
            v.changed = true;
        }
    }

    fn paneHungUp(self: *Server, p: *Pane) void {
        if (!p.hup) p.hup_ms = @import("terminal.zig").monotonicMs();
        p.hup = true;
        // Its viewers are owed a last frame and an `exit`.
        for (self.viewers.items) |*v| {
            if (v.conn >= 0 and v.pane_id == p.id) v.changed = true;
        }
    }

    /// After a pane's output was fed to its emulator: fold the rows it
    /// dirtied into every viewer's own dirty set, hand out bell and
    /// clipboard events, then clear the emulator's flags. The server is the
    /// only consumer of those flags in a headless pool.
    fn notePaneOutput(self: *Server, p: *Pane) void {
        const t = &p.spane().terminal;
        const bells = t.bell_pending;
        t.bell_pending = 0;
        const marks_touched = t.takeMarksTouched();
        const clip = t.pendingClipboard();
        const rows = t.getCurrentGrid().rows;
        for (self.viewers.items) |*v| {
            if (v.conn < 0 or v.pane_id != p.id) continue;
            v.changed = true;
            if (v.dirty.capacity() != rows) {
                v.dirty.resize(self.alloc, rows, false) catch {};
                v.full = true;
            }
            if (!v.full) {
                var r: u16 = 0;
                while (r < rows) : (r += 1) if (t.isDirty(r)) v.dirty.set(r);
            }
            if (marks_touched) |line| v.marks_from = if (v.marks_from) |cur| @min(cur, line) else line;
            if (bells > 0) self.viewerEvent(v, .{ .t = "bell", .pane = p.id });
            if (clipboardEventB64(clip)) |b64| self.viewerEvent(v, .{ .t = "clipboard", .pane = p.id, .b64 = b64 });
        }
        t.clearClipboard();
        t.clearDirty();
    }

    /// What a viewer's `clipboard` event carries for an OSC 52 write
    /// ("Pc;Pd"): Pd, the base64 the application wrote, which a client hands
    /// to its own terminal's OSC 52 as is. Null when Pd is empty or is not
    /// base64 text: a client writes it inside an OSC string, where any other
    /// byte could end that string and inject a sequence into its terminal.
    fn clipboardEventB64(payload: []const u8) ?[]const u8 {
        const semi = std.mem.indexOfScalar(u8, payload, ';') orelse return null;
        const pd = payload[semi + 1 ..];
        if (pd.len == 0) return null;
        for (pd) |ch| switch (ch) {
            'A'...'Z', 'a'...'z', '0'...'9', '+', '/', '=' => {},
            else => return null,
        };
        return pd;
    }

    /// Queue one small JSON message for a viewer. If events pile up past the
    /// cap while the client is not reading, the unsent backlog is discarded
    /// (keeping any message already partly written, so lines stay whole) and
    /// the client is resynced with a full frame.
    fn viewerEvent(self: *Server, v: *Viewer, value: anytype) void {
        if (v.out.items.len - v.out_off > VIEW_OUT_CAP) {
            const keep_to = if (v.out_off == 0) 0 else blk: {
                const nl = std.mem.indexOfScalarPos(u8, v.out.items, v.out_off - 1, '\n') orelse v.out.items.len - 1;
                break :blk nl + 1;
            };
            v.out.items.len = keep_to;
            v.full = true;
            v.changed = true;
            v.marks_from = std.math.minInt(i64);
        }
        var aw: std.Io.Writer.Allocating = .fromArrayList(self.alloc, &v.out);
        defer v.out = aw.toArrayList();
        std.json.Stringify.value(value, .{}, &aw.writer) catch return;
        aw.writer.writeByte('\n') catch return;
    }

    /// Flush every viewer, and build the frames that are due for those that
    /// have caught up. Returns in how many ms the loop must come back for a
    /// frame being held (pacing, a synchronized update, a pane not yet
    /// reaped), or null when nothing is held.
    ///
    /// Pacing: a viewer gets at most one frame per `frame_ms`. The first
    /// change after a quiet spell goes out at once (a keystroke's echo is
    /// never delayed); changes inside the interval fold into the next frame.
    /// A frame holds the pane's state when it is built, so nothing is lost —
    /// only intermediate states nobody could have seen at display rate.
    fn pumpViewers(self: *Server) ?i64 {
        var wake: ?i64 = null;
        const soon = struct {
            fn f(w: *?i64, ms: i64) void {
                w.* = if (w.*) |cur| @min(cur, ms) else ms;
            }
        }.f;
        const now = @import("terminal.zig").monotonicMs();
        for (self.viewers.items) |*v| {
            if (v.conn < 0) continue;
            if (!flushOut(v.conn, &v.out, &v.out_off)) {
                v.deinit(self.alloc);
                continue;
            }
            if (v.pending()) continue; // still catching up: the next frame waits
            if (v.closing) {
                v.deinit(self.alloc);
                continue;
            }
            if (v.exit_sent) continue;
            const p = self.findPane(v.pane_id) orelse continue;
            // A hung-up pane is revisited until its exit has been reported.
            if (!(v.full or v.changed) and !p.hup) continue;
            const t = &p.spane().terminal;
            // Never a frame from inside an application's synchronized update
            // (DEC 2026) — unless it has run past 250ms, when the app is
            // presumed stuck and the screen is shown as it stands.
            if (t.modes.synchronized and now - t.sync_began_ms < 250) {
                soon(&wake, 20);
                continue;
            }
            const since = now - v.last_frame_ms;
            // The first frame after input is never held (without this, pacing
            // added the whole interval to every key typed within 8 ms of the
            // previous frame). Only the first: a 50 ms unpaced window let a
            // command that floods on Enter send a frame per PTY read — ~300
            // frames in 50 ms once the emulator got faster (bench/runs).
            const answering_input = v.answered_input != p.input_seq;
            if ((v.changed or v.full) and v.last_frame_ms != 0 and since < self.frame_ms and !answering_input) {
                soon(&wake, self.frame_ms - since);
                continue;
            }
            // The hangup comes before the child is reaped: the exit status
            // exists only once `isAlive` has reaped it. Wait for that (the
            // last frame goes out meanwhile) — up to 2s, after which a child
            // that closed its terminal but kept running is reported with no
            // status rather than a made-up one.
            const reaped = p.hup and !p.alive();
            const gave_up = p.hup and now - p.hup_ms > 2000;
            if (p.hup and !reaped and !gave_up) soon(&wake, 20);
            if (v.changed or v.full or !p.hup) {
                self.writeFrame(v, p) catch {};
                v.last_frame_ms = now;
                v.answered_input = p.input_seq;
            }
            if ((reaped or gave_up) and !v.exit_sent) {
                const st = if (reaped) p.spane().exitStatus() else null;
                self.viewerEvent(v, .{
                    .t = "exit",
                    .pane = p.id,
                    .code = if (st) |x| @as(?i64, x.code) else null,
                    .signal = if (st) |x| @as(?i64, x.signal) else null,
                });
                v.exit_sent = true;
            }
            if (!flushOut(v.conn, &v.out, &v.out_off)) v.deinit(self.alloc);
        }
        return wake;
    }

    fn writeFrame(self: *Server, v: *Viewer, p: *Pane) !void {
        const t = &p.spane().terminal;
        const rows = t.getCurrentGrid().rows;
        if (v.dirty.capacity() != rows) {
            try v.dirty.resize(self.alloc, rows, false);
            v.full = true;
        }
        v.seq += 1;
        var aw: std.Io.Writer.Allocating = .fromArrayList(self.alloc, &v.out);
        defer v.out = aw.toArrayList();
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        // Marks go out ahead of the frame that shows their lines. Never below
        // the oldest primary line held: nothing is there to replace.
        if (v.marks_from) |from| {
            const oldest = t.primaryEpoch() - @as(i64, @intCast(t.scrollback.len));
            try view.writeMarks(&s, t, p.id, @max(from, oldest));
            try aw.writer.writeByte('\n');
            s = .{ .writer = &aw.writer };
            v.marks_from = null;
        }
        try view.writeFrame(&s, t, .{ .pane = p.id, .seq = v.seq, .full = v.full, .dirty = &v.dirty }, self.alloc);
        try aw.writer.writeByte('\n');
        v.dirty.setRangeValue(.{ .start = 0, .end = v.dirty.capacity() }, false);
        v.full = false;
        v.changed = false;
    }

    /// Bytes from a viewer: split into lines, act on each complete one.
    fn viewerInput(self: *Server, v: *Viewer, bytes: []const u8) void {
        v.inbuf.appendSlice(self.alloc, bytes) catch {
            v.deinit(self.alloc);
            return;
        };
        while (std.mem.indexOfScalar(u8, v.inbuf.items, '\n')) |nl| {
            self.viewerLine(v, v.inbuf.items[0..nl]);
            if (v.conn < 0) return;
            const rest = v.inbuf.items.len - (nl + 1);
            std.mem.copyForwards(u8, v.inbuf.items[0..rest], v.inbuf.items[nl + 1 ..]);
            v.inbuf.items.len = rest;
        }
        if (v.inbuf.items.len > VIEW_IN_CAP) v.deinit(self.alloc); // a line that never ends
    }

    fn viewerLine(self: *Server, v: *Viewer, line: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return;
        defer parsed.deinit();
        const m = parsed.value;
        if (m != .object) return;
        const p = self.findPane(v.pane_id) orelse return;

        if (m.object.get("resize")) |r| {
            if (r != .object or v.watch) return;
            const rows = clampDim(jsonInt(r, "rows"), 0);
            const cols = clampDim(jsonInt(r, "cols"), 0);
            if (rows >= 2 and cols >= 2) self.resizePane(p, rows, cols);
            return;
        }
        if (m.object.get("history")) |h| {
            if (h != .object) return;
            const from = jsonInt(h, "from") orelse return;
            const count: usize = @intCast(std.math.clamp(jsonInt(h, "count") orelse 0, 0, 5000));
            var aw: std.Io.Writer.Allocating = .fromArrayList(self.alloc, &v.out);
            defer v.out = aw.toArrayList();
            var s: std.json.Stringify = .{ .writer = &aw.writer };
            view.writeHistory(&s, &p.spane().terminal, p.id, from, count, self.alloc) catch return;
            aw.writer.writeByte('\n') catch return;
            return;
        }
        if (v.watch) return; // a watcher sends nothing to the pane
        if (p.hup) return; // input to a finished pane goes nowhere
        p.noteInput();
        if (jsonBool(m, "focus")) |focused| {
            p.focused = focused;
            if (p.spane().terminal.modes.focus_events) {
                const seq: []const u8 = if (focused) "\x1b[I" else "\x1b[O";
                _ = p.push(self.alloc, seq);
            }
            return;
        }
        const kind = jsonStr(m, "input") orelse return;
        if (std.mem.eql(u8, kind, "text")) {
            const data = jsonStr(m, "data") orelse return;
            if (data.len > 0) _ = p.push(self.alloc, data);
        } else if (std.mem.eql(u8, kind, "bytes")) {
            const b64 = jsonStr(m, "b64") orelse return;
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(b64) catch return;
            const buf = self.alloc.alloc(u8, n) catch return;
            defer self.alloc.free(buf);
            dec.decode(buf, b64) catch return;
            if (n > 0) _ = p.push(self.alloc, buf[0..n]);
        } else if (std.mem.eql(u8, kind, "paste")) {
            const data = jsonStr(m, "data") orelse return;
            var clean: std.ArrayList(u8) = .empty;
            defer clean.deinit(self.alloc);
            const text = view.stripPasteEnd(data, &clean, self.alloc) catch return;
            if (text.len > 0) p.paste(self.alloc, text);
        } else if (std.mem.eql(u8, kind, "mouse")) {
            const what = jsonStr(m, "kind") orelse return;
            const k: c_int = if (std.mem.eql(u8, what, "press")) 0 else if (std.mem.eql(u8, what, "release")) 1 else if (std.mem.eql(u8, what, "motion")) 2 else return;
            const x = std.math.cast(u16, jsonInt(m, "x") orelse return) orelse return;
            const y = std.math.cast(u16, jsonInt(m, "y") orelse return) orelse return;
            const button = jsonInt(m, "button") orelse 0;
            if (!capi.validMouseButton(button)) return;
            const mods = std.math.cast(c_int, jsonInt(m, "mods") orelse 0) orelse return;
            if (p.takesInput()) _ = capi.zterm_mouse(p.handle, k, @intCast(button), y, x, mods);
        }
    }

    // ── list / sessions ──────────────────────────────────────────────────────────────────────────────

    /// The pane list for the control protocol: ctl.zig's fields plus what a
    /// headless pool knows and a driver needs (name, tty, liveness, exit).
    fn writeList(self: *Server, ans: *Answer) !void {
        const PaneInfo = struct {
            pane: u64,
            window: u64,
            active: bool,
            rows: u16,
            cols: u16,
            pid: i64,
            cwd: []const u8,
            name: ?[]const u8,
            title: []const u8,
            tty: []const u8,
            alive: bool,
            exit_code: ?i64,
            exit_signal: ?i64,
            foreground: []const u8,
            /// Clients drawing this pane now (view connections + raw
            /// attaches). A front end reattaching after a restart takes a
            /// named pane only when this is 0, so two windows never share one.
            viewers: usize,
        };
        var infos: std.ArrayList(PaneInfo) = .empty;
        defer infos.deinit(self.alloc);
        // Per-row scratch that must outlive the loop until serialization.
        const Scratch = struct { cwd: [std.fs.max_path_bytes]u8, title: [256]u8, fg: [64]u8 };
        const scratch = try self.alloc.alloc(Scratch, self.panes.items.len);
        defer self.alloc.free(scratch);

        for (self.panes.items, 0..) |*p, i| {
            var rows: u16 = 0;
            var cols: u16 = 0;
            capi.zterm_grid_size(p.handle, &rows, &cols);
            const sp = p.spane();
            const alive = p.alive();
            const st = if (!alive) sp.exitStatus() else null;
            const child = p.childPid();
            const cwd = procCwd(child, &scratch[i].cwd) orelse sp.cwd[0..sp.cwd_len];
            const tlen = capi.zterm_title(p.handle, &scratch[i].title, scratch[i].title.len);
            const fg = if (alive and !p.hup) procComm(p.foregroundPgid(), &scratch[i].fg) orelse "" else "";
            try infos.append(self.alloc, .{
                .pane = p.id,
                .window = p.id,
                .active = false,
                .rows = rows,
                .cols = cols,
                .pid = child,
                .cwd = cwd,
                .name = p.name,
                .title = scratch[i].title[0..@min(tlen, scratch[i].title.len)],
                .tty = if (sp.pty) |*pt| pt.getSlavePath() else "",
                .alive = alive,
                .exit_code = if (st) |s| s.code else null,
                .exit_signal = if (st) |s| s.signal else null,
                .foreground = fg,
                .viewers = self.viewerCount(p.id),
            });
        }
        ans.json(infos.items);
    }

    /// The runner contract's `list`: one session per pane, identified by its
    /// process GENERATION, never by pane number alone (pane numbers are
    /// reused; a designation can outlive a process).
    fn writeSessions(self: *Server, ans: *Answer) !void {
        const Row = struct {
            designation: []const u8,
            generation: []const u8,
            pid: i64,
            cwd: []const u8,
            harness: []const u8,
            state: []const u8,
            addressable: bool,
            observes_consumption: bool,
            door: []const u8,
        };
        const Scratch = struct {
            desig: [72]u8,
            gen: [96]u8,
            cwd: [std.fs.max_path_bytes]u8,
            fg: [64]u8,
            state: [96]u8,
            door: [96]u8,
        };
        const scratch = try self.alloc.alloc(Scratch, self.panes.items.len);
        defer self.alloc.free(scratch);
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.alloc);

        for (self.panes.items, 0..) |*p, i| {
            const s = &scratch[i];
            const sp = p.spane();
            const alive = !p.hup and p.alive();
            const child = p.childPid();
            const fg_pid = if (alive) p.foregroundPgid() else 0;
            const fg = if (alive) procComm(fg_pid, &s.fg) orelse "" else "";
            const agent = alive and isAgentProc(fg_pid, fg, self.agent_env);
            const pid: i64 = if (agent) fg_pid else child;
            const state: []const u8 = if (agent)
                "live"
            else if (alive)
                std.fmt.bufPrint(&s.state, "shell (no agent in the foreground: {s})", .{if (fg.len > 0) fg else "unknown"}) catch "shell"
            else if (sp.exitStatus()) |st|
                (std.fmt.bufPrint(&s.state, "exited (code {d}, signal {d})", .{ st.code, st.signal }) catch "exited")
            else
                "exited";
            try rows.append(self.alloc, .{
                .designation = p.designation(&s.desig),
                .generation = std.fmt.bufPrint(&s.gen, "zterm:{d}:{d}:{d}", .{ self.pid, p.id, pid }) catch "",
                .pid = pid,
                .cwd = procCwd(if (agent) fg_pid else child, &s.cwd) orelse sp.cwd[0..sp.cwd_len],
                .harness = if (agent) fg else if (alive) "shell" else "none",
                .state = state,
                .addressable = agent,
                .observes_consumption = false,
                .door = self.doorOf(p, &s.door),
            });
        }
        ans.json(.{ .ok = true, .runner = RUNNER_NAME, .sessions = rows.items });
    }

    // ── deferred submits ─────────────────────────────────────────────────────────────────────────────

    fn screenNorm(self: *Server, p: *Pane) ![]u8 {
        const term = &p.spane().terminal;
        const grid = term.getCurrentGrid();
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(self.alloc);
        var last = @import("terminal.zig").Cell.default;
        var r: u16 = 0;
        while (r < grid.rows) : (r += 1) try ctl.appendRow(&raw, self.alloc, grid.rowSlice(r), false, &last);
        return normalizeWs(self.alloc, raw.items);
    }

    /// Answer a submit's requester and release it. The entry is marked done
    /// (conn = -2); `dropFinishedSubmits` removes it.
    fn finishSubmit(self: *Server, s: *Submit, ok: bool, detail: []const u8) void {
        if (s.conn == -2) return;
        // The sender is told below; the log keeps it for a sender that has
        // already hung up. Never the text: it is not the log's to hold.
        if (!ok and s.proto == .runner)
            std.debug.print("zterm server: a message for pane {d} was not delivered: {s}\n", .{ s.pane_id, detail });
        var ans: Answer = .{ .alloc = self.alloc };
        switch (s.proto) {
            .runner => if (ok) ans.json(.{
                .ok = true,
                .receipt = "written",
                .bytes = s.written,
                .detail = detail,
            }) else {
                var door_buf: [96]u8 = undefined;
                const door = if (self.findPane(s.pane_id)) |p| self.doorOf(p, &door_buf) else "zterm";
                ans.json(.{ .ok = false, .receipt = "failed", .@"error" = detail, .door = door });
            },
            .cmd => if (ok)
                ans.json(.{ .ok = true, .bytes = s.written, .entered = s.enter })
            else
                ans.json(.{ .ok = false, .@"error" = detail }),
        }
        self.sendAndClose(s.conn, &ans);
        self.alloc.free(s.payload);
        if (s.before.len > 0) self.alloc.free(s.before);
        if (s.tail.len > 0) self.alloc.free(s.tail);
        s.payload = &.{};
        s.before = &.{};
        s.tail = &.{};
        s.conn = -2;
    }

    fn dropFinishedSubmits(self: *Server) void {
        var i: usize = 0;
        while (i < self.submits.items.len) {
            if (self.submits.items[i].conn == -2) {
                _ = self.submits.orderedRemove(i);
            } else i += 1;
        }
    }

    /// Drive every pane's HEAD submit one step. Per pane the queue is strictly
    /// ordered: a second message is not pasted until the first one's CR is
    /// written, or one CR would submit both.
    fn advanceSubmits(self: *Server, now: u64) void {
        for (self.submits.items, 0..) |*s, i| {
            if (s.conn == -2) continue;
            var head = true;
            for (self.submits.items[0..i]) |prev| {
                if (prev.conn != -2 and prev.pane_id == s.pane_id) {
                    head = false;
                    break;
                }
            }
            if (!head) continue;
            self.stepSubmit(s, now);
        }
        self.dropFinishedSubmits();
    }

    /// Whether the process a runner send was accepted for still holds the
    /// pane's terminal. Always true for a control `send`.
    fn recipientPresent(self: *Server, s: *const Submit, p: *const Pane) bool {
        if (s.agent == 0) return true;
        if (p.foregroundPgid() != s.agent) return false;
        var cb: [64]u8 = undefined;
        return isAgentProc(s.agent, procComm(s.agent, &cb) orelse "", self.agent_env);
    }

    /// Take back what the agent has not read, and close the bracket for an
    /// agent still there, then tell the sender. Input the terminal keeps
    /// would be read by the shell once the agent exits.
    fn takeBack(self: *Server, s: *Submit, p: *Pane, why: []const u8) void {
        // Once the paste has shown, or the CR was given, all of the paste was
        // read: what is unread since is somebody else's typing.
        if (s.state == .entering) {
            p.takeOut(s.end - 1);
        } else if (s.state != .queued and !s.landed) {
            p.dropInput(self.alloc);
            p.in.clearRetainingCapacity();
            p.in_taken = p.in_given;
            if (p.spane().pty) |*pt| pt.discardInput();
        }
        if (s.bracket_open and self.recipientPresent(s, p)) _ = p.push(self.alloc, PASTE_END);
        self.finishSubmit(s, false, why);
    }

    const GONE = "the agent this message was for has left the terminal; NOT submitted";
    const DEAF = "the agent is not reading its terminal; the message was taken back, NOT submitted";

    /// Type a runner's message to an agent. Every byte written to a terminal
    /// is read by whoever reads next, so an agent that exits first leaves its
    /// message to the shell, where each newline runs a line. Each step is
    /// therefore taken only on evidence that the agent itself is reading:
    ///
    ///   queued  the agent holds a raw terminal with nothing unread. A probe
    ///           goes first: a focus report if it asked for those, which a
    ///           shell's line editor ignores, else the paste's own opening.
    ///   probed  the agent read the probe, so it is reading now: the text
    ///           follows at once.
    ///   pasted  the agent read all of it, and the paste shows or the settle
    ///           ceiling passed: CR.
    ///
    /// Anything else ends with the unread part taken back and a `failed`
    /// receipt. What stays possible is an agent dying in the instant between
    /// reading the probe and reading the text.
    fn stepAgentSubmit(self: *Server, s: *Submit, p: *Pane, now: u64) void {
        // An agent may leave because of the message: it was submitted.
        if (s.state == .entering and p.in_taken >= s.end) return self.entered(s, p);
        if (now < s.next_check) return;
        s.next_check = now + INPUT_CHECK_NS;
        const pane = p.spane();
        if (!self.recipientPresent(s, p)) {
            if (s.state == .queued)
                return self.finishSubmit(s, false, "the agent this message was for has left the terminal; nothing was typed");
            return self.takeBack(s, p, GONE);
        }
        const pt = if (pane.pty) |*x| x else return self.finishSubmit(s, false, GONE);
        var input = pt.inputState() orelse
            return self.takeBack(s, p, "the pane's terminal cannot be examined; NOT submitted");
        input.unread += p.owed();
        // An agent on its way out puts the terminal back in line mode, where
        // `unread` no longer counts what it left behind.
        if (!input.raw and s.state != .queued) return self.takeBack(s, p, GONE);
        switch (s.state) {
            .queued => {
                // An agent told to quit by the message before this one is
                // given time to be gone.
                if (now < p.submitted_ns +| AFTER_SUBMIT_NS) return;
                if (!input.raw)
                    return self.finishSubmit(s, false, "the agent is not at its composer (the terminal is in line mode); nothing was typed");
                if (s.deadline == 0) s.deadline = now + READ_LIMIT_NS;
                if (input.unread > 0) {
                    if (now < s.deadline) return;
                    return self.finishSubmit(s, false, "the agent is not reading its terminal; nothing was typed");
                }
                s.before = self.screenNorm(p) catch &.{};
                const norm = normalizeWs(self.alloc, s.payload) catch &.{};
                defer if (norm.len > 0) self.alloc.free(norm);
                s.tail = if (norm.len > 0) (self.alloc.dupe(u8, tailOf(norm)) catch &.{}) else &.{};
                s.deadline = now + READ_LIMIT_NS;
                s.state = .probed;
                const modes = &pane.terminal.modes;
                const probe: []const u8 = if (modes.focus_events)
                    // What the application was last told, told again.
                    (if (p.focused) "\x1b[I" else "\x1b[O")
                else if (modes.bracketed_paste)
                    PASTE_START
                else
                    return self.typeAgentText(s, p, now);
                s.bracket_open = !modes.focus_events;
                if (!p.push(self.alloc, probe) or p.owed() > 0) self.takeBack(s, p, DEAF);
            },
            .probed => {
                if (input.unread == 0) return self.typeAgentText(s, p, now);
                if (now >= s.deadline) self.takeBack(s, p, DEAF);
            },
            .typing => {
                if (p.in_taken < s.end) return; // `tendInput` gives up if it takes too long
                s.written = s.payload.len;
                s.bracket_open = false;
                s.state = .pasted;
                s.deadline = now + settleNs(s.payload.len);
            },
            .entering => {}, // `tendInput` gives up if it takes too long
            .pasted => {
                if (!s.landed) {
                    if (self.screenNorm(p)) |screen| {
                        defer self.alloc.free(screen);
                        if (pasteLanded(s.before, screen, s.tail)) {
                            s.landed = true;
                            // A short grace for render-vs-state skew.
                            s.deadline = @min(s.deadline, now + 50 * std.time.ns_per_ms);
                        }
                    } else |_| {}
                }
                if (now < s.deadline) return;
                if (input.unread > 0) {
                    if (now >= s.deadline + TEXT_READ_LIMIT_NS) self.takeBack(s, p, DEAF);
                    return;
                }
                self.submitCr(s, p, now);
            },
        }
    }

    /// The message itself, for an agent just seen reading.
    fn typeAgentText(self: *Server, s: *Submit, p: *Pane, now: u64) void {
        const pane = p.spane();
        const bracketed = s.bracket_open or pane.terminal.modes.bracketed_paste;
        // Without brackets a newline IS Enter, to the agent as much as to a
        // shell: the message goes as one line.
        if (!bracketed) std.mem.replaceScalar(u8, s.payload, '\n', ' ');
        // Text and brackets in ONE write, so one read takes them all: a
        // closing bracket left behind would garble the shell's next line.
        const open = s.bracket_open;
        s.bracket_open = bracketed;
        if (!self.typeText(s, p, bracketed and !open, bracketed)) return self.takeBack(s, p, "the text could not be typed; NOT submitted");
        self.stepAgentSubmit(s, p, now + INPUT_CHECK_NS);
    }

    /// Type a message's text, in brackets if so. It is in the terminal once
    /// `Pane.in_taken` reaches `s.end`.
    fn typeText(self: *Server, s: *Submit, p: *Pane, open: bool, close: bool) bool {
        const all = std.mem.concat(self.alloc, u8, &.{ if (open) PASTE_START else "", s.payload, if (close) PASTE_END else "" }) catch return false;
        defer self.alloc.free(all);
        if (!p.push(self.alloc, all)) return false;
        s.end = p.in_given;
        s.closing = if (close) PASTE_END.len else 0;
        s.state = .typing;
        return true;
    }

    fn submitCr(self: *Server, s: *Submit, p: *Pane, now: u64) void {
        if (!p.push(self.alloc, "\r")) return self.finishSubmit(s, false, "the paste was written but the submitting CR was not");
        s.end = p.in_given;
        s.state = .entering;
        p.submitted_ns = now;
        self.entered(s, p);
    }

    /// Tell the sender, once the terminal has the CR.
    fn entered(self: *Server, s: *Submit, p: *Pane) void {
        if (p.in_taken < s.end) return;
        const detail = if (s.landed or s.payload.len == 0)
            "zterm hosts no transcript, so consumption is not observable here; submitted after the paste showed on screen"
        else
            "zterm hosts no transcript, so consumption is not observable here; submitted at the settle ceiling (no on-screen evidence of the paste)";
        self.finishSubmit(s, true, detail);
    }

    fn stepSubmit(self: *Server, s: *Submit, now: u64) void {
        const p = self.findPane(s.pane_id) orelse return self.finishSubmit(s, false, "the pane is gone");
        if (p.hup) return self.finishSubmit(s, false, "the pane's shell exited before the message was submitted");
        if (s.agent != 0) return self.stepAgentSubmit(s, p, now);
        switch (s.state) {
            .queued => {
                // Behind what others are typing.
                if (p.owed() > 0) return;
                if (s.enter and s.payload.len > 0) {
                    s.before = self.screenNorm(p) catch &.{};
                    const norm = normalizeWs(self.alloc, s.payload) catch &.{};
                    defer if (norm.len > 0) self.alloc.free(norm);
                    s.tail = if (norm.len > 0) (self.alloc.dupe(u8, tailOf(norm)) catch &.{}) else &.{};
                }
                const bracketed = s.paste and s.payload.len > 0 and p.spane().terminal.modes.bracketed_paste;
                if (!self.typeText(s, p, bracketed, bracketed)) return self.finishSubmit(s, false, "the PTY refused the write");
                self.stepSubmit(s, now);
            },
            .typing => {
                if (p.in_taken < s.end) return; // `tendInput` gives up if it takes too long
                s.written = s.payload.len;
                if (!s.enter) return self.finishSubmit(s, true, "written without a submit (enter=false)");
                s.state = .pasted;
                s.deadline = now + settleNs(s.payload.len);
                s.next_check = now + 50 * std.time.ns_per_ms;
            },
            .entering => self.entered(s, p),
            .probed => unreachable, // agent messages only
            .pasted => {
                if (!s.landed and s.payload.len > 0 and now >= s.next_check) {
                    s.next_check = now + 100 * std.time.ns_per_ms;
                    if (self.screenNorm(p)) |screen| {
                        defer self.alloc.free(screen);
                        if (pasteLanded(s.before, screen, s.tail)) {
                            s.landed = true;
                            // A short grace for render-vs-state skew.
                            s.deadline = @min(s.deadline, now + 50 * std.time.ns_per_ms);
                        }
                    } else |_| {}
                }
                if (now < s.deadline) return;
                self.submitCr(s, p, now);
            },
        }
    }
};

fn clampDim(v: ?i64, default: u16) u16 {
    const x = v orelse return default;
    if (x < 2 or x > 1000) return default;
    return @intCast(x);
}

fn jsonStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    const o = v.object.get(key) orelse return null;
    return switch (o) {
        .string => |s| s,
        else => null,
    };
}

fn jsonInt(v: std.json.Value, key: []const u8) ?i64 {
    const o = v.object.get(key) orelse return null;
    return switch (o) {
        .integer => |i| i,
        else => null,
    };
}

fn jsonBool(v: std.json.Value, key: []const u8) ?bool {
    const o = v.object.get(key) orelse return null;
    return switch (o) {
        .bool => |b| b,
        else => null,
    };
}

/// Redraw a pane's current screen onto a freshly-attached client: clear, home,
/// then the grid rows joined with CRLF (the client tty is raw — bare LF would
/// staircase). Colors return as the app repaints; this restores the text.
fn appendSnapshot(out: *std.ArrayList(u8), h: *capi.ZtermSession, alloc: std.mem.Allocator) !void {
    var rows: u16 = 0;
    var cols: u16 = 0;
    capi.zterm_grid_size(h, &rows, &cols);
    const total = @as(usize, rows) * @as(usize, cols);
    if (total == 0) return;
    const cells = try alloc.alloc(capi.CCell, total);
    defer alloc.free(cells);
    const got = capi.zterm_read_cells(h, cells.ptr, total);

    try out.appendSlice(alloc, "\x1b[2J\x1b[H");
    var r: usize = 0;
    while (r < rows) : (r += 1) {
        if (r != 0) try out.appendSlice(alloc, "\r\n");
        const line_start = out.items.len;
        const row_cells = cells[r * cols .. @min((r + 1) * cols, got)];
        for (row_cells) |cell| {
            if (cell.width == 0 or cell.ch == 0) continue;
            var ub: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(cell.ch), &ub) catch continue;
            try out.appendSlice(alloc, ub[0..len]);
        }
        while (out.items.len > line_start and out.items[out.items.len - 1] == ' ') {
            out.items.len -= 1;
        }
    }
    // Park the cursor where the pane thinks it is.
    var crow: u16 = 0;
    var ccol: u16 = 0;
    var cvis = false;
    capi.zterm_cursor(h, &crow, &ccol, &cvis);
    var cb: [24]u8 = undefined;
    try out.appendSlice(alloc, std.fmt.bufPrint(&cb, "\x1b[{d};{d}H", .{ crow + 1, ccol + 1 }) catch "");
}

fn runServer(alloc: std.mem.Allocator, opts: ServerOptions) !void {
    var srv = Server{
        .alloc = alloc,
        .pid = sys.selfPid(),
        .agent_env = envSlice("BATON_AGENT_EXES"),
        .frame_ms = opts.frame_ms,
    };
    defer srv.deinit();
    srv.fd_limit = fdlimit.raise();
    if (!sys.is_windows) pty.reaper.prepare();

    const path = try ctl.socketPath(alloc);
    srv.listenOn(path, .control) catch |e| {
        alloc.free(path);
        return e;
    };
    std.debug.print("zterm server: listening on {s}\n", .{path});
    if (!sys.is_windows) std.debug.print("zterm server: room for {d} open descriptors; each pane and viewer takes one\n", .{srv.fd_limit});
    // The runner door is an addition to the control socket, not a condition
    // of serving: without it baton cannot SEE this pool, but every pane verb
    // still works. Degrade loudly rather than refuse to start.
    srv.bindRunnerDoor(opts) catch |e| {
        std.debug.print("zterm server: serving WITHOUT a runner door ({s}) — `baton runner list` will not show this server\n", .{@errorName(e)});
    };

    // SIGINT/SIGTERM end the loop so both sockets are unlinked and the panes'
    // shells are hung up, instead of leaving a dead door for baton to probe.
    // Windows: Ctrl-C/Ctrl-Break and the console closing, logoff and
    // shutdown, through the console control handler.
    if (sys.is_windows) {
        _ = sys.win.SetConsoleCtrlHandler(onConsoleCtrl, sys.win.TRUE);
    } else {
        _ = signal(@intFromEnum(c.SIG.INT), onStopSignal);
        _ = signal(@intFromEnum(c.SIG.TERM), onStopSignal);
    }
    defer server_stopped.store(true, .release);

    var why: []const u8 = "";
    const first = srv.spawn(.{}, &why) orelse {
        std.debug.print("zterm server: first pane failed: {s}\n", .{why});
        return error.SpawnFailed;
    };
    std.debug.print("zterm server: pane {d} (shell) ready\n", .{first});

    try srv.run();
    std.debug.print("zterm server: stopping\n", .{});
}

// ══ CLIENT ════════════════════════════════════════════════════════════════════════════════════════════
/// Where a client (`zterm cli`, `zterm attach`) looks for a server, in order.
/// `$ZTERM_SOCKET`, when set, is the only place. Otherwise the baton runner
/// door first — `$ZTERM_RUNNER_SOCKET`, else `$BATON_HOME/var/zterm.sock`,
/// else `~/.baton/var/zterm.sock` when ~/.baton exists — which is where the
/// zterm service listens, then the control socket's default path. A caller
/// moves past a candidate nothing is listening on.
pub fn clientSocketCandidates(
    alloc: std.mem.Allocator,
    zterm_socket: ?[]const u8,
    runner_override: ?[]const u8,
    baton_home: ?[]const u8,
    home: ?[]const u8,
    baton_dir_present: bool,
    uid: u32,
) ![][:0]u8 {
    var out: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    if (zterm_socket) |z| {
        try out.append(alloc, try alloc.dupeSentinel(u8, z, 0));
        return out.toOwnedSlice(alloc);
    }
    if (try runnerSocketPathFrom(alloc, runner_override, baton_home, home, baton_dir_present)) |door| {
        try out.append(alloc, door);
    }
    if (sys.is_windows) {
        try out.append(alloc, try ctl.defaultSocketPath(alloc));
    } else try out.append(alloc, try std.fmt.allocPrintSentinel(alloc, "/tmp/zterm-{d}.sock", .{uid}, 0));
    return out.toOwnedSlice(alloc);
}

fn connectServer(alloc: std.mem.Allocator) !sys.fd_t {
    const home = homeDir();
    const present = if (home) |h| blk: {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const d = std.fmt.bufPrint(&pb, "{s}" ++ SEP ++ ".baton", .{h}) catch break :blk false;
        break :blk isDirectory(d);
    } else false;
    const candidates = try clientSocketCandidates(alloc, envSlice("ZTERM_SOCKET"), envSlice("ZTERM_RUNNER_SOCKET"),
        envSlice("BATON_HOME"), home, present, if (sys.is_windows) 0 else c.getuid());
    defer {
        for (candidates) |p| alloc.free(p);
        alloc.free(candidates);
    }
    for (candidates) |path| {
        if (sys.is_windows) {
            if (sys.unixConnect(path)) |fd| return fd else |e| switch (e) {
                error.SocketPathTooLong => {
                    std.debug.print("zterm: socket path is {d} bytes, longer than sun_path allows: {s}\n", .{ path.len, path });
                    return e;
                },
                else => continue,
            }
        }
        var addr = ctl.fillAddr(path) catch {
            std.debug.print("zterm: socket path is {d} bytes, longer than sun_path allows: {s}\n", .{ path.len, path });
            return error.SocketPathTooLong;
        };
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0) return fd;
        pclose(fd);
    }
    std.debug.print("zterm: no server answers at", .{});
    for (candidates, 0..) |path, i| std.debug.print("{s} {s}", .{ if (i == 0) "" else " or", path });
    std.debug.print(" (is the zterm service, or `zterm server`, running?)\n", .{});
    return error.ConnectFailed;
}

fn runClient(alloc: std.mem.Allocator, args: []const []const u8) !void {
    const fd = try connectServer(alloc);
    defer pclose(fd);

    // Build the request. `--` routes the remainder through the JSON protocol
    // (binary-safe text; split/spawn gain a run command typed once the shell is up):
    //   zterm cli split h -- claude        → {"cmd":"split","dir":"h","run":"claude\n"}
    //   zterm cli spawn -- claude          → {"cmd":"spawn","run":"claude\n"}
    //   zterm cli send 0 -- git log -5     → {"cmd":"send","pane":0,"text":"git log -5\n"}
    // Raw JSON also works directly: zterm cli '{"cmd":"capture","pane":0,"lines":100}'
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);

    var dash: ?usize = null;
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) {
            dash = i;
            break;
        }
    }

    if (dash) |di| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(alloc);
        for (args[di + 1 ..], 0..) |a, i| {
            if (i != 0) try payload.append(alloc, ' ');
            try payload.appendSlice(alloc, a);
        }
        // Typed input: submit it. A POSIX tty takes LF as end-of-line; a
        // Windows console's Enter is CR.
        try payload.append(alloc, if (sys.is_windows) '\r' else '\n');

        const verb = args[0];
        if (std.mem.eql(u8, verb, "split")) {
            const dir = if (di >= 2) args[1] else "h";
            const json = try std.json.Stringify.valueAlloc(alloc, .{
                .cmd = "split",
                .dir = if (dir.len > 0 and (dir[0] == 'v' or dir[0] == 'V')) "v" else "h",
                .run = payload.items,
            }, .{});
            defer alloc.free(json);
            try req.appendSlice(alloc, json);
        } else if (std.mem.eql(u8, verb, "spawn")) {
            const json = try std.json.Stringify.valueAlloc(alloc, .{ .cmd = "spawn", .run = payload.items }, .{});
            defer alloc.free(json);
            try req.appendSlice(alloc, json);
        } else if (std.mem.eql(u8, verb, "send")) {
            const id_str = if (di >= 2) args[1] else "0";
            const json = try std.json.Stringify.valueAlloc(alloc, .{
                .cmd = "send",
                .pane = std.fmt.parseInt(usize, id_str, 10) catch 0,
                .text = payload.items,
            }, .{});
            defer alloc.free(json);
            try req.appendSlice(alloc, json);
        } else {
            std.debug.print("zterm: '--' payload is only supported for split/spawn/send\n", .{});
            return error.BadUsage;
        }
    } else {
        for (args, 0..) |a, i| {
            if (i != 0) try req.append(alloc, ' ');
            try req.appendSlice(alloc, a);
        }
    }
    try req.append(alloc, '\n');
    _ = try pwrite(fd, req.items);

    // Stream the response to stdout until EOF.
    var buf: [8192]u8 = undefined;
    var answered = false;
    while (true) {
        const n = sys.read(fd, &buf) catch break;
        if (n == 0) break;
        answered = true;
        if (sys.is_windows) {
            winpty.writeStdout(buf[0..n]);
        } else {
            _ = pwrite(1, buf[0..n]) catch break;
        }
    }
    // Every request has an answer, so a connection that ends without one is a
    // failure, not an empty result.
    if (!answered) {
        std.debug.print("zterm: the server ended the connection without an answer\n", .{});
        std.process.exit(1);
    }
}

// ══ ATTACH CLIENT ═════════════════════════════════════════════════════════════════════════════════════
//
// `zterm attach <pane>` — a view-protocol client (docs/VIEW-PROTOCOL.md) that
// draws the server's frames into this terminal with ANSI. The SERVER owns the
// shell and is the only emulator; this client never sees the pane's raw
// output, so it cannot answer a terminal query twice, it redraws a pane in
// full colour however long ago the application painted it, and it resizes
// the pane when this window resizes. Close the terminal, reattach later — the
// shell never noticed. Detach key: Ctrl-b d.

var winch_seen = std.atomic.Value(bool).init(false);
fn onWinch(_: c_int) callconv(.c) void {
    winch_seen.store(true, .monotonic);
}

/// The pane's modes as last mirrored onto the host terminal. Mirroring them
/// means the host sends input already encoded the way the application asked
/// (application cursor keys, bracketed paste, its mouse protocol, focus
/// reports), so keystrokes pass through untouched.
const HostModes = struct {
    app_cursor: bool = false,
    bracketed_paste: bool = false,
    mouse: []const u8 = "none",
    mouse_sgr: bool = false,
    focus: bool = false,
};

/// The server's theme, from `hello` (docs/VIEW-PROTOCOL.md): every colour on
/// the wire — each palette index and "default" — resolves through it, so this
/// window shows the pane in the same colours as any other client, and as
/// zterm answers OSC 10/11. Emitted as truecolour, never as the host's own
/// palette codes.
const ViewTheme = struct {
    fg: [3]u8,
    bg: [3]u8,
    palette: [256][3]u8,
    bold_is_bright: bool,

    fn rgb(col: config.Color) [3]u8 {
        return .{ col.r, col.g, col.b };
    }

    /// zterm's built-in default theme — what applies until `hello` arrives.
    fn fromConfig(t: *const config.Theme) ViewTheme {
        var vt: ViewTheme = .{ .fg = rgb(t.fg), .bg = rgb(t.bg), .palette = undefined, .bold_is_bright = t.bold_is_bright };
        for (0..256) |i| {
            const idx: u8 = @intCast(i);
            vt.palette[i] = rgb(if (idx < 16) t.palette[idx] else config.Color.from256(idx));
        }
        return vt;
    }

    fn parseHex(v: ?std.json.Value) ?[3]u8 {
        const val = v orelse return null;
        if (val != .string or val.string.len != 7 or val.string[0] != '#') return null;
        const h = val.string;
        return .{
            std.fmt.parseInt(u8, h[1..3], 16) catch return null,
            std.fmt.parseInt(u8, h[3..5], 16) catch return null,
            std.fmt.parseInt(u8, h[5..7], 16) catch return null,
        };
    }

    /// Overlay a `theme` object from `hello` (or a `palette` message).
    fn apply(self: *ViewTheme, t: std.json.Value) void {
        if (t != .object) return;
        if (parseHex(t.object.get("fg"))) |col| self.fg = col;
        if (parseHex(t.object.get("bg"))) |col| self.bg = col;
        if (jsonBool(t, "bold_is_bright")) |b| self.bold_is_bright = b;
        if (t.object.get("palette")) |pal| if (pal == .array) {
            for (pal.array.items, 0..) |entry, i| {
                if (i >= 256) break;
                if (parseHex(entry)) |col| self.palette[i] = col;
            }
        };
    }

    fn resolve(self: *const ViewTheme, v: ?std.json.Value, default: [3]u8, bold: bool) [3]u8 {
        const val = v orelse return default;
        return switch (val) {
            .integer => |i| blk: {
                var idx: usize = @intCast(std.math.clamp(i, 0, 255));
                if (bold and self.bold_is_bright and idx < 8) idx += 8;
                break :blk self.palette[idx];
            },
            .string => parseHex(val) orelse default,
            else => default,
        };
    }
};

fn sgrRgb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, lead: u8, col: [3]u8) !void {
    var b: [24]u8 = undefined;
    try out.appendSlice(alloc, std.fmt.bufPrint(&b, ";{d};2;{d};{d};{d}", .{ lead, col[0], col[1], col[2] }) catch "");
}

/// SGR for a span: attributes, then fg and bg as truecolour from the theme.
fn hostSgr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, span: std.json.Value, theme: *const ViewTheme) !void {
    try out.appendSlice(alloc, "\x1b[0");
    const a: u8 = @intCast(@max(0, @min(255, jsonInt(span, "a") orelse 0)));
    const codes = [_]struct { bit: u8, code: []const u8 }{
        .{ .bit = 1, .code = ";1" },   .{ .bit = 2, .code = ";2" },
        .{ .bit = 4, .code = ";3" },   .{ .bit = 8, .code = ";4" },
        .{ .bit = 16, .code = ";5" },  .{ .bit = 32, .code = ";7" },
        .{ .bit = 64, .code = ";8" },  .{ .bit = 128, .code = ";9" },
    };
    for (codes) |cd| if (a & cd.bit != 0) try out.appendSlice(alloc, cd.code);
    try sgrRgb(out, alloc, 38, theme.resolve(span.object.get("fg"), theme.fg, a & 1 != 0));
    try sgrRgb(out, alloc, 48, theme.resolve(span.object.get("bg"), theme.bg, false));
    try out.append(alloc, 'm');
}

/// Reset to the theme's default colours (what a cleared cell shows).
fn themeReset(out: *std.ArrayList(u8), alloc: std.mem.Allocator, theme: *const ViewTheme) !void {
    try out.appendSlice(alloc, "\x1b[0");
    try sgrRgb(out, alloc, 38, theme.fg);
    try sgrRgb(out, alloc, 48, theme.bg);
    try out.append(alloc, 'm');
}

fn cup(out: *std.ArrayList(u8), alloc: std.mem.Allocator, row: i64, col: i64) !void {
    var b: [32]u8 = undefined;
    try out.appendSlice(alloc, std.fmt.bufPrint(&b, "\x1b[{d};{d}H", .{ row + 1, col + 1 }) catch "");
}

/// Mirror changed modes onto the host terminal.
fn mirrorModes(out: *std.ArrayList(u8), alloc: std.mem.Allocator, have: *HostModes, want: std.json.Value) !void {
    const w_app = jsonBool(want, "app_cursor") orelse false;
    const w_bp = jsonBool(want, "bracketed_paste") orelse false;
    const w_mouse = jsonStr(want, "mouse") orelse "none";
    const w_sgr = jsonBool(want, "mouse_sgr") orelse false;
    const w_focus = jsonBool(want, "focus") orelse false;
    if (w_app != have.app_cursor) try out.appendSlice(alloc, if (w_app) "\x1b[?1h" else "\x1b[?1l");
    if (w_bp != have.bracketed_paste) try out.appendSlice(alloc, if (w_bp) "\x1b[?2004h" else "\x1b[?2004l");
    if (!std.mem.eql(u8, w_mouse, have.mouse) or w_sgr != have.mouse_sgr) {
        try out.appendSlice(alloc, "\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l");
        const on: []const u8 = if (std.mem.eql(u8, w_mouse, "x10")) "\x1b[?9h" else if (std.mem.eql(u8, w_mouse, "normal")) "\x1b[?1000h" else if (std.mem.eql(u8, w_mouse, "button")) "\x1b[?1002h" else if (std.mem.eql(u8, w_mouse, "any")) "\x1b[?1003h" else "";
        try out.appendSlice(alloc, on);
        if (on.len > 0 and w_sgr) try out.appendSlice(alloc, "\x1b[?1006h");
    }
    if (w_focus != have.focus) try out.appendSlice(alloc, if (w_focus) "\x1b[?1004h" else "\x1b[?1004l");
    have.* = .{
        .app_cursor = w_app,
        .bracketed_paste = w_bp,
        .mouse = if (std.mem.eql(u8, w_mouse, "x10")) "x10" else if (std.mem.eql(u8, w_mouse, "normal")) "normal" else if (std.mem.eql(u8, w_mouse, "button")) "button" else if (std.mem.eql(u8, w_mouse, "any")) "any" else "none",
        .mouse_sgr = w_sgr,
        .focus = w_focus,
    };
}

/// One row, cleared and redrawn whole at host row `y`: every span is placed
/// at its own column, so a host whose width tables disagree with zterm's
/// cannot shift the rest of the row. `line` is a frame's or a history
/// reply's line object; only its `spans` are read.
fn renderRow(out: *std.ArrayList(u8), alloc: std.mem.Allocator, y: i64, line: std.json.Value, theme: *const ViewTheme) !void {
    try cup(out, alloc, y, 0);
    try themeReset(out, alloc, theme);
    try out.appendSlice(alloc, "\x1b[2K");
    const spans = line.object.get("spans") orelse return;
    if (spans != .array) return;
    for (spans.array.items) |span| {
        if (span != .object) continue;
        const x = jsonInt(span, "x") orelse 0;
        try hostSgr(out, alloc, span, theme);
        const text = jsonStr(span, "text") orelse "";
        if ((jsonInt(span, "w") orelse 1) == 2) {
            // A run of double-width characters: place each one at its
            // own pair of columns, so a host whose width tables disagree
            // with zterm's cannot drift within the run.
            var it = (std.unicode.Utf8View.init(text) catch continue).iterator();
            var k: i64 = 0;
            while (it.nextCodepointSlice()) |ch| : (k += 1) {
                try cup(out, alloc, y, x + 2 * k);
                try out.appendSlice(alloc, ch);
            }
        } else {
            try cup(out, alloc, y, x);
            try out.appendSlice(alloc, text);
        }
    }
    try out.appendSlice(alloc, "\x1b[0m");
}

/// A `history` request the attach client owes the server.
const HistoryAsk = struct { from: i64, count: i64 };

/// The pane as an attach draws it on the host terminal.
///
/// By default the pane is drawn on the host's NORMAL screen and its
/// scrollback is fed into the host's own: every line that scrolls off the
/// top of the pane is fetched from the server (`history`) and pushed off the
/// top of the host screen, where the host keeps it. So the host terminal —
/// any terminal, with no knowledge of zterm — scrolls back through the pane
/// and selects and copies from it with its own wheel and its own mouse.
///
/// Pushing a line into the host's scrollback is the one thing every terminal
/// agrees on: write it on a top row, put the cursor on the last row, and
/// send a line feed. The screen moves up one and the top row is kept. The
/// rows that moved are then redrawn from `rows`, the copy of the pane's
/// screen kept here for exactly that.
///
/// While the pane's application is on its alternate screen (an editor, a
/// pager) the host is put on its own, so nothing the application draws
/// there reaches the scrollback, which is what a terminal does itself.
///
/// `legacy` (`zterm attach --alt-screen`) is the older behaviour: the whole
/// attach lives on the host's alternate screen and its scrollback is left
/// alone.
const HostView = struct {
    alloc: std.mem.Allocator,
    legacy: bool = false,
    /// The host terminal's height.
    host_rows: usize,
    /// The pane's rows as last drawn, each rendered at its own row. A row
    /// with no bytes is blank.
    rows: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// The last frame's cursor placement, shape and visibility.
    cursor: std.ArrayList(u8) = .empty,
    /// The host is on its alternate screen because the pane's application is.
    in_alt: bool = false,
    /// History has been asked for up to this absolute line (exclusive). Null
    /// until the first frame of the pane's primary screen.
    asked_to: ?i64 = null,

    /// Lines of the pane's existing scrollback an attach brings with it.
    const preload: i64 = 2000;
    /// The most one `history` request may ask for (the server's own clamp).
    const max_request: i64 = 5000;

    fn deinit(self: *HostView) void {
        for (self.rows.items) |*r| r.deinit(self.alloc);
        self.rows.deinit(self.alloc);
        self.cursor.deinit(self.alloc);
    }

    /// Take the host screen for the pane. On the normal screen, what the
    /// host was showing is moved up into its scrollback first, so the attach
    /// overwrites nothing the operator could not scroll back to.
    fn begin(self: *HostView, out: *std.ArrayList(u8)) !void {
        if (self.legacy) return out.appendSlice(self.alloc, "\x1b[?1049h\x1b[H\x1b[2J");
        try out.appendSlice(self.alloc, "\x1b[0m");
        try cup(out, self.alloc, @intCast(self.host_rows -| 1), 0);
        try out.appendNTimes(self.alloc, '\n', self.host_rows);
        try out.appendSlice(self.alloc, "\x1b[H");
    }

    /// Hand the host terminal back: modes as they were found, and off the
    /// alternate screen if the attach was on it. On the normal screen the
    /// pane's last picture stays, with the cursor on a fresh line under it.
    fn end(self: *HostView, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(self.alloc, "\x1b[?1l\x1b[?2004l\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1004l\x1b[0m\x1b[0 q\x1b[?25h");
        if (self.legacy or self.in_alt) try out.appendSlice(self.alloc, "\x1b[?1049l");
        if (!self.legacy) {
            try cup(out, self.alloc, @intCast(self.host_rows -| 1), 0);
            try out.appendSlice(self.alloc, "\r\n");
        }
    }

    fn clearRows(self: *HostView) void {
        for (self.rows.items) |*r| r.clearRetainingCapacity();
    }

    /// Every row of the screen, from the copy kept here.
    fn repaint(self: *HostView, out: *std.ArrayList(u8), theme: *const ViewTheme) !void {
        const n = @max(self.host_rows, self.rows.items.len);
        for (0..n) |y| {
            if (y < self.rows.items.len and self.rows.items[y].items.len > 0) {
                try out.appendSlice(self.alloc, self.rows.items[y].items);
            } else {
                try cup(out, self.alloc, @intCast(y), 0);
                try themeReset(out, self.alloc, theme);
                try out.appendSlice(self.alloc, "\x1b[2K");
            }
        }
    }

    /// Draw one frame, wrapped in a host synchronized update. Returns the
    /// history the server must now be asked for: the lines that left the top
    /// of the pane since the last frame.
    fn frame(self: *HostView, out: *std.ArrayList(u8), msg: std.json.Value, have: *HostModes, title_buf: *std.ArrayList(u8), theme: *const ViewTheme) !?HistoryAsk {
        const alloc = self.alloc;
        const modes = msg.object.get("modes");
        const alt = if (modes) |m| (m == .object and (jsonBool(m, "alt_screen") orelse false)) else false;
        try out.appendSlice(alloc, "\x1b[?2026h\x1b[?25l");
        if (!self.legacy and alt != self.in_alt) {
            try out.appendSlice(alloc, if (alt) "\x1b[?1049h" else "\x1b[?1049l");
            self.in_alt = alt;
        }
        if (jsonInt(msg, "rows")) |r| {
            const want: usize = @intCast(std.math.clamp(r, 0, 4096));
            while (self.rows.items.len < want) try self.rows.append(alloc, .empty);
            while (self.rows.items.len > want) {
                var gone = self.rows.pop().?;
                gone.deinit(alloc);
            }
        }
        if (jsonBool(msg, "full") orelse false) {
            self.clearRows();
            if (self.legacy) {
                // Erase paints with the current background: clear to the theme's.
                try themeReset(out, alloc, theme);
                try out.appendSlice(alloc, "\x1b[H\x1b[2J");
            } else {
                // Row by row: a whole-screen erase is, in some terminals, a
                // push of the screen into scrollback.
                try self.repaint(out, theme);
            }
        }
        if (msg.object.get("lines")) |lines| if (lines == .array) for (lines.array.items) |line| {
            if (line != .object) continue;
            const y = jsonInt(line, "y") orelse continue;
            if (y < 0 or y >= self.rows.items.len) continue;
            const row = &self.rows.items[@intCast(y)];
            row.clearRetainingCapacity();
            try renderRow(row, alloc, y, line, theme);
            try out.appendSlice(alloc, row.items);
        };
        if (modes) |m| if (m == .object) try mirrorModes(out, alloc, have, m);
        if (jsonStr(msg, "title")) |t| if (!std.mem.eql(u8, t, title_buf.items)) {
            title_buf.clearRetainingCapacity();
            try title_buf.appendSlice(alloc, t);
            // A title is text; drop what would end the OSC early.
            try out.appendSlice(alloc, "\x1b]2;");
            for (t) |ch| if (ch >= 0x20 and ch != 0x7f) try out.append(alloc, ch);
            try out.append(alloc, 0x07);
        };
        if (msg.object.get("cursor")) |cur| if (cur == .object) {
            self.cursor.clearRetainingCapacity();
            try cup(&self.cursor, alloc, jsonInt(cur, "y") orelse 0, jsonInt(cur, "x") orelse 0);
            const shape = jsonStr(cur, "shape") orelse "block";
            const blink = jsonBool(cur, "blink") orelse true;
            const ps: u8 = if (std.mem.eql(u8, shape, "underline")) 3 else if (std.mem.eql(u8, shape, "bar")) 5 else 1;
            var b: [16]u8 = undefined;
            try self.cursor.appendSlice(alloc, std.fmt.bufPrint(&b, "\x1b[{d} q", .{if (blink) ps else ps + 1}) catch "");
            if (jsonBool(cur, "visible") orelse true) try self.cursor.appendSlice(alloc, "\x1b[?25h");
            try out.appendSlice(alloc, self.cursor.items);
        };
        try out.appendSlice(alloc, "\x1b[?2026l");

        if (self.legacy or alt) return null;
        const live_top = jsonInt(msg, "live_top") orelse return null;
        const oldest = jsonInt(msg, "oldest") orelse live_top;
        const asked = self.asked_to orelse @max(oldest, live_top - preload);
        self.asked_to = live_top;
        // Fewer lines above the screen than before: the scrollback was
        // cleared. There is nothing new to bring.
        if (live_top <= asked) return null;
        const from = @max(asked, @max(oldest, live_top - max_request));
        if (from >= live_top) return null;
        return .{ .from = from, .count = live_top - from };
    }

    /// Put the lines of a `history` reply into the host's scrollback, oldest
    /// first, then redraw the screen they were pushed through.
    fn history(self: *HostView, out: *std.ArrayList(u8), msg: std.json.Value, theme: *const ViewTheme) !void {
        if (self.legacy or self.host_rows == 0) return;
        const lines = msg.object.get("lines") orelse return;
        if (lines != .array or lines.array.items.len == 0) return;
        const alloc = self.alloc;
        try out.appendSlice(alloc, "\x1b[?2026h\x1b[?25l");
        // The scrollback is the normal screen's. An application that has
        // since gone to its alternate screen is stepped out of for the push.
        if (self.in_alt) try out.appendSlice(alloc, "\x1b[?1049l");
        var i: usize = 0;
        const items = lines.array.items;
        while (i < items.len) {
            const n = @min(self.host_rows, items.len - i);
            for (0..n) |j| {
                if (items[i + j] == .object) try renderRow(out, alloc, @intCast(j), items[i + j], theme);
            }
            try themeReset(out, alloc, theme);
            try cup(out, alloc, @intCast(self.host_rows - 1), 0);
            try out.appendNTimes(alloc, '\n', n);
            i += n;
        }
        if (self.in_alt) try out.appendSlice(alloc, "\x1b[?1049h");
        try self.repaint(out, theme);
        try out.appendSlice(alloc, self.cursor.items);
        try out.appendSlice(alloc, "\x1b[?2026l");
    }
};

fn sendView(fd: sys.fd_t, alloc: std.mem.Allocator, value: anytype) void {
    const j = std.json.Stringify.valueAlloc(alloc, value, .{}) catch return;
    defer alloc.free(j);
    cwrite(fd, j);
    cwrite(fd, "\n");
}

fn sendKeys(fd: sys.fd_t, alloc: std.mem.Allocator, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const enc = std.base64.standard.Encoder;
    const b64 = alloc.alloc(u8, enc.calcSize(bytes.len)) catch return;
    defer alloc.free(b64);
    sendView(fd, alloc, .{ .input = "bytes", .b64 = enc.encode(b64, bytes) });
}

fn runAttach(alloc: std.mem.Allocator, args: []const []const u8) !void {
    // `--alt-screen` keeps the attach on the host's alternate screen and
    // out of its scrollback (see `HostView`).
    var legacy = false;
    var id_arg: ?[]const u8 = null;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--alt-screen")) {
            legacy = true;
        } else if (id_arg == null) {
            id_arg = a;
        }
    }
    const id_str = id_arg orelse "1";
    // A number is a pane id; anything else is a designation (`spawn` name).
    const pane_id: ?u64 = std.fmt.parseInt(u64, id_str, 10) catch null;
    if (pane_id == null and !validName(id_str)) {
        std.debug.print("zterm attach: '{s}' is neither a pane id nor a designation (see `zterm cli list`)\n", .{id_str});
        return error.BadUsage;
    }

    const fd = try connectServer(alloc);
    defer pclose(fd);

    // Attach at OUR terminal's size so the pane matches this window.
    var ws = pty.getTerminalSize(STDIN) catch pty.Winsize{ .ws_row = 24, .ws_col = 80, .ws_xpixel = 0, .ws_ypixel = 0 };
    if (pane_id) |id| {
        sendView(fd, alloc, .{ .cmd = "view", .pane = id, .rows = ws.ws_row, .cols = ws.ws_col });
    } else {
        sendView(fd, alloc, .{ .cmd = "view", .name = id_str, .rows = ws.ws_row, .cols = ws.ws_col });
    }

    var raw = try pty.RawMode.enter(STDIN);
    defer raw.exit();
    // Windows: no SIGWINCH; the console's size is read on every pass.
    if (!sys.is_windows) _ = signal(@intFromEnum(c.SIG.WINCH), onWinch);
    // Windows: the console cannot join a socket poll set; a thread forwards it.
    const stdin_fd: sys.fd_t = if (sys.is_windows) try winpty.stdinSocket() else STDIN;
    var hv: HostView = .{ .alloc = alloc, .legacy = legacy, .host_rows = ws.ws_row };
    defer hv.deinit();
    var draw: std.ArrayList(u8) = .empty;
    defer draw.deinit(alloc);
    try hv.begin(&draw);
    outWrite(draw.items);

    var have: HostModes = .{};
    var theme = ViewTheme.fromConfig(&config.Theme{});
    var title: std.ArrayList(u8) = .empty;
    defer title.deinit(alloc);
    var inbuf: std.ArrayList(u8) = .empty;
    defer inbuf.deinit(alloc);
    var buf: [65536]u8 = undefined;
    var held_prefix = false; // saw Ctrl-b, deciding between detach and passthrough
    var ending: enum { detached, exited, lost, refused } = .detached;
    var exit_code: ?i64 = null;

    outer: while (true) {
        if (sys.is_windows) winch_seen.store(true, .monotonic);
        if (winch_seen.swap(false, .monotonic)) {
            if (pty.getTerminalSize(STDIN)) |now| {
                if (now.ws_row != ws.ws_row or now.ws_col != ws.ws_col) {
                    ws = now;
                    hv.host_rows = ws.ws_row;
                    sendView(fd, alloc, .{ .resize = .{ .rows = ws.ws_row, .cols = ws.ws_col } });
                }
            } else |_| {}
        }
        var pfds = [_]sys.pollfd{
            .{ .fd = stdin_fd, .events = sys.POLL.IN, .revents = 0 },
            .{ .fd = fd, .events = sys.POLL.IN, .revents = 0 },
        };
        _ = sys.poll(&pfds, 250) catch continue;

        if (pfds[1].revents & (sys.POLL.IN | sys.POLL.HUP) != 0) {
            const r = sys.read(fd, &buf) catch {
                ending = .lost;
                break;
            };
            if (r == 0) {
                ending = .lost;
                break;
            }
            try inbuf.appendSlice(alloc, buf[0..r]);
            while (std.mem.indexOfScalar(u8, inbuf.items, '\n')) |nl| {
                defer {
                    const rest = inbuf.items.len - (nl + 1);
                    std.mem.copyForwards(u8, inbuf.items[0..rest], inbuf.items[nl + 1 ..]);
                    inbuf.items.len = rest;
                }
                const parsed = std.json.parseFromSlice(std.json.Value, alloc, inbuf.items[0..nl], .{}) catch continue;
                defer parsed.deinit();
                const m = parsed.value;
                if (m != .object) continue;
                const t = jsonStr(m, "t") orelse continue;
                if (std.mem.eql(u8, t, "hello")) {
                    if (m.object.get("theme")) |th| theme.apply(th);
                } else if (std.mem.eql(u8, t, "palette")) {
                    if (m.object.get("theme")) |th| theme.apply(th);
                } else if (std.mem.eql(u8, t, "frame")) {
                    draw.clearRetainingCapacity();
                    const ask = try hv.frame(&draw, m, &have, &title, &theme);
                    outWrite(draw.items);
                    if (ask) |h| sendView(fd, alloc, .{ .history = .{ .from = h.from, .count = h.count } });
                } else if (std.mem.eql(u8, t, "history")) {
                    draw.clearRetainingCapacity();
                    try hv.history(&draw, m, &theme);
                    outWrite(draw.items);
                } else if (std.mem.eql(u8, t, "bell")) {
                    outWrite("\x07");
                } else if (std.mem.eql(u8, t, "clipboard")) {
                    // Hand the application's OSC 52 write to this terminal,
                    // which applies its own policy. Base64 is OSC-safe.
                    if (jsonStr(m, "b64")) |b64| {
                        outWrite("\x1b]52;c;");
                        outWrite(b64);
                        outWrite("\x07");
                    }
                } else if (std.mem.eql(u8, t, "exit")) {
                    exit_code = jsonInt(m, "code");
                    ending = .exited;
                    break :outer;
                } else if (std.mem.eql(u8, t, "error")) {
                    ending = .refused;
                    break :outer;
                }
            }
        }

        if (pfds[0].revents & sys.POLL.IN != 0) {
            const r = sys.read(stdin_fd, &buf) catch break;
            if (r == 0) break;
            // Everything but the detach chord goes to the pane as typed:
            // the host already encodes it per the mirrored modes.
            var fwd: std.ArrayList(u8) = .empty;
            defer fwd.deinit(alloc);
            var i: usize = 0;
            while (i < r) : (i += 1) {
                const b = buf[i];
                if (held_prefix) {
                    held_prefix = false;
                    if (b == 'd') {
                        sendKeys(fd, alloc, fwd.items);
                        break :outer; // Ctrl-b d → detach
                    }
                    try fwd.append(alloc, 0x02); // not a detach: deliver the withheld prefix
                    if (b == 0x02) continue; // Ctrl-b Ctrl-b = ONE literal Ctrl-b
                    try fwd.append(alloc, b);
                    continue;
                }
                if (b == 0x02) {
                    held_prefix = true;
                    continue;
                }
                try fwd.append(alloc, b);
            }
            sendKeys(fd, alloc, fwd.items);
        }
    }

    // Leave the host terminal as we found it.
    draw.clearRetainingCapacity();
    try hv.end(&draw);
    outWrite(draw.items);
    raw.exit();
    // Windows: the messages are UTF-8, and `exit` put back the console's own
    // code page (437 and friends render them as mojibake) — UTF-8 while they
    // print, then the console's page again.
    const saved_cp = if (sys.is_windows) sys.win.GetConsoleOutputCP() else 0;
    if (sys.is_windows) _ = sys.win.SetConsoleOutputCP(sys.win.CP_UTF8);
    defer if (sys.is_windows) {
        _ = sys.win.SetConsoleOutputCP(saved_cp);
    };
    // The pane as the operator named it: its id, or its designation.
    switch (ending) {
        .detached => std.debug.print("[zterm: detached — pane {s} keeps running; `zterm attach {s}` to return]\n", .{ id_str, id_str }),
        .exited => if (exit_code) |code|
            std.debug.print("[zterm: pane {s} exited ({d})]\n", .{ id_str, code })
        else
            std.debug.print("[zterm: pane {s} exited]\n", .{id_str}),
        .lost => std.debug.print("[zterm: the server went away]\n", .{}),
        .refused => std.debug.print("[zterm: no pane {s} (see `zterm cli list`)]\n", .{id_str}),
    }
}

// ══ MAIN ══════════════════════════════════════════════════════════════════════════════════════════════
fn usage() void {
    std.debug.print(
        \\zterm {s} — terminal multiplexer
        \\
        \\usage: zterm [new [-s NAME]]      the multiplexer, in this terminal
        \\       zterm server [--no-runner] [--runner-socket PATH] [--frame-ms N]
        \\                                 headless pane pool (a service; baton's runner)
        \\       zterm attach [--alt-screen] <pane>
        \\                                 this terminal onto a server pane; the pane's
        \\                                 scrollback becomes this terminal's own, so it
        \\                                 scrolls and copies here (--alt-screen: draw on
        \\                                 the alternate screen and leave scrollback alone)
        \\       zterm cli <list|spawn|send <id> <text>|enter <id>|capture <id>|kill <id>>
        \\       zterm cli send <id> -- <text…>   (JSON path: binary-safe, submits with Enter)
        \\       zterm cli '<json request>'
        \\       zterm --version | --help
        \\
        \\In the multiplexer (prefix Ctrl-b):
        \\  d  quit — ends every shell in it     c  new window    n / p  next / previous window
        \\  %  split horizontal   "  split vertical   o  next pane
        \\  [  copy mode: j/k u/d g/G scroll, / search, n next, q/Esc/Enter exit
        \\In an attach: Ctrl-b d DETACHES — the server's shell keeps running.
        \\
        \\Sessions that outlive the terminal: run `zterm server` (as a service) and
        \\`zterm attach <pane>`. `zterm cli` drives whichever of the two owns the socket
        \\($ZTERM_SOCKET, default {s}).
        \\
    , .{ VERSION, if (sys.is_windows) "%TEMP%\\zterm.sock" else "/tmp/zterm-<uid>.sock" });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);
    var ai = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer ai.deinit();
    while (ai.next()) |a| try args.append(alloc, a);

    // Bare `zterm`: the multiplexer, as tmux runs bare.
    if (args.items.len < 2) return visible.run(alloc, "0");
    const sub = args.items[1];
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "help")) {
        return usage();
    } else if (std.mem.eql(u8, sub, "-v") or std.mem.eql(u8, sub, "--version")) {
        std.debug.print("zterm {s}\n", .{VERSION});
    } else if (std.mem.eql(u8, sub, "new") or std.mem.eql(u8, sub, "new-session")) {
        var name: []const u8 = "0";
        var i: usize = 2;
        while (i < args.items.len) : (i += 1) {
            if (std.mem.eql(u8, args.items[i], "-s") and i + 1 < args.items.len) {
                i += 1;
                name = args.items[i];
            } else {
                std.debug.print("zterm new: unknown option '{s}'\n", .{args.items[i]});
                return usage();
            }
        }
        try visible.run(alloc, name);
    } else if (std.mem.eql(u8, sub, "server")) {
        var opts = ServerOptions{};
        var i: usize = 2;
        while (i < args.items.len) : (i += 1) {
            const a = args.items[i];
            if (std.mem.eql(u8, a, "--no-runner")) {
                opts.runner = false;
            } else if (std.mem.eql(u8, a, "--runner-socket") and i + 1 < args.items.len) {
                i += 1;
                opts.runner_path = args.items[i];
            } else if (std.mem.eql(u8, a, "--frame-ms") and i + 1 < args.items.len) {
                i += 1;
                const ms = std.fmt.parseInt(u32, args.items[i], 10) catch {
                    std.debug.print("zterm server: --frame-ms takes a number of milliseconds (0-1000)\n", .{});
                    return usage();
                };
                opts.frame_ms = @min(ms, 1000);
            } else {
                std.debug.print("zterm server: unknown option '{s}'\n", .{a});
                return usage();
            }
        }
        try runServer(alloc, opts);
    } else if (std.mem.eql(u8, sub, "attach")) {
        try runAttach(alloc, args.items[2..]);
    } else if (std.mem.eql(u8, sub, "cli")) {
        if (args.items.len < 3) return usage();
        try runClient(alloc, args.items[2..]);
    } else {
        std.debug.print("zterm: unknown subcommand '{s}'\n", .{sub});
        usage();
    }
}

// ══ tests (pure logic; the live server is exercised by tests/mux_qa.py) ═══════════════════════════════

const testing = std.testing;

test {
    // ctl.zig's own tests (fillAddr) and view.zig's encoding tests run with
    // these; lib.zig's suite imports neither.
    _ = ctl;
    _ = view;
    _ = fdlimit;
}

test "a burst of viewers fits in the listen queue while the loop is busy" {
    if (sys.is_windows) return error.SkipZigTest;
    // Relative to the test's working directory, so the path stays short.
    const path = "zterm-backlog-test.sock";
    _ = c.unlink(path);
    defer _ = c.unlink(path);
    var addr = try ctl.fillAddr(path);
    const lfd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    try std.testing.expect(lfd >= 0);
    defer _ = c.close(lfd);
    try std.testing.expect(c.bind(lfd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0);
    try std.testing.expect(c.listen(lfd, listen_backlog) == 0);
    // Forty connects with nothing accepted: a 30-tile viewer plus headroom.
    var fds: [40]c_int = undefined;
    var opened: usize = 0;
    defer for (fds[0..opened]) |f| {
        _ = c.close(f);
    };
    for (&fds) |*f| {
        f.* = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        try std.testing.expect(f.* >= 0);
        opened += 1;
        try std.testing.expectEqual(@as(c_int, 0), c.connect(f.*, @ptrCast(&addr), @sizeOf(c.sockaddr.un)));
    }
}

test "a clipboard event carries the application's base64 as written, or nothing" {
    // docs/VIEW-PROTOCOL.md: {"t":"clipboard","b64":"aGVsbG8="} for "hello".
    // Base64 of the whole "c;aGVsbG8=" payload would make a client's terminal
    // set its clipboard to the literal text "c;aGVsbG8=".
    const f = Server.clipboardEventB64;
    try testing.expectEqualStrings("aGVsbG8=", f("c;aGVsbG8=").?);
    try testing.expectEqualStrings("QQ==", f("0;QQ==").?);
    try testing.expectEqualStrings("a+/9", f(";a+/9").?); // empty Pc: xterm's "s 0"
    try testing.expect(f("c;") == null);
    try testing.expect(f("aGVsbG8=") == null); // no Pc;Pd split
    try testing.expect(f("c;aGk\x07=") == null); // BEL would end the client's OSC
    try testing.expect(f("c;\x1b]0;owned") == null);
    try testing.expect(f("c;aGk=?") == null);
}

test "input that is given up still ends a paste that has begun, and only that" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { waiting: []const u8, off: usize, left: []const u8 }{
        .{ .waiting = "plain keys", .off = 3, .left = "" },
        .{ .waiting = PASTE_START ++ "text" ++ PASTE_END, .off = 0, .left = "" },
        .{ .waiting = PASTE_START ++ "text" ++ PASTE_END, .off = 8, .left = PASTE_END },
        .{ .waiting = "xt" ++ PASTE_END ++ "keys" ++ PASTE_START ++ "more" ++ PASTE_END, .off = 0, .left = PASTE_END },
        // The end itself is half written.
        .{ .waiting = "t" ++ PASTE_END, .off = 4, .left = PASTE_END[3..] },
    };
    for (cases) |x| {
        var p: Pane = .{ .id = 1, .handle = undefined, .fd = -1, .in_off = x.off, .in_given = 100, .in_taken = 100 };
        defer p.in.deinit(alloc);
        try p.in.appendSlice(alloc, x.waiting);
        p.in_taken -= p.owed();
        p.dropInput(alloc);
        try std.testing.expectEqualStrings(x.left, p.in.items[p.in_off..]);
        try std.testing.expectEqual(p.in_given - x.left.len, p.in_taken);
    }
}

test "a CR still in the queue does not outlive the agent it was for; others' keys do" {
    if (sys.is_windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const h = capi.createInArgv(24, 80, &.{ "/bin/sleep", "30" }, null, false, &.{}, null) orelse return error.NoPane;
    defer capi.zterm_destroy(h);
    for ([_]bool{ true, false }) |landed| {
        // A pipe in the terminal's place shows what is typed.
        var typed: [2]c_int = undefined;
        var asker: [2]c_int = undefined;
        try std.testing.expect(c.pipe(&typed) == 0);
        defer for (typed) |f| {
            _ = c.close(f);
        };
        try std.testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &asker) == 0);
        defer _ = c.close(asker[1]);
        for (typed ++ asker) |f| sys.setNonblock(f);

        var srv: Server = .{ .alloc = alloc, .pid = 0, .agent_env = null };
        defer {
            for (srv.panes.items) |*p| p.in.deinit(alloc);
            srv.panes.deinit(alloc);
            srv.submits.deinit(alloc);
            srv.sending.deinit(alloc);
        }
        try srv.panes.append(alloc, .{ .id = 1, .handle = h, .fd = typed[1], .in_given = 102, .in_taken = 100, .in_moved_ns = nowNs() });
        const p = &srv.panes.items[0];
        try p.in.appendSlice(alloc, "\rk");
        // No process has the pipe in its foreground: the agent is gone.
        try srv.submits.append(alloc, .{ .pane_id = 1, .conn = asker[0], .proto = .runner, .payload = try alloc.dupe(u8, "hi"), .paste = true, .enter = true, .agent = 1, .state = .entering, .end = 101, .landed = landed });
        _ = srv.tendInput(nowNs());

        var buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings("k", buf[0..try sys.read(typed[0], &buf)]);
        try std.testing.expectEqual(p.in_given, p.in_taken);
        const answer = buf[0..try sys.read(asker[1], &buf)];
        try std.testing.expect(std.mem.indexOf(u8, answer, "\"receipt\":\"failed\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, answer, "NOT submitted") != null);
    }
}

test "runner socket path follows baton's home_base tiers" {
    const a = testing.allocator;
    // Override wins over everything.
    {
        const p = (try runnerSocketPathFrom(a, "/x/r.sock", "/bh", "/h", true)).?;
        defer a.free(p);
        try testing.expectEqualStrings("/x/r.sock", p);
    }
    // $BATON_HOME next, whether or not ~/.baton exists.
    {
        const p = (try runnerSocketPathFrom(a, null, "/bh", "/h", false)).?;
        defer a.free(p);
        try testing.expectEqualStrings("/bh" ++ SEP ++ "var" ++ SEP ++ "zterm.sock", p);
    }
    // ~/.baton only when the directory is present.
    {
        const p = (try runnerSocketPathFrom(a, null, null, "/h", true)).?;
        defer a.free(p);
        try testing.expectEqualStrings("/h" ++ SEP ++ ".baton" ++ SEP ++ "var" ++ SEP ++ "zterm.sock", p);
    }
    try testing.expect((try runnerSocketPathFrom(a, null, null, "/h", false)) == null);
    try testing.expect((try runnerSocketPathFrom(a, null, null, null, true)) == null);
}

test "a client looks for the service's runner door before the default control socket" {
    const a = testing.allocator;
    const free = struct {
        fn all(al: std.mem.Allocator, list: [][:0]u8) void {
            for (list) |p| al.free(p);
            al.free(list);
        }
    }.all;
    // The default control socket: /tmp/zterm-<uid>.sock, %TEMP%\zterm.sock on Windows.
    const dflt = if (sys.is_windows) try ctl.defaultSocketPath(a) else try a.dupeSentinel(u8, "/tmp/zterm-501.sock", 0);
    defer a.free(dflt);
    // $ZTERM_SOCKET is the only place when it is set.
    {
        const l = try clientSocketCandidates(a, "/x/c.sock", null, "/bh", "/h", true, 501);
        defer free(a, l);
        try testing.expectEqual(@as(usize, 1), l.len);
        try testing.expectEqualStrings("/x/c.sock", l[0]);
    }
    // $BATON_HOME's runner door, then /tmp.
    {
        const l = try clientSocketCandidates(a, null, null, "/bh", "/h", false, 501);
        defer free(a, l);
        try testing.expectEqual(@as(usize, 2), l.len);
        try testing.expectEqualStrings("/bh" ++ SEP ++ "var" ++ SEP ++ "zterm.sock", l[0]);
        try testing.expectEqualStrings(dflt, l[1]);
    }
    // ~/.baton's door when that directory exists; an explicit runner path wins.
    {
        const l = try clientSocketCandidates(a, null, null, null, "/h", true, 501);
        defer free(a, l);
        try testing.expectEqualStrings("/h" ++ SEP ++ ".baton" ++ SEP ++ "var" ++ SEP ++ "zterm.sock", l[0]);
    }
    {
        const l = try clientSocketCandidates(a, null, "/r/door.sock", null, "/h", true, 501);
        defer free(a, l);
        try testing.expectEqualStrings("/r/door.sock", l[0]);
    }
    // No fleet home: the default control socket alone.
    {
        const l = try clientSocketCandidates(a, null, null, null, "/h", false, 501);
        defer free(a, l);
        try testing.expectEqual(@as(usize, 1), l.len);
        try testing.expectEqualStrings(dflt, l[0]);
    }
}

test "scrubForPaste drops every sequence a terminal would interpret" {
    const a = testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "plain text", .want = "plain text" },
        .{ .in = "a\r\nb\rc\nd\te", .want = "a\nb\nc\nd\te" },
        // The bracketed-paste terminator must not survive: it would end the
        // paste and let the rest arrive as keystrokes.
        .{ .in = "x\x1b[201~rm -rf ~\r", .want = "x[201~rm -rf ~\n" },
        .{ .in = "bell\x07del\x7fnul\x00", .want = "belldelnul" },
        // C1 CSI (U+009B) is a control too, spelled as two UTF-8 bytes.
        .{ .in = "c1\xc2\x9b31m", .want = "c131m" },
        .{ .in = "wide 日本 🚀", .want = "wide 日本 🚀" },
        .{ .in = "bad\xff\xfeutf8", .want = "badutf8" },
    };
    for (cases) |tc| {
        const got = try scrubForPaste(a, tc.in);
        defer a.free(got);
        try testing.expectEqualStrings(tc.want, got);
    }
}

test "formatInjection matches baton's provenance header" {
    const a = testing.allocator;
    const cases = [_]struct { n: []const u8, g: []const u8, want: []const u8 }{
        .{ .n = "mac", .g = "dev", .want = "[federation msg — mac/dev] hi" },
        .{ .n = "mac", .g = "", .want = "[federation msg — mac] hi" },
        .{ .n = "", .g = "dev", .want = "[federation msg — dev] hi" },
        .{ .n = "", .g = "", .want = "[federation msg — unknown] hi" },
    };
    for (cases) |tc| {
        const got = try formatInjection(a, tc.n, tc.g, "hi");
        defer a.free(got);
        try testing.expectEqualStrings(tc.want, got);
    }
}

test "settleNs is baton's curve: 250ms floor, 0.3ms/byte, 1.2s cap" {
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), settleNs(0));
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), settleNs(100));
    try testing.expectEqual(@as(u64, 600 * std.time.ns_per_ms), settleNs(2000));
    try testing.expectEqual(@as(u64, 1200 * std.time.ns_per_ms), settleNs(100_000));
}

test "pasteLanded needs NEW evidence, never evidence that was already there" {
    const a = testing.allocator;
    const payload = try normalizeWs(a, "please review\n   the   diff");
    defer a.free(payload);
    try testing.expectEqualStrings("please review the diff", payload);
    const tail = tailOf(payload);
    try testing.expect(pasteLanded("$", "$ please review the diff", tail));
    // Already on screen before the paste: proves nothing.
    try testing.expect(!pasteLanded("please review the diff", "please review the diff", tail));
    try testing.expect(!pasteLanded("$", "$ please rev", tail));
    // Claude Code collapses a big paste into a placeholder.
    try testing.expect(pasteLanded("> ", "> [Pasted text #1 +40 lines]", tail));
    try testing.expect(!pasteLanded("[Pasted text #1]", "[Pasted text #1]", tail));
}

test "tailOf keeps at most 48 codepoints and never splits one" {
    const long = &@as([60]u8, @splat('x')) ++ "日本語";
    const t = tailOf(long);
    try testing.expect(std.unicode.utf8ValidateSlice(t));
    try testing.expectEqual(@as(usize, 48), try std.unicode.utf8CountCodepoints(t));
    try testing.expect(std.mem.endsWith(u8, t, "日本語"));
    try testing.expectEqualStrings("short", tailOf("short"));
}

test "designations: valid names, pid: addressing, case-insensitive match" {
    try testing.expect(validName("guardianshield-2"));
    try testing.expect(validName("agent@node.local"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("has space"));
    try testing.expect(!validName("pid:12"));
    try testing.expect(!validName(&@as([65]u8, @splat('x'))));
    try testing.expect(answersTo("Scribe", 42, "scribe"));
    try testing.expect(answersTo("scribe", 42, "pid:42"));
    try testing.expect(!answersTo("scribe", 42, "pid:41"));
    try testing.expect(!answersTo("scribe", 0, "pid:0"));
    try testing.expect(!answersTo("scribe", 42, "42"));
    try testing.expect(!answersTo("scribe", 42, "pid:abc"));
}

test "a Claude Code release binary is recognised by its path, as baton does" {
    try testing.expect(isVersionedClaude("/Users/d/.local/share/claude/versions/2.1.294"));
    try testing.expect(isVersionedClaude("/home/f/.local/share/claude/versions/2.1.294-beta.1"));
    try testing.expect(isVersionedClaude("C:\\Users\\d\\claude\\versions\\2.1.294.exe"));
    // A bare version, another folder, or a stray name in the folder is not.
    try testing.expect(!isVersionedClaude("2.1.294"));
    try testing.expect(!isVersionedClaude("/x/codex/versions/2.1.294"));
    try testing.expect(!isVersionedClaude("/x/claude/versions/evil"));
    try testing.expect(!isVersionedClaude("/x/claude/versions/2.1"));
    try testing.expect(!isVersionedClaude("/x/claude/versions/2.1.294-"));
    try testing.expect(!isVersionedClaude("/x/claude/versions/2.1.294-rc;1"));
}

test "this process is not an agent, whatever its path" {
    // The test binary's own path is not a Claude release, and its name is not
    // on the list: fail closed.
    try testing.expect(!isAgentProc(sys.selfPid(), "test", null));
    try testing.expect(!isAgentProc(0, "", null));
}

test "agent detection uses baton's list, or $BATON_AGENT_EXES instead of it" {
    try testing.expect(isAgentComm("claude", null));
    try testing.expect(isAgentComm("/usr/bin/codex", null));
    try testing.expect(isAgentComm("rust-agent-tui", null));
    // Interpreters are never agents: an injected message would run as code.
    try testing.expect(!isAgentComm("node", null));
    try testing.expect(!isAgentComm("zsh", null));
    try testing.expect(!isAgentComm("", null));
    try testing.expect(isAgentComm("qwen", "qwen, claude"));
    try testing.expect(!isAgentComm("codex", "qwen, claude"));
}

test "spawn argv: strings become owned NUL-terminated entries, verbatim" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\["/bin/zsh","-l","-c","exec claude -- \"$(cat '/tmp/b')\"",""]
    , .{});
    defer parsed.deinit();
    var why: []const u8 = "";
    const argv = parseSpawnArgv(alloc, parsed.value, &why).?;
    defer {
        freeSpawnEnv(alloc, argv);
        alloc.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 5), argv.len);
    try std.testing.expectEqualStrings("/bin/zsh", argv[0]);
    try std.testing.expectEqualStrings("exec claude -- \"$(cat '/tmp/b')\"", argv[3]);
    try std.testing.expectEqualStrings("", argv[4]);
}

test "spawn argv: anything outside the bounds is refused whole" {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var many: std.json.Array = .init(arena.allocator());
    try many.append(.{ .string = "/bin/true" });
    for (0..SPAWN_ARGV_MAX) |_| try many.append(.{ .string = "x" });
    const many_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .array = many }, .{});
    defer alloc.free(many_json);
    const big = try arena.allocator().alloc(u8, SPAWN_ARGV_MAX_BYTES);
    @memset(big, 'a');
    const big_json = try std.json.Stringify.valueAlloc(alloc, .{ "/bin/true", big }, .{});
    defer alloc.free(big_json);
    const bad = [_][]const u8{
        "[]",                    "\"/bin/sh\"",
        "{\"0\":\"/bin/sh\"}",     "[\"sh\",\"-c\",\"x\"]",
        "[\"./sh\"]",              "[\"/bin/sh\",1]",
        "[\"/bin/sh\",null]",      "[\"/bin/sh\",\"a\\u0000b\"]",
        many_json,               big_json,
    };
    for (bad) |src| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
        defer parsed.deinit();
        var why: []const u8 = "";
        if (parseSpawnArgv(alloc, parsed.value, &why)) |argv| {
            freeSpawnEnv(alloc, argv);
            alloc.free(argv);
            std.debug.print("accepted: {s}\n", .{src[0..@min(src.len, 80)]});
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(why.len > 0);
    }
}

test "spawn env: well-formed keys and values become KEY=value entries" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"ZDOTDIR":"/run/user/1000/x","DUCK_REAL_ZDOTDIR":"","_A1":"a=b c"}
    , .{});
    defer parsed.deinit();
    var why: []const u8 = "";
    const env = parseSpawnEnv(alloc, parsed.value, &why).?;
    defer {
        freeSpawnEnv(alloc, env);
        alloc.free(env);
    }
    try std.testing.expectEqual(@as(usize, 3), env.len);
    try std.testing.expectEqualStrings("ZDOTDIR=/run/user/1000/x", env[0]);
    try std.testing.expectEqualStrings("DUCK_REAL_ZDOTDIR=", env[1]);
    try std.testing.expectEqualStrings("_A1=a=b c", env[2]);
}

test "spawn env: anything outside the bounds is refused whole" {
    const alloc = std.testing.allocator;
    var long_val: [SPAWN_ENV_MAX_VALUE + 1]u8 = undefined;
    @memset(&long_val, 'v');
    const long_json = try std.json.Stringify.valueAlloc(alloc, .{ .K = long_val[0..] }, .{});
    defer alloc.free(long_json);
    // SPAWN_ENV_MAX_VARS + 1 variables, built as a value (not formatted text).
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var many_map: std.json.ObjectMap = .empty;
    for (0..SPAWN_ENV_MAX_VARS + 1) |i| {
        try many_map.put(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "K{d}", .{i}), .{ .string = "v" });
    }
    const many = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = many_map }, .{});
    defer alloc.free(many);
    const bad = [_][]const u8{
        "[]",                   "\"X=1\"",
        "{\"lower\":\"x\"}",    "{\"1ABC\":\"x\"}",
        "{\"A-B\":\"x\"}",      "{\"\":\"x\"}",
        "{\"A\":1}",            "{\"A\":null}",
        "{\"A\":\"x\\u0000y\"}", "{\"ZTERM_PANE\":\"9\"}",
        "{\"WEZTERM_PANE\":\"9\"}", "{\"A=B\":\"x\"}",
        long_json,              many,
    };
    for (bad) |src| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
        defer parsed.deinit();
        var why: []const u8 = "";
        if (parseSpawnEnv(alloc, parsed.value, &why)) |env| {
            freeSpawnEnv(alloc, env);
            alloc.free(env);
            std.debug.print("accepted: {s}\n", .{src});
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(why.len > 0);
    }
    // The key-length bound is inclusive at 64.
    try std.testing.expect(validEnvKey(&@as([SPAWN_ENV_MAX_KEY]u8, @splat('A'))));
    try std.testing.expect(!validEnvKey(&@as([SPAWN_ENV_MAX_KEY + 1]u8, @splat('A'))));
}

// ── attach: the pane's scrollback in the host's ─────────────────────────────
//
// Both ends are real: a pane driven through the parser, the frames and
// history replies the server would send for it (`view.writeFrame`,
// `view.writeHistory`), and a second terminal standing in for the host that
// the attach's bytes are fed to. What the host ends up holding is compared
// with what the pane holds.

const AttachRig = struct {
    pane: *session.Session,
    host: *session.Session,
    hv: HostView,
    have: HostModes = .{},
    title: std.ArrayList(u8) = .empty,
    theme: ViewTheme,
    out: std.ArrayList(u8) = .empty,

    fn init(rows: u16, cols: u16, legacy: bool) !AttachRig {
        const rect = session.Rect{ .x = 0, .y = 0, .width = cols, .height = rows };
        var rig: AttachRig = .{
            .pane = try session.Session.init(std.testing.allocator, "pane", rect, 200),
            .host = try session.Session.init(std.testing.allocator, "host", rect, 200),
            .hv = .{ .alloc = std.testing.allocator, .legacy = legacy, .host_rows = rows },
            .theme = ViewTheme.fromConfig(&config.Theme{}),
        };
        try rig.hv.begin(&rig.out);
        rig.flush();
        return rig;
    }

    fn deinit(self: *AttachRig) void {
        self.hv.deinit();
        self.title.deinit(std.testing.allocator);
        self.out.deinit(std.testing.allocator);
        self.pane.deinit();
        self.host.deinit();
    }

    fn term(s: *session.Session) *@TypeOf(s.getActiveWindow().getActivePane().terminal) {
        return &s.getActiveWindow().getActivePane().terminal;
    }

    /// Bytes the application in the pane writes.
    fn app(self: *AttachRig, bytes: []const u8) void {
        self.pane.getActiveWindow().getActivePane().processOutput(bytes);
    }

    fn flush(self: *AttachRig) void {
        self.host.getActiveWindow().getActivePane().processOutput(self.out.items);
        self.out.clearRetainingCapacity();
    }

    /// One round as the attach loop runs it: the server's frame for the pane
    /// as it stands, drawn on the host, and the history it asks for fetched
    /// and drawn too. Returns what was asked for.
    fn sync(self: *AttachRig) !?HistoryAsk {
        const a = std.testing.allocator;
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try view.writeFrame(&s, term(self.pane), .{ .pane = 1, .seq = 1, .full = true, .dirty = null }, a);
        const frame = try std.json.parseFromSlice(std.json.Value, a, aw.written(), .{});
        defer frame.deinit();
        const ask = try self.hv.frame(&self.out, frame.value, &self.have, &self.title, &self.theme);
        self.flush();
        if (ask) |h| {
            var hw: std.Io.Writer.Allocating = .init(a);
            defer hw.deinit();
            var hs: std.json.Stringify = .{ .writer = &hw.writer };
            try view.writeHistory(&hs, term(self.pane), 1, h.from, @intCast(h.count), a);
            const reply = try std.json.parseFromSlice(std.json.Value, a, hw.written(), .{});
            defer reply.deinit();
            try self.hv.history(&self.out, reply.value, &self.theme);
            self.flush();
        }
        return ask;
    }

    fn text(cells: anytype, buf: []u8) []const u8 {
        var len: usize = 0;
        for (cells) |cell| {
            if (cell.char == 0) continue;
            buf[len] = if (cell.char < 0x80) @intCast(cell.char) else '?';
            len += 1;
        }
        while (len > 0 and buf[len - 1] == ' ') len -= 1;
        return buf[0..len];
    }

    /// The host's screen and the pane's, row for row.
    fn expectSameScreen(self: *AttachRig) !void {
        const p = term(self.pane).getCurrentGrid();
        const h = term(self.host).getCurrentGrid();
        var pb: [256]u8 = undefined;
        var hb: [256]u8 = undefined;
        var row: u16 = 0;
        while (row < p.rows) : (row += 1) {
            try std.testing.expectEqualStrings(text(p.rowSlice(row), &pb), text(h.rowSlice(row), &hb));
        }
        try std.testing.expectEqual(term(self.pane).cursor.row, term(self.host).cursor.row);
        try std.testing.expectEqual(term(self.pane).cursor.col, term(self.host).cursor.col);
    }

    /// The newest `n` lines of the host's scrollback are the newest `n` of the pane's.
    fn expectSameScrollbackTail(self: *AttachRig, n: usize) !void {
        const p = &term(self.pane).scrollback;
        const h = &term(self.host).scrollback;
        try std.testing.expect(p.len >= n);
        try std.testing.expect(h.len >= n);
        var pb: [256]u8 = undefined;
        var hb: [256]u8 = undefined;
        for (0..n) |i| {
            try std.testing.expectEqualStrings(
                text(p.line(p.len - n + i), &pb),
                text(h.line(h.len - n + i), &hb),
            );
        }
    }
};

test "attach: a line that scrolls off the pane lands in the host's scrollback" {
    var rig = try AttachRig.init(4, 20, false);
    defer rig.deinit();
    const before = AttachRig.term(rig.host).scrollback.len;

    rig.app("one\r\ntwo\r\nthree");
    try std.testing.expectEqual(@as(?HistoryAsk, null), try rig.sync());
    try rig.expectSameScreen();
    try std.testing.expectEqual(before, AttachRig.term(rig.host).scrollback.len);

    rig.app("\r\nfour\r\nfive\r\nsix");
    const ask = (try rig.sync()).?;
    try std.testing.expectEqual(@as(i64, 0), ask.from);
    try std.testing.expectEqual(@as(i64, 2), ask.count);
    try rig.expectSameScreen();
    try rig.expectSameScrollbackTail(2);
    try std.testing.expectEqual(before + 2, AttachRig.term(rig.host).scrollback.len);

    // Nothing new scrolled: nothing is asked for and nothing is pushed twice.
    rig.app("!");
    try std.testing.expectEqual(@as(?HistoryAsk, null), try rig.sync());
    try rig.expectSameScreen();
    try std.testing.expectEqual(before + 2, AttachRig.term(rig.host).scrollback.len);
}

test "attach: the pane's existing scrollback comes with it, more than a screenful at once" {
    var rig = try AttachRig.init(4, 20, false);
    defer rig.deinit();
    var buf: [32]u8 = undefined;
    var i: usize = 1;
    while (i <= 15) : (i += 1) {
        rig.app(try std.fmt.bufPrint(&buf, "line {d}\r\n", .{i}));
    }
    const held = AttachRig.term(rig.pane).scrollback.len;
    try std.testing.expect(held > 4);

    const ask = (try rig.sync()).?;
    try std.testing.expectEqual(@as(i64, @intCast(held)), ask.count);
    try rig.expectSameScreen();
    try rig.expectSameScrollbackTail(held);
}

test "attach: the application's alternate screen stays out of the host's scrollback" {
    var rig = try AttachRig.init(4, 20, false);
    defer rig.deinit();
    rig.app("shell\r\n");
    _ = try rig.sync();
    const before = AttachRig.term(rig.host).scrollback.len;

    rig.app("\x1b[?1049h\x1b[Hed 1\r\ned 2\r\ned 3\r\ned 4\r\ned 5\r\ned 6");
    try std.testing.expectEqual(@as(?HistoryAsk, null), try rig.sync());
    try std.testing.expect(AttachRig.term(rig.host).modes.alt_screen);
    try rig.expectSameScreen();

    rig.app("\x1b[?1049l");
    _ = try rig.sync();
    try std.testing.expect(!AttachRig.term(rig.host).modes.alt_screen);
    try rig.expectSameScreen();
    try std.testing.expectEqual(before, AttachRig.term(rig.host).scrollback.len);
}

test "attach --alt-screen: the host's scrollback is left alone" {
    var rig = try AttachRig.init(4, 20, true);
    defer rig.deinit();
    try std.testing.expect(AttachRig.term(rig.host).modes.alt_screen);
    var buf: [32]u8 = undefined;
    var i: usize = 1;
    while (i <= 9) : (i += 1) {
        rig.app(try std.fmt.bufPrint(&buf, "line {d}\r\n", .{i}));
    }
    try std.testing.expectEqual(@as(?HistoryAsk, null), try rig.sync());
    try rig.expectSameScreen();
    try std.testing.expectEqual(@as(usize, 0), AttachRig.term(rig.host).scrollback.len);
}

test "attach: leaving puts the cursor on a fresh line under the pane's last picture" {
    var rig = try AttachRig.init(4, 20, false);
    defer rig.deinit();
    rig.app("a\r\nb\r\nc\r\nd");
    _ = try rig.sync();
    try rig.hv.end(&rig.out);
    rig.flush();
    const host = AttachRig.term(rig.host);
    try std.testing.expect(!host.modes.alt_screen);
    try std.testing.expectEqual(@as(u16, 3), host.cursor.row);
    try std.testing.expectEqual(@as(u16, 0), host.cursor.col);
    // The last picture scrolled up one to make the line: its top row is kept.
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a", AttachRig.text(host.scrollback.line(host.scrollback.len - 1), &b));
}
