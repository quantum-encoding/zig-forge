//! C ABI for zterm_plex — in-process embedding surface (libzterm_plex).
//!
//! This is the libghostty-style interface: a host application (e.g. a Swift /
//! SwiftUI front-end) links the static library and drives the multiplexer core
//! directly in-process — no socket hop. The PTY + VT100 emulator run inside the
//! caller's address space; the host owns the run loop and the GPU/text render.
//!
//! Threading: the global session registry (create / attach / detach / destroy /
//! list) is mutex-guarded and safe to call from any thread. Per-session calls
//! (pump / drain / feed / send / grid accessors) are NOT internally locked — a
//! single session handle must be driven from one thread at a time, which is the
//! natural model when each session is bound to one UI surface.
//!
//! "Attach / detach" here is in-process session lifecycle: a session created via
//! `zterm_create` is registered under a u64 id and keeps running (its shell stays
//! alive, its grid stays intact) until `zterm_destroy`. `zterm_detach` releases the
//! caller's logical hold without tearing anything down; `zterm_attach` re-acquires
//! the handle by id. This lets a host surface detach and a later surface reattach
//! to the same live session — the embedded analogue of `tmux attach`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const session = @import("session.zig");
const terminal = @import("terminal.zig");
const config = @import("config.zig");
const url = @import("url.zig");
const pty = @import("pty.zig");
const gfx = @import("graphics.zig");
const sys = @import("sys.zig");
const view = @import("view.zig");

const is_windows = builtin.os.tag == .windows;

/// libc malloc-backed allocator — the standard choice for a C-linked library.
const alloc = std.heap.c_allocator;

/// Zig 0.16-compatible mutex backed by pthread (this toolchain's std has no
/// std.Thread.Mutex; the repo convention is to wrap pthread directly). An
/// SRWLOCK on Windows (pty.Mutex there).
const Mutex = if (is_windows) pty.Mutex else struct {
    inner: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

    pub fn lock(self: *Mutex) void {
        _ = std.c.pthread_mutex_lock(&self.inner);
    }

    pub fn unlock(self: *Mutex) void {
        _ = std.c.pthread_mutex_unlock(&self.inner);
    }
};

const VERSION = "0.2.0";
const DEFAULT_SCROLLBACK: u32 = 10_000;
const READ_CHUNK = 65536;

// =============================================================================
// Handle + global registry
// =============================================================================

/// Opaque session handle exposed to C as `zterm_session*`.
pub const ZtermSession = struct {
    id: u64,
    sess: *session.Session,
    attached: bool,
    /// Latched when `zterm_drain` sees a pane's child go away (EOF or POLLHUP
    /// plus a dead process). Read-and-clear via `zterm_take_exit` — without it
    /// a dead shell leaves its last grid on screen and reads exactly like an
    /// idle one, which in a cockpit of agent panes is indistinguishable from
    /// "still thinking".
    child_exited: bool = false,
    exit_code: c_int = 0,
    exit_signal: c_int = 0,
    /// The one viewer `zterm_view_frame` encodes for (see "View protocol").
    view: ViewState = .{},
};

/// What `zterm_view_frame` last told its viewer, so the next frame carries
/// only what changed since.
const ViewState = struct {
    seq: u64 = 0,
    /// Rows changed since the last frame handed out.
    dirty: std.DynamicBitSetUnmanaged = .{},
    /// Nothing sent yet, or the grid's size or screen changed: every row.
    full: bool = true,
    rows: u16 = 0,
    cols: u16 = 0,
    alt_screen: bool = false,
    /// A digest of the frame's cursor, modes and title, which every frame
    /// carries: a change in any of them is a frame even with no row dirty.
    chrome: u64 = 0,
};

var registry: std.AutoHashMapUnmanaged(u64, *ZtermSession) = .empty;
var registry_mutex: Mutex = .{};
var next_id: u64 = 1;

fn defaultShell() []const u8 {
    // Windows: the command interpreter, as every console host starts one.
    if (is_windows) return sys.getenv("COMSPEC") orelse "C:\\Windows\\System32\\cmd.exe";
    if (std.c.getenv("SHELL")) |s| {
        const slice = std.mem.sliceTo(s, 0);
        if (slice.len > 0) return slice;
    }
    // A service (systemd --user, launchd) need not carry $SHELL; the user's
    // login shell is still on record. Without this a zterm started as a
    // service would hand every pane /bin/bash regardless of the account.
    if (std.c.getpwuid(std.c.getuid())) |pw| {
        if (pw.shell) |sh| {
            const slice = std.mem.sliceTo(sh, 0);
            if (slice.len > 0 and slice[0] == '/') return slice;
        }
    }
    // Sensible fallbacks: zsh is the macOS default login shell since 10.15.
    return if (builtin.os.tag.isDarwin()) "/bin/zsh" else "/bin/bash";
}

/// This process's environment, "NAME=value" entries. Windows keeps its
/// environment as UTF-16; it is converted once (pty_windows.environ).
fn processEnviron() [*:null]const ?[*:0]const u8 {
    if (is_windows) {
        const empty = struct {
            const list = [_:null]?[*:0]const u8{};
        };
        return @import("pty_windows.zig").environ() catch &empty.list;
    }
    return std.c.environ;
}

fn activePane(h: *ZtermSession) *session.Pane {
    return h.sess.getActiveWindow().getActivePane();
}

/// Environment for spawned shells: the host process environment with TERM /
/// COLORTERM forced to advertise this emulator's real capabilities (xterm-
/// compatible, truecolor SGR). A GUI host launched from the Dock has no TERM
/// at all, so without this every program in the PTY detects a dumb terminal
/// and emits zero color. Built once; lives for the process lifetime.
var child_env: ?[*:null]const ?[*:0]const u8 = null;
var child_env_mutex: Mutex = .{};

fn childEnviron() [*:null]const ?[*:0]const u8 {
    child_env_mutex.lock();
    defer child_env_mutex.unlock();
    if (child_env) |e| return e;

    const src = processEnviron();
    var n: usize = 0;
    while (src[n] != null) : (n += 1) {}

    // Worst case: every host entry kept + 2 forced vars + NULL terminator.
    const buf = alloc.alloc(?[*:0]const u8, n + 3) catch return src;
    var i: usize = 0;
    for (0..n) |j| {
        const entry = std.mem.sliceTo(src[j].?, 0);
        if (std.mem.startsWith(u8, entry, "TERM=")) continue;
        if (std.mem.startsWith(u8, entry, "COLORTERM=")) continue;
        buf[i] = src[j];
        i += 1;
    }
    buf[i] = "TERM=xterm-256color";
    buf[i + 1] = "COLORTERM=truecolor";
    buf[i + 2] = null;
    const env: [*:null]const ?[*:0]const u8 = @ptrCast(buf.ptr);
    child_env = env;
    return env;
}

// =============================================================================
// C-visible data layout
// =============================================================================

/// Color encoding for a cell channel. Mirrors `terminal.CellColor`.
pub const ColorKind = enum(u8) {
    default = 0,
    indexed = 1,
    rgb = 2,
};

/// A single terminal cell, flattened for C consumers. Matches `zterm_cell` in
/// include/zterm_plex.h. `attrs` is the bit-for-bit `CellAttrs` byte:
///   bit0 bold, bit1 dim, bit2 italic, bit3 underline,
///   bit4 blink, bit5 inverse, bit6 invisible, bit7 strikethrough.
pub const CCell = extern struct {
    ch: u32, // Unicode codepoint
    fg_kind: u8,
    fg_idx: u8,
    fg_r: u8,
    fg_g: u8,
    fg_b: u8,
    bg_kind: u8,
    bg_idx: u8,
    bg_r: u8,
    bg_g: u8,
    bg_b: u8,
    attrs: u8,
    width: u8, // 1, or 2 for wide (CJK) glyphs
};

fn fillColor(col: terminal.CellColor, kind: *u8, idx: *u8, r: *u8, g: *u8, b: *u8) void {
    switch (col) {
        .default => {
            kind.* = @intFromEnum(ColorKind.default);
            idx.* = 0;
            r.* = 0;
            g.* = 0;
            b.* = 0;
        },
        .indexed => |i| {
            kind.* = @intFromEnum(ColorKind.indexed);
            idx.* = i;
            r.* = 0;
            g.* = 0;
            b.* = 0;
        },
        .rgb => |c| {
            kind.* = @intFromEnum(ColorKind.rgb);
            idx.* = 0;
            r.* = c.r;
            g.* = c.g;
            b.* = c.b;
        },
    }
}

// =============================================================================
// Deprecated names
// =============================================================================

/// The ABI's names before it became `zterm_*`. Each is exported a second time
/// under its old `tmux_*` symbol so a host built against the old header keeps
/// linking for one release; new code calls the `zterm_*` names. Remove after
/// the next release (CosmicDuckOS and older aiconductor branches still link
/// the old names).
const deprecated_tmux_names = [_][]const u8{
    "version",
    "create",
    "attach",
    "detach",
    "destroy",
    "id",
    "is_attached",
    "list",
    "pty_fd",
    "pump",
    "drain",
    "take_exit",
    "feed",
    "send",
    "resize",
    "is_alive",
    "grid_size",
    "read_cells",
    "modes",
    "sync_suppressed",
    "cursor_style",
    "take_bell",
    "take_clipboard",
    "take_responses",
    "title",
    "mouse",
    "cursor",
    "scroll",
    "pane_scroll",
    "pane_lines",
    "pane_read_line",
    "pane_scroll_to",
    "scroll_offset",
    "split",
    "new_window",
    "select_window",
    "window_count",
    "focus_next_pane",
    "window_size",
    "pane_count",
    "pane_rect",
    "pane_is_active",
    "focus_pane",
    "pane_pty_fd",
    "pane_cursor",
    "pane_read_cells",
    "close_pane",
    "resize_split",
    "set_theme_text",
    "reset_theme",
    "get_theme",
    "find_urls",
    "bracketed_paste",
    "paste",
    "placement_count",
    "placement_at",
    "image_data",
    "graphics_generation",
    "take_freed_images",};

comptime {
    for (deprecated_tmux_names) |n| {
        @export(&@field(@This(), "zterm_" ++ n), .{ .name = "tmux_" ++ n });
    }
}

// =============================================================================
// Lifecycle
// =============================================================================

/// Library version string ("MAJOR.MINOR.PATCH"), NUL-terminated, static.
pub export fn zterm_version() [*:0]const u8 {
    return VERSION;
}

/// Create a session: allocates a `rows`x`cols` terminal and spawns `shell`
/// (NULL → $SHELL, else /bin/zsh on macOS, /bin/bash elsewhere) in its first
/// pane. The session is registered under a new id (written to `out_id` if
/// non-NULL). Returns the handle, or NULL on failure. rows/cols of 0 default
/// to 24/80.
pub export fn zterm_create(rows: u16, cols: u16, shell: ?[*:0]const u8, out_id: ?*u64) ?*ZtermSession {
    return createIn(rows, cols, if (shell) |s| std.mem.sliceTo(s, 0) else null, null, false, &.{}, out_id);
}

/// As `zterm_create`, with the shell started in the directory `cwd` instead
/// of this process's own (an app's working directory is rarely where a
/// person expects a shell to open). `cwd` must be an absolute path of at
/// most `std.fs.max_path_bytes` bytes (anything else: NULL); a NULL `cwd` is
/// `zterm_create`. The caller checks the directory exists and can be
/// entered: one that can't makes the shell exit 126 at once, a session whose
/// pane is dead, not a NULL.
pub export fn zterm_create_in(rows: u16, cols: u16, shell: ?[*:0]const u8, cwd: ?[*:0]const u8, out_id: ?*u64) ?*ZtermSession {
    const dir: ?[]const u8 = if (cwd) |c| std.mem.sliceTo(c, 0) else null;
    if (dir) |d| {
        if (d.len > std.fs.max_path_bytes or !std.fs.path.isAbsolute(d)) return null;
    }
    return createIn(rows, cols, if (shell) |s| std.mem.sliceTo(s, 0) else null, dir, false, &.{}, out_id);
}

/// Create a session whose first pane runs `argv[0..argc]` as its own process:
/// no shell is started and nothing is typed. `argv[0]` must be an absolute
/// path (it is exec'd without a PATH search). Otherwise as `zterm_create`.
/// Returns NULL when argc is 0, an entry is NULL, or the spawn fails.
pub export fn zterm_create_argv(rows: u16, cols: u16, argv: ?[*]const ?[*:0]const u8, argc: usize, out_id: ?*u64) ?*ZtermSession {
    const v = argv orelse return null;
    if (argc == 0 or argc > 4096) return null;
    const list = alloc.alloc([:0]const u8, argc) catch return null;
    defer alloc.free(list);
    for (0..argc) |i| {
        const entry = v[i] orelse return null;
        list[i] = std.mem.sliceTo(entry, 0);
    }
    if (!std.fs.path.isAbsolute(list[0])) return null;
    return createInArgv(rows, cols, list, null, false, &.{}, null, out_id);
}

/// Pane-identity variables a child must not inherit from whatever started
/// this process: a stale one names somebody else's pane.
const PANE_ENV_KEYS = [_][]const u8{ "ZTERM_PANE=", "WEZTERM_PANE=", OWNER_KEY };
/// The agent session a pane belongs to, so what it spawns can name the same one.
const OWNER_KEY = "BATON_OWNER_SESSION=";

/// Whether two "KEY=value" entries name the same variable.
fn sameEnvKey(a: []const u8, b: []const u8) bool {
    const ka = a[0 .. std.mem.indexOfScalar(u8, a, '=') orelse a.len];
    const kb = b[0 .. std.mem.indexOfScalar(u8, b, '=') orelse b.len];
    return std.mem.eql(u8, ka, kb);
}

/// The environment for ONE spawn that exports `ZTERM_PANE=<id>`: the shared
/// child environment minus any inherited pane identity, plus this pane's.
/// The parent may free it as soon as the spawn returns: fork gave the child
/// its own copy before execve read it.
const SpawnEnv = struct {
    env: [:null]?[*:0]const u8,
    own: [:0]u8,
    owner: ?[:0]u8,

    /// `extra` are whole "KEY=value" entries the caller validated; each
    /// replaces an inherited entry with the same key. They are borrowed, and
    /// must outlive the spawn.
    fn init(id: u64, extra: []const [:0]const u8, owner_id: ?[]const u8) ?SpawnEnv {
        const base = childEnviron();
        var n: usize = 0;
        while (base[n] != null) : (n += 1) {}
        const own = std.fmt.allocPrintSentinel(alloc, "ZTERM_PANE={d}", .{id}, 0) catch return null;
        const owner: ?[:0]u8 = if (owner_id) |w| (std.fmt.allocPrintSentinel(alloc, OWNER_KEY ++ "{s}", .{w}, 0) catch {
            alloc.free(own);
            return null;
        }) else null;
        // n inherited + extra + ours; allocSentinel adds the terminating null.
        const env = alloc.allocSentinel(?[*:0]const u8, n + extra.len + 2, null) catch {
            alloc.free(own);
            if (owner) |w| alloc.free(w);
            return null;
        };
        var i: usize = 0;
        outer: for (0..n) |j| {
            const entry = std.mem.sliceTo(base[j].?, 0);
            for (PANE_ENV_KEYS) |k| if (std.mem.startsWith(u8, entry, k)) continue :outer;
            for (extra) |e| if (sameEnvKey(entry, e)) continue :outer;
            env[i] = base[j];
            i += 1;
        }
        for (extra) |e| {
            env[i] = e.ptr;
            i += 1;
        }
        env[i] = own.ptr;
        i += 1;
        if (owner) |w| {
            env[i] = w.ptr;
            i += 1;
        }
        // Dropped inherited entries leave slots; null them so execve stops at the first.
        while (i < env.len) : (i += 1) env[i] = null;
        return .{ .env = env, .own = own, .owner = owner };
    }

    fn deinit(self: SpawnEnv) void {
        alloc.free(self.env);
        alloc.free(self.own);
        if (self.owner) |w| alloc.free(w);
    }
};

/// `zterm_create`, with the shell started in `cwd` (null = inherit this
/// process's): what the headless `zterm server` uses for a per-pane start
/// directory, and what `zterm_create_in` exposes to C. The caller validates
/// `cwd`: a directory
/// the child cannot enter makes the shell exit 126 immediately (see
/// `Pty.spawnIn`), which is a live-but-dead pane rather than a clean error.
///
/// `export_pane_id` puts `ZTERM_PANE=<id>` in the shell's environment (and
/// drops any inherited ZTERM_PANE / WEZTERM_PANE), so a program in the pane —
/// an agent's SessionStart hook registering itself — knows which pane it is.
/// Only the zterm server asks for it: a host app embedding this library has
/// its own addressing, and its terminals must not claim to be zterm panes.
///
/// `extra_env` ("KEY=value", validated by the caller) is added to that pane's
/// environment only, replacing inherited entries of the same keys; it is
/// applied only with `export_pane_id` (the server path).
pub fn createIn(rows: u16, cols: u16, shell: ?[]const u8, cwd: ?[]const u8, export_pane_id: bool, extra_env: []const [:0]const u8, out_id: ?*u64) ?*ZtermSession {
    return createWith(rows, cols, shell, &.{}, cwd, export_pane_id, extra_env, null, out_id);
}

/// `createIn` with a program instead of a login shell: `argv` runs as the
/// pane's own process (`Pane.spawnArgvIn`; `argv[0]` absolute). An empty
/// `argv` starts the login shell, exactly as `createIn`. `owner` (validated by
/// the caller) is exported as `BATON_OWNER_SESSION`, on the same terms as
/// `extra_env`.
pub fn createInArgv(rows: u16, cols: u16, argv: []const [:0]const u8, cwd: ?[]const u8, export_pane_id: bool, extra_env: []const [:0]const u8, owner: ?[]const u8, out_id: ?*u64) ?*ZtermSession {
    return createWith(rows, cols, null, argv, cwd, export_pane_id, extra_env, owner, out_id);
}

fn createWith(rows: u16, cols: u16, shell: ?[]const u8, argv: []const [:0]const u8, cwd: ?[]const u8, export_pane_id: bool, extra_env: []const [:0]const u8, owner: ?[]const u8, out_id: ?*u64) ?*ZtermSession {
    const r: u16 = if (rows == 0) 24 else rows;
    const co: u16 = if (cols == 0) 80 else cols;
    const rect = session.Rect{ .x = 0, .y = 0, .width = co, .height = r };

    const sess = session.Session.init(alloc, "0", rect, DEFAULT_SCROLLBACK) catch return null;

    // The id is reserved BEFORE the spawn so the shell can be told it. A
    // failed spawn burns one id; ids only ever need to be unique.
    registry_mutex.lock();
    const id = next_id;
    next_id += 1;
    registry_mutex.unlock();

    const pane = sess.getActiveWindow().getActivePane();
    const shell_path: []const u8 = shell orelse defaultShell();
    if (export_pane_id) {
        const se = SpawnEnv.init(id, extra_env, owner) orelse {
            sess.deinit();
            return null;
        };
        defer se.deinit();
        const spawned = if (argv.len > 0)
            pane.spawnArgvIn(alloc, argv, se.env.ptr, cwd)
        else
            pane.spawnIn(shell_path, se.env.ptr, cwd);
        spawned catch {
            sess.deinit();
            return null;
        };
    } else {
        const spawned = if (argv.len > 0)
            pane.spawnArgvIn(alloc, argv, childEnviron(), cwd)
        else
            pane.spawnIn(shell_path, childEnviron(), cwd);
        spawned catch {
            sess.deinit();
            return null;
        };
    }
    // Splits and new windows reuse the session's shell; a program session
    // records none, so its later panes get the default shell.
    if (argv.len == 0) sess.setShell(shell_path) catch {
        sess.deinit();
        return null;
    };

    const handle = alloc.create(ZtermSession) catch {
        sess.deinit();
        return null;
    };

    registry_mutex.lock();
    defer registry_mutex.unlock();

    handle.* = .{ .id = id, .sess = sess, .attached = true };
    registry.put(alloc, id, handle) catch {
        alloc.destroy(handle);
        sess.deinit();
        return null;
    };
    if (out_id) |o| o.* = id;
    return handle;
}

/// Re-acquire a live session by id. Returns the existing handle (marking it
/// attached) or NULL if no session with that id is registered.
pub export fn zterm_attach(id: u64) ?*ZtermSession {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const handle = registry.get(id) orelse return null;
    handle.attached = true;
    return handle;
}

/// Release the caller's logical hold on a session without tearing it down: the
/// shell keeps running and the grid is preserved for a later `zterm_attach`.
pub export fn zterm_detach(handle: ?*ZtermSession) void {
    const h = handle orelse return;
    registry_mutex.lock();
    defer registry_mutex.unlock();
    h.attached = false;
}

/// Destroy a session: terminates the shell, frees the terminal, and removes the
/// session from the registry. The handle is invalid after this call.
pub export fn zterm_destroy(handle: ?*ZtermSession) void {
    const h = handle orelse return;
    registry_mutex.lock();
    _ = registry.remove(h.id);
    registry_mutex.unlock();
    h.sess.deinit();
    h.view.dirty.deinit(alloc);
    alloc.destroy(h);
}

/// The session's registry id (0 if handle is NULL).
pub export fn zterm_id(handle: ?*ZtermSession) u64 {
    const h = handle orelse return 0;
    return h.id;
}

/// Whether the session is currently attached (1) or detached (0).
pub export fn zterm_is_attached(handle: ?*ZtermSession) bool {
    const h = handle orelse return false;
    return h.attached;
}

/// Enumerate live session ids. Writes up to `max` ids into `out_ids` (may be
/// NULL to just count) and returns the total number of live sessions (which may
/// exceed `max`).
pub export fn zterm_list(out_ids: ?[*]u64, max: usize) usize {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    var i: usize = 0;
    var it = registry.valueIterator();
    while (it.next()) |hp| {
        if (out_ids) |buf| {
            if (i < max) buf[i] = hp.*.id;
        }
        i += 1;
    }
    return i;
}

// =============================================================================
// I/O
// =============================================================================

/// The PTY master fd of the active pane (-1 if none). The host can register it
/// with a readability source (DispatchSource / kqueue) and call `zterm_drain`
/// when it fires, instead of polling via `zterm_pump`.
pub export fn zterm_pty_fd(handle: ?*ZtermSession) c_int {
    const h = handle orelse return -1;
    const fd = activePane(h).getFd() orelse return -1;
    return @intCast(fd);
}

/// Wait up to `timeout_ms` for PTY output on the active pane, then read one
/// chunk and run it through the VT emulator. Returns bytes processed, 0 on
/// timeout/no-data, or -1 on error (no PTY / read failure / EOF).
pub export fn zterm_pump(handle: ?*ZtermSession, timeout_ms: c_int) c_long {
    const h = handle orelse return -1;
    const pane = activePane(h);
    const fd = pane.getFd() orelse return -1;

    var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
    const n = sys.poll(&fds, timeout_ms) catch return -1;
    if (n == 0 or (fds[0].revents & sys.POLL.IN) == 0) return 0;

    var buf: [READ_CHUNK]u8 = undefined;
    // The master is non-blocking, so a spurious wakeup after poll reports
    // WouldBlock — that is "no data", not a failure.
    const r = pane.readOutput(&buf) catch |err| {
        if (err == error.WouldBlock) return 0;
        return -1;
    };
    if (r == 0) return 0;
    pane.processOutput(buf[0..r]);
    return @intCast(r);
}

/// Drain all currently-available PTY output (non-blocking) from EVERY pane of
/// the active window, feeding each pane's VT emulator. Returns total bytes
/// processed (0 if nothing was ready). Draining only the focused pane would
/// stall background split panes on a full PTY buffer — the multiplexer's one
/// job is that it doesn't.
pub export fn zterm_drain(handle: ?*ZtermSession) c_long {
    const h = handle orelse return -1;
    const w = h.sess.getActiveWindow();

    var total: c_long = 0;
    var buf: [READ_CHUNK]u8 = undefined;
    for (w.panes.items) |pane| {
        const fd = pane.getFd() orelse continue;
        while (true) {
            var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
            const n = sys.poll(&fds, 0) catch break;
            if (n == 0) break;
            // HUP arrives unrequested. It and a 0-byte read are both EOF on
            // the master: the slave side has no writer left, i.e. the child is
            // gone. Confirm with waitpid before latching, because a
            // still-running child that merely closed stdout is not an exit.
            const hup = (fds[0].revents & (sys.POLL.HUP | sys.POLL.ERR)) != 0;
            if ((fds[0].revents & sys.POLL.IN) == 0) {
                if (hup) noteIfExited(h, pane);
                break;
            }
            const r = pane.readOutput(&buf) catch break;
            if (r == 0) {
                noteIfExited(h, pane);
                break;
            }
            pane.processOutput(buf[0..r]);
            total += @intCast(r);
        }
    }
    return total;
}

/// Latch a pane's child exit onto the session, once. `isAlive` does the reap,
/// so the status is available immediately afterwards.
fn noteIfExited(h: *ZtermSession, pane: *session.Pane) void {
    if (pane.exit_reported) return; // this pane's exit is already the host's
    if (pane.isAlive()) return; // EOF without an exit — nothing to report
    const st = pane.exitStatus() orelse session.Pane.PtyExitStatus{};
    pane.exit_reported = true;
    h.child_exited = true;
    h.exit_code = st.code;
    h.exit_signal = st.signal;
}

/// Whether a pane's shell has exited since the last call (read-and-clear).
/// Writes the exit code and terminating signal (0 = not signalled) when
/// non-null. The host should stop its PTY sources and mark the pane dead —
/// `zterm_drain` will not report it twice.
pub export fn zterm_take_exit(handle: ?*ZtermSession, out_code: ?*c_int, out_signal: ?*c_int) bool {
    const h = handle orelse return false;
    if (!h.child_exited) return false;
    if (out_code) |p| p.* = h.exit_code;
    if (out_signal) |p| p.* = h.exit_signal;
    h.child_exited = false;
    return true;
}

/// Feed raw bytes straight into the VT emulator, bypassing the PTY. This drives
/// the emulator core directly — used for deterministic throughput benchmarking
/// and for replaying captured output. No effect if handle/data is NULL.
pub export fn zterm_feed(handle: ?*ZtermSession, data: ?[*]const u8, len: usize) void {
    const h = handle orelse return;
    const d = data orelse return;
    activePane(h).processOutput(d[0..len]);
}

/// Send input (keystrokes) to the active pane's shell.
///
/// Returns bytes ACTUALLY written, or -1 on error. A short return means the
/// child stopped reading and the write hit its stall budget (see `Pty.write`);
/// the caller owns the remainder. Keystroke-sized sends never go short.
pub export fn zterm_send(handle: ?*ZtermSession, data: ?[*]const u8, len: usize) c_long {
    const h = handle orelse return -1;
    const d = data orelse return -1;
    const pane = activePane(h);
    pane.terminal.scrollback_offset = 0; // typing snaps the view to the live bottom
    const n = pane.writeInput(d[0..len]) catch return -1;
    return @intCast(n);
}

/// Resize the active pane and its PTY to `rows`x`cols` (and notify the shell via
/// SIGWINCH). Returns 0 on success, -1 on error.
pub export fn zterm_resize(handle: ?*ZtermSession, rows: u16, cols: u16) c_int {
    const h = handle orelse return -1;
    const r: u16 = if (rows == 0) 1 else rows;
    const co: u16 = if (cols == 0) 1 else cols;
    h.sess.resize(.{ .x = 0, .y = 0, .width = co, .height = r }) catch return -1;
    return 0;
}

/// Whether the active pane's shell process is still alive.
pub export fn zterm_is_alive(handle: ?*ZtermSession) bool {
    const h = handle orelse return false;
    return activePane(h).isAlive();
}

// =============================================================================
// Grid access (for rendering)
// =============================================================================

/// Report the active pane's grid dimensions.
pub export fn zterm_grid_size(handle: ?*ZtermSession, out_rows: ?*u16, out_cols: ?*u16) void {
    const h = handle orelse return;
    const grid = &activePane(h).terminal.grid;
    if (out_rows) |p| p.* = grid.rows;
    if (out_cols) |p| p.* = grid.cols;
}

/// Shared cell-copy core: a terminal's visible view (scrollback-composed) into
/// a flat CCell buffer, row-major. Returns cells written.
fn toCCell(cell: terminal.Cell) CCell {
    var cc: CCell = undefined;
    cc.ch = cell.char;
    fillColor(cell.fg, &cc.fg_kind, &cc.fg_idx, &cc.fg_r, &cc.fg_g, &cc.fg_b);
    fillColor(cell.bg, &cc.bg_kind, &cc.bg_idx, &cc.bg_r, &cc.bg_g, &cc.bg_b);
    cc.attrs = @as(u8, @bitCast(cell.attrs));
    cc.width = cell.width;
    return cc;
}

fn readTerminalCells(term: *const terminal.Terminal, buf: [*]CCell, max_cells: usize) usize {
    // term.grid is ALWAYS the displayed grid (swap-based alt screen: alt mode
    // swaps a fresh grid in and stashes the primary in alt_grid).
    const grid = &term.grid;
    const cols: usize = grid.cols;
    const total = @as(usize, grid.rows) * cols;
    const n = @min(total, max_cells);

    // Scrolled-back view: the first `back` rows come from the scrollback ring,
    // the rest from the top of the live grid. Clamped to what history holds —
    // the ring may have evicted lines since the offset was set.
    const back: usize = if (term.modes.alt_screen) 0 else @min(term.scrollback_offset, term.scrollback.len);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        // Map flat index → logical (row,col) so the ring offset is honored.
        const row = i / cols;
        const cell = if (row < back)
            term.scrollback.line(term.scrollback.len - back + row)[i % cols]
        else
            grid.getCellConst(@intCast(row - back), @intCast(i % cols)).*;
        buf[i] = toCCell(cell);
    }
    return n;
}

/// Copy the active pane's grid into `out` in row-major order (row*cols+col).
/// Copies at most `max_cells`; returns the number of cells written.
pub export fn zterm_read_cells(handle: ?*ZtermSession, out: ?[*]CCell, max_cells: usize) usize {
    const h = handle orelse return 0;
    const buf = out orelse return 0;
    return readTerminalCells(&activePane(h).terminal, buf, max_cells);
}

/// DEC private modes the host renderer needs, as a bitmask:
/// 1 app-cursor (DECCKM → SS3 arrows) · 2 bracketed paste · 4 alt screen ·
/// 8 mouse tracking on · 16 SGR mouse encoding · 32 focus events wanted.
pub export fn zterm_modes(handle: ?*ZtermSession) u32 {
    const h = handle orelse return 0;
    const m = &activePane(h).terminal.modes;
    var out: u32 = 0;
    if (m.app_cursor) out |= 1;
    if (m.bracketed_paste) out |= 2;
    if (m.alt_screen) out |= 4;
    if (m.mouse_tracking != .none) out |= 8;
    if (m.mouse_sgr) out |= 16;
    if (m.focus_events) out |= 32;
    return out;
}

/// DEC 2026 synchronized output: true while any pane of the active window is
/// mid-sync-block — the host should skip presenting this frame (keep the
/// previous one) and retry; the closing `?2026l` arrives in the same or next
/// drain and repaints the finished frame. Self-healing: a block left open
/// longer than 250ms (app crashed mid-repaint) stops suppressing and clears,
/// so the view can never freeze on a torn writer.
pub export fn zterm_sync_suppressed(handle: ?*ZtermSession) bool {
    const h = handle orelse return false;
    const w = h.sess.getActiveWindow();
    const now = terminal.monotonicMs();
    var suppressed = false;
    for (w.panes.items) |pane| {
        const term = &pane.terminal;
        if (!term.modes.synchronized) continue;
        if (now - term.sync_began_ms < 250) {
            suppressed = true;
        } else {
            term.modes.synchronized = false; // timed out — self-heal
        }
    }
    return suppressed;
}

/// DECSCUSR cursor style: shape 0 block / 1 underline / 2 bar, plus blink.
pub export fn zterm_cursor_style(handle: ?*ZtermSession, out_shape: ?*u8, out_blink: ?*bool) void {
    const h = handle orelse return;
    const t = &activePane(h).terminal;
    if (out_shape) |p| p.* = t.cursor_shape;
    if (out_blink) |p| p.* = t.cursor_blink;
}

/// Bell strokes since the last call (read-and-clear).
pub export fn zterm_take_bell(handle: ?*ZtermSession) u32 {
    const h = handle orelse return 0;
    const t = &activePane(h).terminal;
    const n = t.bell_pending;
    t.bell_pending = 0;
    return n;
}

/// The pending OSC 52 clipboard payload ("Pc;Pd", Pd = base64), read-and-clear.
/// Copies it into `out` and returns its length (0 = none pending). A payload
/// is never handed over in part: when it is longer than `max`, nothing is
/// copied, it stays pending, and 0 is returned. With `out` NULL, returns the
/// pending payload's length without taking it, so a host can size its
/// buffer. A payload is at most `terminal.CLIPBOARD_CAP` (128 KiB); a longer
/// one was dropped whole by the emulator.
pub export fn zterm_take_clipboard(handle: ?*ZtermSession, out: ?[*]u8, max: usize) usize {
    const h = handle orelse return 0;
    const t = &activePane(h).terminal;
    const payload = t.pendingClipboard();
    const buf = out orelse return payload.len;
    if (payload.len == 0 or payload.len > max) return 0;
    const n = payload.len;
    @memcpy(buf[0..n], payload);
    t.clearClipboard();
    return n;
}

/// Device-report replies the emulator owes the app (DA1/DA2, DSR/CPR, OSC
/// 10/11 colour queries), read-and-clear. The host MUST write these back into
/// the pane with `zterm_send` — vim, fzf and an inner tmux BLOCK on them, so
/// dropping them costs a read timeout or a degraded-capability fallback.
/// Returns bytes copied (0 = nothing pending). The queue is bounded
/// (`terminal.RESP_CAPACITY`); drain it on every wake alongside `zterm_drain`.
pub export fn zterm_take_responses(handle: ?*ZtermSession, out: ?[*]u8, max: usize) usize {
    const h = handle orelse return 0;
    const buf = out orelse return 0;
    const t = &activePane(h).terminal;
    if (t.resp_len == 0) return 0;
    const n = @min(t.resp_len, max);
    @memcpy(buf[0..n], t.resp_pending[0..n]);
    // A short `max` would split an escape sequence across two calls and the
    // app would read the fragment as keystrokes; keep the tail rather than
    // hand over a partial reply.
    if (n == t.resp_len) {
        t.resp_len = 0;
    } else {
        std.mem.copyForwards(u8, t.resp_pending[0 .. t.resp_len - n], t.resp_pending[n..t.resp_len]);
        t.resp_len -= n;
    }
    return n;
}

// =============================================================================
// View protocol (docs/VIEW-PROTOCOL.md) for an in-process host
// =============================================================================
//
// `zterm server` sends a viewer its pane as JSON messages: `hello`, `frame`,
// `history`. These calls encode the same messages for the active pane of a
// session a host drives in-process, so a host can carry them to a viewer
// somewhere else (another process, another machine) that already draws what
// the server sends. One viewer per session: the calls keep that viewer's
// place (sequence number, rows changed since its last frame) in the handle.
//
// Each call writes one message, without a newline, and returns its length.
// A buffer too small is left untouched and the call returns MINUS the length
// needed, having consumed nothing: call again with a larger one. 0 means
// there is nothing to send (or the handle is NULL).
//
// `zterm_view_frame` is the consumer of the emulator's per-row dirty flags
// for its session: a host that calls it reads cells for its own drawing with
// `zterm_read_cells` as before, but must not expect another consumer of
// those flags to see them.

fn viewChrome(t: *const terminal.Terminal) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&t.cursor.row));
    h.update(std.mem.asBytes(&t.cursor.col));
    h.update(std.mem.asBytes(&t.cursor_shape));
    const flags = [_]bool{
        t.modes.cursor_visible, t.cursor_blink,         t.modes.app_cursor,
        t.modes.bracketed_paste, t.modes.alt_screen,    t.modes.mouse_sgr,
        t.modes.focus_events,
    };
    h.update(std.mem.asBytes(&flags));
    h.update(std.mem.asBytes(&t.modes.mouse_tracking));
    h.update(t.title[0..t.title_len]);
    return h.final();
}

/// Hand `bytes` to the caller's buffer under the rule above.
fn viewOut(bytes: []const u8, out: ?[*]u8, max: usize) c_long {
    const buf = out orelse return -@as(c_long, @intCast(bytes.len));
    if (bytes.len > max) return -@as(c_long, @intCast(bytes.len));
    @memcpy(buf[0..bytes.len], bytes);
    return @intCast(bytes.len);
}

/// The `hello` message: protocol version, pane id (the session's id) and the
/// theme every colour in a frame resolves through. Send it first.
pub export fn zterm_view_hello(handle: ?*ZtermSession, out: ?[*]u8, max: usize) c_long {
    const h = handle orelse return 0;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    view.writeHello(&s, h.id, &config.active_theme) catch return 0;
    return viewOut(aw.written(), out, max);
}

/// The next `frame` message for the active pane: the rows changed since the
/// frame before (every row the first time, after a resize, after the
/// alternate screen switches, and when `full` is set), with the cursor,
/// modes and title. 0 when nothing a frame carries has changed, and while
/// an application's synchronized update (DEC 2026) is open: call again after
/// the next `zterm_drain`. Call after `zterm_drain`, at the pace frames
/// should go out; changes between calls go out together.
pub export fn zterm_view_frame(handle: ?*ZtermSession, full: bool, out: ?[*]u8, max: usize) c_long {
    const h = handle orelse return 0;
    const t = &activePane(h).terminal;
    const v = &h.view;
    const grid = t.getCurrentGrid();
    if (v.dirty.capacity() != grid.rows) {
        v.dirty.resize(alloc, grid.rows, false) catch return 0;
        v.full = true;
    }
    if (full or v.rows != grid.rows or v.cols != grid.cols or v.alt_screen != t.modes.alt_screen) v.full = true;
    // Fold the emulator's flags into the viewer's own set and clear them,
    // whether or not a frame goes out now: a frame held back loses nothing.
    var any = v.full;
    var r: u16 = 0;
    while (r < grid.rows) : (r += 1) {
        if (t.isDirty(r)) v.dirty.set(r);
        if (v.dirty.isSet(r)) any = true;
    }
    t.clearDirty();
    const chrome = viewChrome(t);
    if (!any and chrome == v.chrome) return 0;
    if (zterm_sync_suppressed(h)) return 0;

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    view.writeFrame(&s, t, .{ .pane = h.id, .seq = v.seq + 1, .full = v.full, .dirty = &v.dirty }, alloc) catch return 0;
    const n = viewOut(aw.written(), out, max);
    if (n <= 0) return n;
    v.seq += 1;
    v.dirty.setRangeValue(.{ .start = 0, .end = v.dirty.capacity() }, false);
    v.full = false;
    v.rows = grid.rows;
    v.cols = grid.cols;
    v.alt_screen = t.modes.alt_screen;
    v.chrome = chrome;
    return n;
}

/// The `history` reply for the active pane: up to `count` lines (at most
/// 5000) from absolute line `from`, as a viewer asks for scrollback.
pub export fn zterm_view_history(handle: ?*ZtermSession, from: i64, count: usize, out: ?[*]u8, max: usize) c_long {
    const h = handle orelse return 0;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    view.writeHistory(&s, &activePane(h).terminal, h.id, from, @min(count, 5000), alloc) catch return 0;
    return viewOut(aw.written(), out, max);
}

/// The window title (OSC 0/2), UTF-8, not NUL-terminated. Returns the length.
pub export fn zterm_title(handle: ?*ZtermSession, out: ?[*]u8, max: usize) usize {
    const h = handle orelse return 0;
    const buf = out orelse return 0;
    const t = &activePane(h).terminal;
    const n = @min(t.title_len, max);
    @memcpy(buf[0..n], t.title[0..n]);
    return n;
}

/// Whether the xterm mouse protocols have a code for `button`: 0-2 left,
/// middle, right; 3 none held (motion); 64-67 the wheel; 128-131 the extra
/// buttons.
pub fn validMouseButton(button: i64) bool {
    return switch (button) {
        0...3, 64...67, 128...131 => true,
        else => false,
    };
}

/// A host's cell, held inside the grid the application knows.
fn mouseCell(t: *const terminal.Terminal, row: u16, col: u16) struct { row: u16, col: u16 } {
    return .{ .row = @min(row, t.grid.rows -| 1), .col = @min(col, t.grid.cols -| 1) };
}

/// Forward a mouse event to the app when it requested tracking. kind: 0 press,
/// 1 release, 2 drag (button held) / motion. button: 0 left, 1 middle, 2 right.
/// mods bitmask: 4 shift, 8 alt, 16 ctrl (xterm encoding). Returns 1 when the
/// event was reported (host must NOT also act on it), 0 when tracking is off /
/// below the event's level — the host handles it locally (selection etc.).
/// A cell outside the grid is reported as the nearest one inside it, as a
/// drag past the edge is. A kind or button no mouse protocol encodes is
/// ignored (0), and bits of `mods` other than the three above are dropped.
pub export fn zterm_mouse(handle: ?*ZtermSession, kind: c_int, button: c_int, row: u16, col: u16, mods: c_int) c_int {
    const h = handle orelse return 0;
    const pane = activePane(h);
    const t = &pane.terminal;
    const mode = t.modes.mouse_tracking;
    if (mode == .none) return 0;
    if (kind < 0 or kind > 2 or !validMouseButton(button)) return 0;
    const cell = mouseCell(t, row, col);
    // Level gates: X10 = press only; normal = press/release; button adds
    // held-drag; any adds all motion.
    if (kind == 1 and mode == .x10) return 1; // consumed, nothing sent
    if (kind == 2 and (mode == .x10 or mode == .normal)) return 1;

    var cb: c_int = if (kind == 1 and !t.modes.mouse_sgr) 3 else button;
    if (kind == 2) cb += 32;
    cb += mods & (4 | 8 | 16);
    if (t.modes.mouse_sgr) {
        var buf: [40]u8 = undefined;
        const fin: u8 = if (kind == 1) 'm' else 'M';
        const seq = std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}{c}", .{ cb, cell.col + 1, cell.row + 1, fin }) catch return 1;
        pane.sendInput(seq) catch {};
    } else {
        const bx: u8 = @intCast(@min(@as(usize, cell.col) + 33, 255));
        const by: u8 = @intCast(@min(@as(usize, cell.row) + 33, 255));
        const cbb: u8 = @intCast(@min(@as(c_int, 32) + cb, 255));
        pane.sendInput(&[_]u8{ 0x1b, '[', 'M', cbb, bx, by }) catch {};
    }
    return 1;
}

/// Report the cursor position and visibility of the active pane.
pub export fn zterm_cursor(handle: ?*ZtermSession, out_row: ?*u16, out_col: ?*u16, out_visible: ?*bool) void {
    const h = handle orelse return;
    const term = &activePane(h).terminal;
    if (out_row) |p| p.* = term.cursor.row;
    if (out_col) |p| p.* = term.cursor.col;
    // While scrolled back the cursor's grid position points at content that
    // isn't on screen — hide it until the view snaps back to the live bottom.
    if (out_visible) |p| p.* = term.modes.cursor_visible and
        (term.modes.alt_screen or term.scrollback_offset == 0);
}

/// Route a mouse-wheel scroll of `delta` lines (positive = up / back in time,
/// negative = down) at cell (row, col).
///  - Mouse reporting on (vim, htop, tmux…): forwards wheel events to the
///    app — SGR-encoded when DEC 1006 is set, legacy X10 bytes otherwise.
///  - Alt screen without mouse reporting (less, man): sends arrow keys — the
///    xterm "alternate scroll" convention.
///  - Primary screen otherwise: moves the viewport through the scrollback
///    ring; zterm_read_cells then composes history + live grid.
/// Returns the viewport's scrollback offset after the call (0 = live bottom).
pub export fn zterm_scroll(handle: ?*ZtermSession, delta: c_int, row: u16, col: u16) c_long {
    const h = handle orelse return 0;
    if (delta == 0) return zterm_scroll_offset(handle);
    return scrollPane(activePane(h), delta, row, col);
}

/// Wheel-scroll a SPECIFIC pane (multi-pane hosts route the wheel to the pane
/// under the cursor, not the focused one). `row`/`col` are PANE-LOCAL.
pub export fn zterm_pane_scroll(handle: ?*ZtermSession, idx: usize, delta: c_int, row: u16, col: u16) c_long {
    const h = handle orelse return 0;
    const p = paneAt(h, idx) orelse return 0;
    if (delta == 0) {
        const term = &p.terminal;
        if (term.modes.alt_screen) return 0;
        return @intCast(@min(term.scrollback_offset, term.scrollback.len));
    }
    return scrollPane(p, delta, row, col);
}

fn scrollPane(pane: *session.Pane, delta: c_int, row: u16, col: u16) c_long {
    const term = &pane.terminal;
    const up = delta > 0;
    const mag: usize = @intCast(if (up) delta else -delta);

    if (term.modes.mouse_tracking != .none) {
        var i: usize = 0;
        var buf: [32]u8 = undefined;
        const cell = mouseCell(term, row, col);
        while (i < mag) : (i += 1) {
            if (term.modes.mouse_sgr) {
                const btn: u8 = if (up) 64 else 65;
                const seq = std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}M", .{ btn, cell.col + 1, cell.row + 1 }) catch break;
                pane.sendInput(seq) catch break;
            } else {
                // Legacy X10 bytes: 32 + button, 32 + 1-based coord (clamped).
                const cb: u8 = if (up) 96 else 97;
                const cx: u8 = @intCast(@min(@as(usize, cell.col) + 33, 255));
                const cy: u8 = @intCast(@min(@as(usize, cell.row) + 33, 255));
                pane.sendInput(&[_]u8{ 0x1b, '[', 'M', cb, cx, cy }) catch break;
            }
        }
        return 0;
    }

    if (term.modes.alt_screen) {
        const seq: []const u8 = if (term.modes.app_cursor)
            (if (up) "\x1bOA" else "\x1bOB")
        else
            (if (up) "\x1b[A" else "\x1b[B");
        var i: usize = 0;
        while (i < mag) : (i += 1) pane.sendInput(seq) catch break;
        return 0;
    }

    const cur = @min(term.scrollback_offset, term.scrollback.len);
    term.scrollback_offset = if (up) @min(cur + mag, term.scrollback.len) else cur -| mag;
    return @intCast(term.scrollback_offset);
}

/// Current viewport scrollback offset in lines (0 = pinned to the live bottom).
/// A pane's lines by ABSOLUTE number — stable while output streams and the
/// view scrolls, so a host can hold a selection against content, not screen
/// cells. `view_top` is the line at the top of the view, `live_top` the first
/// line of the live grid, `oldest` the oldest line still retained (history is
/// a ring, and on the alternate screen only the live grid exists). Returns 0,
/// or -1 for a bad handle or pane.
pub export fn zterm_pane_lines(handle: ?*ZtermSession, idx: usize, out_view_top: ?*i64, out_live_top: ?*i64, out_oldest: ?*i64) c_int {
    const h = handle orelse return -1;
    const p = paneAt(h, idx) orelse return -1;
    const term = &p.terminal;
    const live_top: i64 = term.graphics.epoch;
    const back: i64 = if (term.modes.alt_screen) 0 else @intCast(@min(term.scrollback_offset, term.scrollback.len));
    const held: i64 = if (term.modes.alt_screen) 0 else @intCast(term.scrollback.len);
    if (out_view_top) |o| o.* = live_top - back;
    if (out_live_top) |o| o.* = live_top;
    if (out_oldest) |o| o.* = live_top - held;
    return 0;
}

/// Copy one line, addressed by absolute number, into `out` (at most `max`
/// cells). Returns the number of cells written, or -1 when that line is no
/// longer retained or not yet written.
pub export fn zterm_pane_read_line(handle: ?*ZtermSession, idx: usize, line: i64, out: ?[*]CCell, max: usize) c_long {
    const h = handle orelse return -1;
    const p = paneAt(h, idx) orelse return -1;
    const buf = out orelse return -1;
    const term = &p.terminal;
    const live_top: i64 = term.graphics.epoch;
    const grid = &term.grid;
    const n = @min(@as(usize, grid.cols), max);
    if (line >= live_top) {
        const row = line - live_top;
        if (row >= grid.rows) return -1;
        var c: usize = 0;
        while (c < n) : (c += 1) buf[c] = toCCell(grid.getCellConst(@intCast(row), @intCast(c)).*);
        return @intCast(n);
    }
    if (term.modes.alt_screen) return -1;
    const behind: i64 = live_top - line; // 1 = newest history line
    if (behind > term.scrollback.len) return -1;
    const cells = term.scrollback.line(term.scrollback.len - @as(usize, @intCast(behind)));
    const m = @min(n, cells.len);
    var c: usize = 0;
    while (c < m) : (c += 1) buf[c] = toCCell(cells[c]);
    return @intCast(m);
}

/// Move a pane's view so `line` (absolute) is the top visible line, clamped to
/// retained history and the live bottom. Returns the resulting offset.
pub export fn zterm_pane_scroll_to(handle: ?*ZtermSession, idx: usize, line: i64) c_long {
    const h = handle orelse return 0;
    const p = paneAt(h, idx) orelse return 0;
    const term = &p.terminal;
    if (term.modes.alt_screen) return 0;
    const live_top: i64 = term.graphics.epoch;
    const want: i64 = live_top - line;
    const clamped: i64 = @max(0, @min(want, @as(i64, @intCast(term.scrollback.len))));
    term.scrollback_offset = @intCast(clamped);
    return @intCast(clamped);
}

pub export fn zterm_scroll_offset(handle: ?*ZtermSession) c_long {
    const h = handle orelse return 0;
    const term = &activePane(h).terminal;
    if (term.modes.alt_screen) return 0;
    return @intCast(@min(term.scrollback_offset, term.scrollback.len));
}

// =============================================================================
// Window / pane control
// =============================================================================

/// The shell for a session's later panes: the one it was created with, else
/// (a session that started a program) the default shell.
fn sessionShell(h: *ZtermSession) []const u8 {
    return h.sess.shell orelse defaultShell();
}

/// Split the active pane and spawn the session's shell (the one
/// `zterm_create` started) in the new one. `horizontal` != 0 splits
/// left/right, else top/bottom. Returns 0 on success, -1 on error.
pub export fn zterm_split(handle: ?*ZtermSession, horizontal: c_int) c_int {
    const h = handle orelse return -1;
    const dir: session.SplitDirection = if (horizontal != 0) .horizontal else .vertical;
    const new_pane = h.sess.getActiveWindow().split(dir, DEFAULT_SCROLLBACK) catch return -1;
    new_pane.spawn(sessionShell(h), childEnviron()) catch return -1;
    return 0;
}

/// Create a new window, make it active, and spawn the session's shell in it.
/// Returns 0 on success, -1 on error.
pub export fn zterm_new_window(handle: ?*ZtermSession) c_int {
    const h = handle orelse return -1;
    _ = h.sess.createWindow() catch return -1;
    h.sess.nextWindow();
    activePane(h).spawn(sessionShell(h), childEnviron()) catch return -1;
    return 0;
}

/// Switch the active window by index. Returns 0 on success, -1 if out of range.
pub export fn zterm_select_window(handle: ?*ZtermSession, index: u8) c_int {
    const h = handle orelse return -1;
    return if (h.sess.selectWindow(index)) 0 else -1;
}

/// Number of windows in the session (0 if handle is NULL).
pub export fn zterm_window_count(handle: ?*ZtermSession) u8 {
    const h = handle orelse return 0;
    return @intCast(h.sess.windows.items.len);
}

/// Cycle focus to the next pane in the active window. Returns 0, or -1 if NULL.
pub export fn zterm_focus_next_pane(handle: ?*ZtermSession) c_int {
    const h = handle orelse return -1;
    h.sess.getActiveWindow().focusNext();
    return 0;
}

// =============================================================================
// Pane-aware surface — lets a host view COMPOSE all panes of the active window
// (splits) instead of rendering only the focused pane. Pane indices are
// positions in the active window's pane list at call time; re-enumerate after
// split/close.
// =============================================================================

fn paneAt(h: *ZtermSession, idx: usize) ?*session.Pane {
    const w = h.sess.getActiveWindow();
    if (idx >= w.panes.items.len) return null;
    return w.panes.items[idx];
}

/// The active window's full extent (the rect panes tile), in cells.
pub export fn zterm_window_size(handle: ?*ZtermSession, out_rows: ?*u16, out_cols: ?*u16) void {
    const h = handle orelse return;
    if (out_rows) |p| p.* = h.sess.rect.height;
    if (out_cols) |p| p.* = h.sess.rect.width;
}

/// Number of panes in the active window (0 if handle is NULL).
pub export fn zterm_pane_count(handle: ?*ZtermSession) usize {
    const h = handle orelse return 0;
    return h.sess.getActiveWindow().panes.items.len;
}

/// Pane `idx`'s rect within the window (cells). Returns 0, -1 if out of range.
pub export fn zterm_pane_rect(handle: ?*ZtermSession, idx: usize, out_x: ?*u16, out_y: ?*u16, out_w: ?*u16, out_h: ?*u16) c_int {
    const h = handle orelse return -1;
    const p = paneAt(h, idx) orelse return -1;
    if (out_x) |o| o.* = p.rect.x;
    if (out_y) |o| o.* = p.rect.y;
    if (out_w) |o| o.* = p.rect.width;
    if (out_h) |o| o.* = p.rect.height;
    return 0;
}

/// Whether pane `idx` is the focused pane of the active window.
pub export fn zterm_pane_is_active(handle: ?*ZtermSession, idx: usize) bool {
    const h = handle orelse return false;
    return idx < h.sess.getActiveWindow().panes.items.len and
        idx == h.sess.getActiveWindow().active_pane_idx;
}

/// Focus pane `idx` of the active window. Returns 0, -1 if out of range.
pub export fn zterm_focus_pane(handle: ?*ZtermSession, idx: usize) c_int {
    const h = handle orelse return -1;
    const w = h.sess.getActiveWindow();
    if (idx >= w.panes.items.len) return -1;
    w.panes.items[w.active_pane_idx].active = false;
    w.active_pane_idx = idx;
    w.panes.items[idx].active = true;
    return 0;
}

/// Pane `idx`'s PTY master fd (-1 if none) — one readability source per pane.
pub export fn zterm_pane_pty_fd(handle: ?*ZtermSession, idx: usize) c_int {
    const h = handle orelse return -1;
    const p = paneAt(h, idx) orelse return -1;
    const fd = p.getFd() orelse return -1;
    return @intCast(fd);
}

/// Pane `idx`'s cursor in PANE-LOCAL cells (host adds the pane rect offset).
pub export fn zterm_pane_cursor(handle: ?*ZtermSession, idx: usize, out_row: ?*u16, out_col: ?*u16, out_visible: ?*bool) void {
    const h = handle orelse return;
    const p = paneAt(h, idx) orelse return;
    const term = &p.terminal;
    if (out_row) |o| o.* = term.cursor.row;
    if (out_col) |o| o.* = term.cursor.col;
    if (out_visible) |o| o.* = term.modes.cursor_visible and
        (term.modes.alt_screen or term.scrollback_offset == 0);
}

/// Copy pane `idx`'s visible grid (scrollback-composed) into `out`, row-major
/// at the PANE's width. Returns cells written (0 on bad idx/NULL).
pub export fn zterm_pane_read_cells(handle: ?*ZtermSession, idx: usize, out: ?[*]CCell, max_cells: usize) usize {
    const h = handle orelse return 0;
    const buf = out orelse return 0;
    const p = paneAt(h, idx) orelse return 0;
    return readTerminalCells(&p.terminal, buf, max_cells);
}

/// The working directory pane `idx`'s shell last reported with OSC 7
/// (`file://host/path`, percent-decoded; see `parser.parseOsc7`): an absolute
/// path, as the shell sent it, NOT NUL-terminated. The caller owns `out` and
/// the library keeps no reference to it. Copies the path and returns its
/// length; returns 0 when the shell has reported none, for a bad handle or
/// idx or a NULL `out`, and when the path is longer than `max` — a path is
/// never truncated, because a prefix of one names a different directory.
/// `terminal.CWD_CAP` (`PATH_MAX`, at most 4096) bytes always suffice.
pub export fn zterm_pane_cwd(handle: ?*ZtermSession, idx: usize, out: ?[*]u8, max: usize) usize {
    const h = handle orelse return 0;
    const p = paneAt(h, idx) orelse return 0;
    const buf = out orelse return 0;
    const cwd = p.terminal.reportedCwd();
    if (cwd.len > max) return 0;
    @memcpy(buf[0..cwd.len], cwd);
    return cwd.len;
}

/// Close pane `idx`: kills its shell and re-tiles the survivors. Refused (-1)
/// for the last pane of the window — destroy the session instead.
pub export fn zterm_close_pane(handle: ?*ZtermSession, idx: usize) c_int {
    const h = handle orelse return -1;
    const w = h.sess.getActiveWindow();
    const p = paneAt(h, idx) orelse return -1;
    if (w.panes.items.len <= 1) return -1;
    _ = w.removePaneReflow(p.id);
    return 0;
}

/// Move the border between pane `idx` and its right (dx) / bottom (dy)
/// neighbor by that many cells (positive grows pane `idx`). The neighbor must
/// span the same cross-axis extent (clean tiling). Returns 0 when anything
/// moved, -1 otherwise. Deltas clamp so both panes keep >= 2 cells.
pub export fn zterm_resize_split(handle: ?*ZtermSession, idx: usize, dx: c_int, dy: c_int) c_int {
    const h = handle orelse return -1;
    const w = h.sess.getActiveWindow();
    const p = paneAt(h, idx) orelse return -1;
    var changed = false;

    if (dx != 0) {
        for (w.panes.items) |q| {
            if (q == p) continue;
            if (q.rect.y == p.rect.y and q.rect.height == p.rect.height and
                q.rect.x == p.rect.x + p.rect.width + 1)
            {
                const pw: i32 = p.rect.width;
                const qw: i32 = q.rect.width;
                var d: i32 = dx;
                if (pw + d < 2) d = 2 - pw;
                if (qw - d < 2) d = qw - 2;
                if (d != 0) {
                    p.resize(.{ .x = p.rect.x, .y = p.rect.y, .width = @intCast(pw + d), .height = p.rect.height }) catch {};
                    q.resize(.{ .x = @intCast(@as(i32, q.rect.x) + d), .y = q.rect.y, .width = @intCast(qw - d), .height = q.rect.height }) catch {};
                    changed = true;
                }
                break;
            }
        }
    }
    if (dy != 0) {
        for (w.panes.items) |q| {
            if (q == p) continue;
            if (q.rect.x == p.rect.x and q.rect.width == p.rect.width and
                q.rect.y == p.rect.y + p.rect.height + 1)
            {
                const ph: i32 = p.rect.height;
                const qh: i32 = q.rect.height;
                var d: i32 = dy;
                if (ph + d < 2) d = 2 - ph;
                if (qh - d < 2) d = qh - 2;
                if (d != 0) {
                    p.resize(.{ .x = p.rect.x, .y = p.rect.y, .width = p.rect.width, .height = @intCast(ph + d) }) catch {};
                    q.resize(.{ .x = q.rect.x, .y = @intCast(@as(i32, q.rect.y) + d), .width = q.rect.width, .height = @intCast(qh - d) }) catch {};
                    changed = true;
                }
                break;
            }
        }
    }
    return if (changed) 0 else -1;
}

// =============================================================================
// Theme — the shared color scheme. Consumers (CosmicDuck's Metal view, a future
// standalone GUI) read the file themselves and push the bytes via
// zterm_set_theme_text, then read back the resolved palette via zterm_get_theme.
// Parsing lives once in Zig (config.Theme.parse); this just exposes it over C.
// =============================================================================

/// One RGB color in the C ABI.
pub const CRgb = extern struct { r: u8, g: u8, b: u8 };

/// The resolved theme, flat for the C/Swift side.
pub const CTheme = extern struct {
    palette: [16]CRgb, // ANSI 0-15
    bg: CRgb,
    fg: CRgb,
    cursor: CRgb,
    cursor_text: CRgb,
    selection_bg: CRgb,
    selection_fg: CRgb,
    url: CRgb,
    bold_is_bright: u8,
    cursor_style: u8, // 0 block, 1 bar, 2 underline
};

fn toCRgb(c: config.Color) CRgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

/// Parse theme config text (the `key = value` format) and make it the active theme.
pub export fn zterm_set_theme_text(text: ?[*]const u8, len: usize) void {
    const t = text orelse return;
    config.active_theme = config.Theme.parse(t[0..len]);
}

/// Reset to the built-in default theme.
pub export fn zterm_reset_theme() void {
    config.active_theme = .{};
}

/// Copy the active theme (resolved ANSI-16 palette + named colors) into `out`.
pub export fn zterm_get_theme(out: ?*CTheme) void {
    const o = out orelse return;
    const th = &config.active_theme;
    var i: usize = 0;
    while (i < 16) : (i += 1) o.palette[i] = toCRgb(th.palette[i]);
    o.bg = toCRgb(th.bg);
    o.fg = toCRgb(th.fg);
    o.cursor = toCRgb(th.cursor);
    o.cursor_text = toCRgb(th.cursor_text);
    o.selection_bg = toCRgb(th.selection_bg);
    o.selection_fg = toCRgb(th.selection_fg);
    o.url = toCRgb(th.url);
    o.bold_is_bright = @intFromBool(th.bold_is_bright);
    o.cursor_style = @intFromEnum(th.cursor_style);
}

// =============================================================================
// URL detection — scan the active pane's visible grid for links. The renderer
// paints each range in theme.url + underline and reads the URL text for opening
// straight from its own cell buffer. A range is {start_row, start_col,
// end_row, end_col-exclusive} — multi-row when the URL soft-wrapped.
// =============================================================================

pub const CUrlRange = url.UrlRange; // extern struct {start_row, start_col, end_row, end_col: u16}

pub export fn zterm_find_urls(handle: ?*ZtermSession, out: ?[*]CUrlRange, max: usize) usize {
    const h = handle orelse return 0;
    const buf = out orelse return 0;
    const grid = &activePane(h).terminal.grid;
    return url.findUrls(grid, buf[0..max]);
}

// =============================================================================
// Paste — bracketed-paste-aware. If the app enabled DEC mode 2004, wrap the data
// in ESC[200~ … ESC[201~ so multi-line pastes don't trigger auto-indent / run
// line-by-line. The write is SYNCHRONOUS and bounded (pty.write gives up after
// ~250ms of a child not reading), so it returns a short count instead of
// hanging the caller — which on the Apple host is the main thread.
// =============================================================================

/// True if the active pane's app turned on bracketed paste (DEC 2004).
pub export fn zterm_bracketed_paste(handle: ?*ZtermSession) bool {
    const h = handle orelse return false;
    return activePane(h).terminal.modes.bracketed_paste;
}

/// Paste `data` into the active pane, bracketing it when DEC 2004 is on.
///
/// Returns the number of PAYLOAD bytes that actually reached the PTY (the
/// bracket markers are not counted), or -1 on error. A SHORT return means the
/// child stopped reading and `Pty.write` hit its stall budget — the host must
/// treat the remainder as unsent and retry it, not assume the paste landed.
pub export fn zterm_paste(handle: ?*ZtermSession, data: ?[*]const u8, len: usize) c_long {
    const h = handle orelse return -1;
    const d = data orelse return -1;
    const pane = activePane(h);
    pane.terminal.scrollback_offset = 0; // pasting snaps the view to the live bottom
    const bracketed = pane.terminal.modes.bracketed_paste;
    if (bracketed) pane.sendInput("\x1b[200~") catch return -1;
    const n = pane.writeInput(d[0..len]) catch return -1;
    // Close the bracket even on a short write: leaving ESC[200~ unterminated
    // makes the app treat everything the user types next as pasted text.
    if (bracketed) pane.sendInput("\x1b[201~") catch return @intCast(n);
    return @intCast(n);
}

// =============================================================================
// Inline graphics (Kitty protocol, Phase 1) — additive ABI. A consumer that
// ignores these calls renders exactly as before.
//
// The emulator is a byte-pipe + geometry tracker: it hands over the ORIGINAL
// transmitted bytes + a format tag; the host decodes (CGImageSource on Apple).
// Placements are line-anchored, so scroll is O(1); the ABI reports each
// placement's CLIPPED on-screen cell rect plus the source pixel crop to sample.
// =============================================================================

/// A visible placement: the clipped on-screen cell rect + the source pixel crop
/// the host should sample from the image texture. Additive extern struct.
pub const CPlacement = extern struct {
    image_id: u32,
    cell_x: u16, // grid-local cell column of the rect's top-left
    cell_y: u16, // grid-local cell row
    cell_w: u16, // width in cells (clipped to the viewport)
    cell_h: u16, // height in cells (clipped)
    src_x: u32, // source crop in image-pixel space
    src_y: u32,
    src_w: u32,
    src_h: u32,
    z: i32, // z-order relative to text (z<0 below glyphs, z>=0 above)
};

/// Image metadata returned alongside the bytes. `format`: 0 RGBA, 1 RGB, 2 PNG,
/// 3 iterm-blob. For RGB/RGBA `width`/`height` are the pixel dimensions; for PNG
/// they are the transmitted hint (the host decodes for the true size).
pub const CImageInfo = extern struct {
    width: u32,
    height: u32,
    format: u8,
};

/// The idx-th VISIBLE placement in the active pane, or null if idx is past the
/// visible count. Iterates placements in insertion order, skipping off-screen
/// ones, so `_at` matches `_count`.
fn nthVisiblePlacement(term: *const terminal.Terminal, idx: usize, out: *CPlacement) bool {
    const rows = term.grid.rows;
    const cols = term.grid.cols;
    const top_abs = term.graphicsViewportTopAbs();
    var seen: usize = 0;
    for (term.graphics.placements.items) |p| {
        const img = term.graphics.findImage(p.image_id) orelse continue;
        const vr = gfx.clip(p, img, top_abs, rows, cols) orelse continue;
        if (seen == idx) {
            out.* = .{
                .image_id = p.image_id,
                .cell_x = vr.cell_x,
                .cell_y = vr.cell_y,
                .cell_w = vr.cell_w,
                .cell_h = vr.cell_h,
                .src_x = vr.src_x,
                .src_y = vr.src_y,
                .src_w = vr.src_w,
                .src_h = vr.src_h,
                .z = p.z,
            };
            return true;
        }
        seen += 1;
    }
    return false;
}

/// Number of image placements currently VISIBLE in the active pane.
pub export fn zterm_placement_count(handle: ?*ZtermSession) usize {
    const h = handle orelse return 0;
    const term = &activePane(h).terminal;
    const rows = term.grid.rows;
    const cols = term.grid.cols;
    const top_abs = term.graphicsViewportTopAbs();
    var n: usize = 0;
    for (term.graphics.placements.items) |p| {
        const img = term.graphics.findImage(p.image_id) orelse continue;
        if (gfx.clip(p, img, top_abs, rows, cols) != null) n += 1;
    }
    return n;
}

/// Fill `out` with the geometry of the idx-th visible placement. Returns 0 on
/// success, -1 if idx is out of range or on NULL.
pub export fn zterm_placement_at(handle: ?*ZtermSession, idx: usize, out: ?*CPlacement) c_int {
    const h = handle orelse return -1;
    const o = out orelse return -1;
    const term = &activePane(h).terminal;
    return if (nthVisiblePlacement(term, idx, o)) 0 else -1;
}

/// Copy image `image_id`'s stored bytes into `out` (at most `max`) and fill
/// `info`. Returns the FULL byte length (which may exceed `max`), or 0 if no
/// such image. Call with out=NULL to query the length + info, then allocate.
pub export fn zterm_image_data(handle: ?*ZtermSession, image_id: u32, out: ?[*]u8, max: usize, info: ?*CImageInfo) usize {
    const h = handle orelse return 0;
    const term = &activePane(h).terminal;
    const img = term.graphics.findImage(image_id) orelse return 0;
    if (info) |p| p.* = .{ .width = img.width, .height = img.height, .format = @intFromEnum(img.format) };
    if (out) |buf| {
        const n = @min(img.bytes.len, max);
        @memcpy(buf[0..n], img.bytes[0..n]);
    }
    return img.bytes.len;
}

/// Monotonic graphics generation for the active pane. Bumps whenever
/// placements/images change (transmit, place, delete, eviction, alt-swap), so
/// the host only re-reads/re-uploads when something actually moved.
pub export fn zterm_graphics_generation(handle: ?*ZtermSession) u64 {
    const h = handle orelse return 0;
    return activePane(h).terminal.graphics_gen;
}

/// Image ids freed since the last call (a=d, eviction, overwrite, alt-exit),
/// read-and-clear — the host releases the matching MTLTextures. Writes up to
/// `max` ids into `out_ids` (may be NULL to just drain/count) and returns the
/// number freed.
pub export fn zterm_take_freed_images(handle: ?*ZtermSession, out_ids: ?[*]u32, max: usize) usize {
    const h = handle orelse return 0;
    const term = &activePane(h).terminal;
    const items = term.graphics_freed.items;
    const n = items.len;
    if (out_ids) |buf| {
        const m = @min(n, max);
        var i: usize = 0;
        while (i < m) : (i += 1) buf[i] = items[i];
    }
    term.graphics_freed.clearRetainingCapacity();
    return n;
}

// =============================================================================
// Tests
// =============================================================================

test "feed maps bytes into the grid" {
    const rect = session.Rect{ .x = 0, .y = 0, .width = 20, .height = 5 };
    const sess = try session.Session.init(std.testing.allocator, "t", rect, 100);
    defer sess.deinit();

    const pane = sess.getActiveWindow().getActivePane();
    pane.processOutput("Hi");

    const grid = &pane.terminal.grid;
    try std.testing.expectEqual(@as(u21, 'H'), grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'i'), grid.getCellConst(0, 1).char);
}

/// A handle over a session with no PTY: enough for every call that only
/// reads or feeds the emulator.
fn testHandle(rows: u16, cols: u16) !ZtermSession {
    const rect = session.Rect{ .x = 0, .y = 0, .width = cols, .height = rows };
    return .{ .id = 0, .sess = try session.Session.init(std.testing.allocator, "t", rect, 100), .attached = true };
}

/// Mouse reports written to a pane whose program only stores what it reads.
const MouseRig = struct {
    h: *ZtermSession,
    master: posix.fd_t,
    slave: posix.fd_t,

    /// A session with its shell replaced by a bare terminal the test reads.
    fn init(rows: u16, cols: u16) !MouseRig {
        try pty.skipIfUnavailable();
        const sess = try session.Session.init(alloc, "m", .{ .x = 0, .y = 0, .width = cols, .height = rows }, 10);
        errdefer sess.deinit();
        const h = try alloc.create(ZtermSession);
        h.* = .{ .id = 0, .sess = sess, .attached = true };
        const p = activePane(h);
        p.pty = try pty.Pty.create();
        var raw = try pty.RawMode.enter(p.pty.?.slave_fd);
        _ = &raw;
        return .{ .h = h, .master = p.pty.?.master_fd, .slave = p.pty.?.slave_fd };
    }
    fn deinit(self: *MouseRig) void {
        self.h.sess.deinit();
        alloc.destroy(self.h);
    }
    fn mode(self: *MouseRig, seq: []const u8) void {
        zterm_feed(self.h, seq.ptr, seq.len);
    }
    /// What the program would read; empty when nothing was sent.
    fn read(self: *MouseRig, buf: []u8) ![]const u8 {
        var fds = [_]posix.pollfd{.{ .fd = self.slave, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 50) == 0) return buf[0..0];
        return buf[0..try posix.read(self.slave, buf)];
    }
};

test "mouse: a cell outside the grid is reported as the nearest one inside it" {
    if (is_windows) return error.SkipZigTest;
    var rig = try MouseRig.init(24, 80);
    defer rig.deinit();
    var buf: [256]u8 = undefined;
    rig.mode("\x1b[?1003h\x1b[?1006h");
    try std.testing.expectEqual(@as(c_int, 1), zterm_mouse(rig.h, 0, 0, 65535, 65535, 0));
    try std.testing.expectEqualStrings("\x1b[<0;80;24M", try rig.read(&buf));
    try std.testing.expectEqual(@as(c_int, 1), zterm_mouse(rig.h, 1, 2, 3, 65535, 16));
    try std.testing.expectEqualStrings("\x1b[<18;80;4m", try rig.read(&buf));
    _ = zterm_scroll(rig.h, 1, 65535, 65535);
    try std.testing.expectEqualStrings("\x1b[<64;80;24M", try rig.read(&buf));
    // Legacy encoding: 32 + code, 33 + column, 33 + row.
    rig.mode("\x1b[?1006l");
    try std.testing.expectEqual(@as(c_int, 1), zterm_mouse(rig.h, 0, 1, 65535, 65535, 0));
    try std.testing.expectEqualStrings("\x1b[M" ++ [_]u8{ 33, 33 + 79, 33 + 23 }, try rig.read(&buf));
}

test "mouse: a button, kind or modifier outside the protocol never reaches the program" {
    if (is_windows) return error.SkipZigTest;
    var rig = try MouseRig.init(24, 80);
    defer rig.deinit();
    var buf: [256]u8 = undefined;
    const min = std.math.minInt(c_int);
    const max = std.math.maxInt(c_int);
    for ([_][]const u8{ "\x1b[?1003h\x1b[?1006h", "\x1b[?1006l" }) |m| {
        rig.mode(m);
        for ([_]c_int{ min, -100, -1, 4, 63, 68, 127, 132, max - 31, max }) |button| for ([_]c_int{ 0, 1, 2 }) |kind|
            try std.testing.expectEqual(@as(c_int, 0), zterm_mouse(rig.h, kind, button, 1, 1, 0));
        for ([_]c_int{ min, -1, 3, max }) |kind|
            try std.testing.expectEqual(@as(c_int, 0), zterm_mouse(rig.h, kind, 0, 1, 1, 0));
        try std.testing.expectEqualStrings("", try rig.read(&buf));
    }
    rig.mode("\x1b[?1006h");
    for ([_]c_int{ max, -1 }) |mods| {
        try std.testing.expectEqual(@as(c_int, 1), zterm_mouse(rig.h, 0, 0, 1, 2, mods));
        try std.testing.expectEqualStrings("\x1b[<28;3;2M", try rig.read(&buf));
    }
    // Every code the protocol has is still sent as before.
    for ([_]c_int{ 0, 1, 2, 3, 64, 65, 66, 67, 128, 131 }) |button| {
        var want: [32]u8 = undefined;
        try std.testing.expectEqual(@as(c_int, 1), zterm_mouse(rig.h, 0, button, 1, 2, 0));
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "\x1b[<{d};3;2M", .{button}), try rig.read(&buf));
    }
}

test "zterm_take_clipboard hands over a whole payload or nothing" {
    var hs = try testHandle(5, 20);
    defer hs.sess.deinit();
    const h = &hs;
    var small: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zterm_take_clipboard(h, null, 0)); // none pending

    const seq = "\x1b]52;c;aGVsbG8gd29ybGQ=\x07"; // "c;" + 16 base64 chars
    zterm_feed(h, seq, seq.len);
    // NULL asks the size and takes nothing.
    try std.testing.expectEqual(@as(usize, 18), zterm_take_clipboard(h, null, 0));
    // Too small a buffer gets nothing — not the first 8 bytes — and the
    // payload stays for a call that can hold it.
    try std.testing.expectEqual(@as(usize, 0), zterm_take_clipboard(h, &small, small.len));
    var buf: [64]u8 = undefined;
    const n = zterm_take_clipboard(h, &buf, buf.len);
    try std.testing.expectEqualStrings("c;aGVsbG8gd29ybGQ=", buf[0..n]);
    // Read-and-clear.
    try std.testing.expectEqual(@as(usize, 0), zterm_take_clipboard(h, &buf, buf.len));
    try std.testing.expectEqual(@as(usize, 0), zterm_take_clipboard(h, null, 0));
}

test "zterm_pane_cwd returns the OSC 7 directory whole, or nothing" {
    var hs = try testHandle(5, 20);
    defer hs.sess.deinit();
    const h = &hs;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zterm_pane_cwd(h, 0, &buf, buf.len)); // none reported

    const seq = "\x1b]7;file://mac.local/Users/me/my%20dir\x1b\\";
    zterm_feed(h, seq, seq.len);
    const n = zterm_pane_cwd(h, 0, &buf, buf.len);
    try std.testing.expectEqualStrings("/Users/me/my dir", buf[0..n]);
    // Not a prefix of the path when the buffer is short: nothing.
    var small: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zterm_pane_cwd(h, 0, &small, small.len));
    // A getter, not read-and-clear.
    try std.testing.expectEqual(n, zterm_pane_cwd(h, 0, &buf, buf.len));
    // Bad idx / NULL out / NULL handle.
    try std.testing.expectEqual(@as(usize, 0), zterm_pane_cwd(h, 1, &buf, buf.len));
    try std.testing.expectEqual(@as(usize, 0), zterm_pane_cwd(h, 0, null, buf.len));
    try std.testing.expectEqual(@as(usize, 0), zterm_pane_cwd(null, 0, &buf, buf.len));
}

test "CCell layout is stable for the C header" {
    // The Swift/C side hard-codes this layout; lock it down.
    try std.testing.expectEqual(@as(usize, 4), @alignOf(CCell));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CCell));
}

test "graphics ABI struct layouts are stable for the C header" {
    // zterm_placement: u32 + 4×u16 + 4×u32 + i32 = 32 bytes, align 4.
    try std.testing.expectEqual(@as(usize, 4), @alignOf(CPlacement));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(CPlacement));
    // zterm_image_info: u32 + u32 + u8 → 12 bytes (align 4), matches C padding.
    try std.testing.expectEqual(@as(usize, 4), @alignOf(CImageInfo));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(CImageInfo));
}

/// A "shell" that starts, prints nothing it is asked about, and sits on its
/// terminal until closed: /bin/cat (no rc files, no prompt noise), cmd.exe on
/// Windows (its banner and prompt are the only output).
fn testSitter() [*:0]const u8 {
    return if (is_windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/cat";
}

test "pane-aware surface: split, rects tile with a border gap, focus, close" {
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const h = zterm_create(24, 80, testSitter(), &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);

    try std.testing.expectEqual(@as(usize, 1), zterm_pane_count(h));
    var rows: u16 = 0;
    var cols: u16 = 0;
    zterm_window_size(h, &rows, &cols);
    try std.testing.expectEqual(@as(u16, 24), rows);
    try std.testing.expectEqual(@as(u16, 80), cols);

    try std.testing.expectEqual(@as(c_int, 0), zterm_split(h, 1));
    try std.testing.expectEqual(@as(usize, 2), zterm_pane_count(h));

    var ax: u16 = 0;
    var aw: u16 = 0;
    var bx: u16 = 0;
    var bw: u16 = 0;
    try std.testing.expectEqual(@as(c_int, 0), zterm_pane_rect(h, 0, &ax, null, &aw, null));
    try std.testing.expectEqual(@as(c_int, 0), zterm_pane_rect(h, 1, &bx, null, &bw, null));
    try std.testing.expectEqual(@as(u16, 0), ax);
    try std.testing.expectEqual(ax + aw + 1, bx); // 1-cell border gap between panes
    try std.testing.expectEqual(@as(u16, 80), bx + bw);

    try std.testing.expectEqual(@as(c_int, 0), zterm_focus_pane(h, 1));
    try std.testing.expect(zterm_pane_is_active(h, 1));
    try std.testing.expect(!zterm_pane_is_active(h, 0));
    try std.testing.expect(zterm_pane_pty_fd(h, 1) >= 0);

    try std.testing.expectEqual(@as(c_int, 0), zterm_close_pane(h, 1));
    try std.testing.expectEqual(@as(usize, 1), zterm_pane_count(h));
    try std.testing.expectEqual(@as(c_int, -1), zterm_close_pane(h, 0)); // last pane refused
}

/// Drain `h` until pane `idx` of the active window shows `needle`, for up to
/// 5 s. The pane's screen text, one line per row, is checked after each drain.
fn paneShows(h: *ZtermSession, idx: usize, needle: []const u8) !bool {
    var cells: [24 * 80]CCell = undefined;
    var text: [24 * 81]u8 = undefined;
    var waited: usize = 0;
    while (waited < 5000) : (waited += 10) {
        _ = zterm_drain(h);
        var cols: u16 = 0;
        if (zterm_pane_rect(h, idx, null, null, &cols, null) != 0) return error.NoSuchPane;
        const n = zterm_pane_read_cells(h, idx, &cells, cells.len);
        var len: usize = 0;
        for (cells[0..n], 0..) |c, i| {
            text[len] = if (c.ch >= 0x20 and c.ch < 0x7f) @intCast(c.ch) else ' ';
            len += 1;
            if ((i + 1) % cols == 0) {
                text[len] = '\n';
                len += 1;
            }
        }
        if (std.mem.indexOf(u8, text[0..len], needle) != null) return true;
        var no_fds = [_]sys.pollfd{};
        _ = sys.poll(&no_fds, 10) catch {};
    }
    return false;
}

test "split and new window run the session's shell, not $SHELL" {
    if (is_windows) return error.SkipZigTest; // no /usr/bin/env; the Windows variant follows
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    // /usr/bin/env as the session's "shell": it prints the environment and
    // exits. COLORTERM=truecolor is the last line it prints (childEnviron
    // appends it); a $SHELL login shell prints no such line by itself.
    const h = zterm_create(24, 80, "/usr/bin/env", &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    try std.testing.expect(try paneShows(h, 0, "COLORTERM=truecolor"));
    try std.testing.expectEqual(@as(c_int, 0), zterm_split(h, 1));
    try std.testing.expect(try paneShows(h, 1, "COLORTERM=truecolor"));
    try std.testing.expectEqual(@as(c_int, 0), zterm_new_window(h));
    try std.testing.expect(try paneShows(h, 0, "COLORTERM=truecolor"));
}

test "zterm_take_responses drains the emulator's device replies, never splitting one" {
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const h = zterm_create(24, 80, testSitter(), &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);

    var out: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zterm_take_responses(h, &out, out.len));

    zterm_feed(h, "\x1b[3;7H\x1b[6n", 10);
    const n = zterm_take_responses(h, &out, out.len);
    try std.testing.expectEqualStrings("\x1b[3;7R", out[0..n]);
    try std.testing.expectEqual(@as(usize, 0), zterm_take_responses(h, &out, out.len));

    // A `max` too small to hold the whole reply must keep the tail queued
    // rather than hand the app a fragment it would type as keystrokes.
    zterm_feed(h, "\x1b[c", 3); // 9-byte DA1 reply
    var small: [4]u8 = undefined;
    const a = zterm_take_responses(h, &small, small.len);
    try std.testing.expectEqual(@as(usize, 4), a);
    try std.testing.expectEqualStrings("\x1b[?6", small[0..a]);
    const b = zterm_take_responses(h, &out, out.len);
    try std.testing.expectEqualStrings("2;22c", out[0..b]);
}

test "zterm_take_exit reports a child that exited, once, with its code" {
    if (is_windows) return error.SkipZigTest; // no /usr/bin/false; the Windows variant follows
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    // `false` exits immediately with status 1 — a deterministic dead child.
    const h = zterm_create(24, 80, "/usr/bin/false", &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);

    // Drain until the exit is observed. The child races us to exit, so poll a
    // bounded number of times rather than assuming the first drain sees it.
    var code: c_int = -1;
    var sig: c_int = -1;
    var seen = false;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        _ = zterm_drain(h);
        if (zterm_take_exit(h, &code, &sig)) {
            seen = true;
            break;
        }
        var no_fds = [_]sys.pollfd{};
        _ = sys.poll(&no_fds, 5) catch {};
    }
    try std.testing.expect(seen);
    try std.testing.expectEqual(@as(c_int, 1), code); // /usr/bin/false
    try std.testing.expectEqual(@as(c_int, 0), sig); // exited, not signalled

    // Read-and-clear: the host must not redraw the "exited" bar every frame.
    try std.testing.expect(!zterm_take_exit(h, &code, &sig));
    _ = zterm_drain(h);
    try std.testing.expect(!zterm_take_exit(h, &code, &sig));
}

test "zterm_take_exit stays false while the shell is alive" {
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const h = zterm_create(24, 80, testSitter(), &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        _ = zterm_drain(h);
        try std.testing.expect(!zterm_take_exit(h, null, null));
        var no_fds = [_]sys.pollfd{};
        _ = sys.poll(&no_fds, 5) catch {};
    }
    try std.testing.expect(zterm_is_alive(h));
}

test "zterm_create_argv runs the program itself, with its arguments, and reports its exit" {
    if (is_windows) return error.SkipZigTest; // no /bin/sh; the Windows variant follows
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    // `sh -c 'exit 7' ignored` — the status proves argv[2] reached the program.
    // zig-lens-ignore: SHELL-CHILD a constant command; the test is about argv
    const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", "exit $0", "7" };
    const h = zterm_create_argv(24, 80, &argv, argv.len, &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    var code: c_int = -1;
    var sig: c_int = -1;
    var seen = false;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        _ = zterm_drain(h);
        if (zterm_take_exit(h, &code, &sig)) {
            seen = true;
            break;
        }
        var no_fds = [_]sys.pollfd{};
        _ = sys.poll(&no_fds, 5) catch {};
    }
    try std.testing.expect(seen);
    try std.testing.expectEqual(@as(c_int, 7), code);
}

/// Drain until the session reports its child's exit (up to ~5 s).
fn awaitExit(h: *ZtermSession, code: *c_int, sig: *c_int) bool {
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        _ = zterm_drain(h);
        if (zterm_take_exit(h, code, sig)) return true;
        var no_fds = [_]sys.pollfd{};
        _ = sys.poll(&no_fds, 5) catch {};
    }
    return false;
}

test "windows: split and new window run the session's shell" {
    if (!is_windows) return error.SkipZigTest;
    var id: u64 = 0;
    // cmd.exe's banner proves each new pane started the session's shell.
    const h = zterm_create(24, 80, testSitter(), &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    try std.testing.expect(try paneShows(h, 0, "Microsoft Windows"));
    try std.testing.expectEqual(@as(c_int, 0), zterm_split(h, 1));
    try std.testing.expect(try paneShows(h, 1, "Microsoft Windows"));
    try std.testing.expectEqual(@as(c_int, 0), zterm_new_window(h));
    try std.testing.expect(try paneShows(h, 0, "Microsoft Windows"));
}

test "windows: zterm_create_argv runs the program with its arguments and reports its exit, once" {
    if (!is_windows) return error.SkipZigTest;
    var id: u64 = 0;
    // The exit code 7 can only come from the third argument reaching cmd.exe.
    const argv = [_]?[*:0]const u8{ "C:\\Windows\\System32\\cmd.exe", "/d", "/c", "exit 7" };
    const h = zterm_create_argv(24, 80, &argv, argv.len, &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    var code: c_int = -1;
    var sig: c_int = -1;
    try std.testing.expect(awaitExit(h, &code, &sig));
    try std.testing.expectEqual(@as(c_int, 7), code);
    try std.testing.expectEqual(@as(c_int, 0), sig);
    try std.testing.expect(!zterm_take_exit(h, &code, &sig));
    _ = zterm_drain(h);
    try std.testing.expect(!zterm_take_exit(h, &code, &sig));
}

test "windows: a pane's environment carries TERM, COLORTERM and its pane id" {
    if (!is_windows) return error.SkipZigTest;
    var id: u64 = 0;
    const argv = [_]?[*:0]const u8{ "C:\\Windows\\System32\\cmd.exe", "/d", "/c", "echo T=%TERM% C=%COLORTERM% & ping -n 3 127.0.0.1 >nul" };
    const h = zterm_create_argv(24, 80, &argv, argv.len, &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    try std.testing.expect(try paneShows(h, 0, "T=xterm-256color C=truecolor"));
}

test "zterm_create_argv refuses an empty or relative argv" {
    var id: u64 = 0;
    const rel = [_]?[*:0]const u8{"sh"};
    try std.testing.expect(zterm_create_argv(24, 80, &rel, rel.len, &id) == null);
    try std.testing.expect(zterm_create_argv(24, 80, &rel, 0, &id) == null);
    try std.testing.expect(zterm_create_argv(24, 80, null, 1, &id) == null);
    const holed = [_]?[*:0]const u8{ "/bin/sh", null };
    try std.testing.expect(zterm_create_argv(24, 80, &holed, holed.len, &id) == null);
}

test "view protocol: hello, a full frame, then only what changed, and nothing when nothing did" {
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const h = zterm_create(6, 40, testSitter(), &id) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    var buf: [64 * 1024]u8 = undefined;

    const hello_len = zterm_view_hello(h, &buf, buf.len);
    try std.testing.expect(hello_len > 0);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf[0..@intCast(hello_len)], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("hello", parsed.value.object.get("t").?.string);
        try std.testing.expectEqual(@as(i64, @intCast(id)), parsed.value.object.get("pane").?.integer);
        try std.testing.expectEqual(@as(usize, 256), parsed.value.object.get("theme").?.object.get("palette").?.array.items.len);
    }

    // Start from a known screen whatever the sitter printed.
    _ = zterm_drain(h);
    const clear = "\x1b[2J\x1b[Hfirst line\r\nsecond";
    zterm_feed(h, clear, clear.len);

    // A buffer too small says how much is needed and consumes nothing.
    var tiny: [8]u8 = undefined;
    const need = zterm_view_frame(h, false, &tiny, tiny.len);
    try std.testing.expect(need < 0);
    const n1 = zterm_view_frame(h, false, &buf, buf.len);
    try std.testing.expectEqual(-need, n1);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf[0..@intCast(n1)], .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        try std.testing.expectEqualStrings("frame", o.get("t").?.string);
        try std.testing.expectEqual(@as(i64, 1), o.get("seq").?.integer);
        try std.testing.expect(o.get("full").?.bool);
        try std.testing.expectEqual(@as(i64, 6), o.get("rows").?.integer);
        try std.testing.expectEqual(@as(usize, 6), o.get("lines").?.array.items.len);
        const row0 = o.get("lines").?.array.items[0].object.get("spans").?.array.items[0].object.get("text").?.string;
        try std.testing.expectEqualStrings("first line", row0);
        try std.testing.expectEqual(@as(i64, 1), o.get("cursor").?.object.get("y").?.integer);
    }
    // Nothing changed: nothing to send.
    try std.testing.expectEqual(@as(c_long, 0), zterm_view_frame(h, false, &buf, buf.len));

    // One row changes: a frame with that row alone.
    const more = " half";
    zterm_feed(h, more, more.len);
    const n2 = zterm_view_frame(h, false, &buf, buf.len);
    try std.testing.expect(n2 > 0);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf[0..@intCast(n2)], .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        try std.testing.expectEqual(@as(i64, 2), o.get("seq").?.integer);
        try std.testing.expect(!o.get("full").?.bool);
        const lines = o.get("lines").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), lines.len);
        try std.testing.expectEqual(@as(i64, 1), lines[0].object.get("y").?.integer);
        try std.testing.expectEqualStrings("second half", lines[0].object.get("spans").?.array.items[0].object.get("text").?.string);
    }

    // The cursor alone moving is a frame with no rows; a resize is a full one.
    const up = "\x1b[H";
    zterm_feed(h, up, up.len);
    const n3 = zterm_view_frame(h, false, &buf, buf.len);
    try std.testing.expect(n3 > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n3)], "\"lines\":[]") != null);
    _ = zterm_resize(h, 8, 50);
    const n4 = zterm_view_frame(h, false, &buf, buf.len);
    try std.testing.expect(n4 > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n4)], "\"full\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n4)], "\"rows\":8") != null);

    // History answers in the protocol's shape; NULL handles answer nothing.
    const hist = zterm_view_history(h, 0, 10, &buf, buf.len);
    try std.testing.expect(hist > 0);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..@intCast(hist)], "{\"t\":\"history\""));
    try std.testing.expectEqual(@as(c_long, 0), zterm_view_frame(null, true, &buf, buf.len));
    try std.testing.expectEqual(@as(c_long, 0), zterm_view_hello(null, &buf, buf.len));
}

test "zterm_create_in starts the shell in the directory asked for, and refuses a relative one" {
    try pty.skipIfUnavailable();
    if (is_windows) return error.SkipZigTest;
    try std.testing.expect(zterm_create_in(6, 40, "/bin/sh", "relative/dir", null) == null);
    const h = zterm_create_in(6, 60, "/bin/sh", "/usr/share", null) orelse return error.CreateFailed;
    defer zterm_destroy(h);
    // The answer may come on the prompt's own line, when this is typed before the prompt
    // is there. What is typed is on the screen too, but without the folder's name.
    const ask = "echo \"in:$(pwd -P):\"\n";
    _ = zterm_send(h, ask, ask.len);
    var buf: [32 * 1024]u8 = undefined;
    var seen = false;
    var tries: usize = 0;
    while (!seen and tries < 200) : (tries += 1) {
        _ = zterm_pump(h, 25);
        const n = zterm_view_frame(h, true, &buf, buf.len);
        if (n > 0 and std.mem.indexOf(u8, buf[0..@intCast(n)], "in:/usr/share:") != null) seen = true;
    }
    try std.testing.expect(seen);
}

test "version string is well formed" {
    const v = std.mem.sliceTo(zterm_version(), 0);
    try std.testing.expect(v.len >= 5);
}

test "theme C-ABI roundtrip + layout" {
    const txt = "preset = matrix\nbackground = #010203\n";
    zterm_set_theme_text(txt.ptr, txt.len);
    var ct: CTheme = undefined;
    zterm_get_theme(&ct);
    try std.testing.expectEqual(@as(u8, 0x01), ct.bg.r); // override applied
    try std.testing.expectEqual(@as(u8, 0x00), ct.fg.r); // matrix green
    try std.testing.expectEqual(@as(u8, 0xFF), ct.fg.g);
    try std.testing.expectEqual(@as(u8, 1), ct.bold_is_bright);
    zterm_reset_theme();
    zterm_get_theme(&ct);
    try std.testing.expectEqual(@as(u8, 0xD9), ct.fg.r); // default fg restored
    // CRgb is tightly packed so [16]CRgb maps cleanly to the Swift side
    try std.testing.expectEqual(@as(usize, 3), @sizeOf(CRgb));
}
