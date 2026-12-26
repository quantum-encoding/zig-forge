//! The visible multiplexer: `zterm` run bare (or `zterm new`) in a terminal.
//! Windows, splits and copy mode inside the terminal you ran it in, rendered
//! with the portable diff-ANSI renderer. The CLI lives in zterm.zig; this
//! module is its interactive half.
//!
//! One process owns this session: Ctrl-b d QUITS it and every shell in it.
//! Sessions that survive the terminal closing are `zterm server` +
//! `zterm attach <pane>`.
//!
//! Keys (prefix Ctrl-b):
//!   d  quit              c  new window          n / p  next / previous window
//!   %  split horizontal  "  split vertical     o      next pane
//!   [  copy mode (j/k u/d g/G scroll, / search, n next, q/Esc/Enter exit)

const std = @import("std");
const posix = std.posix;
const c = std.c;
const lib = @import("lib.zig");
const ctl = @import("ctl.zig");
const sys = @import("sys.zig");
const fdlimit = @import("fdlimit.zig");
const winpty = if (sys.is_windows) @import("pty_windows.zig") else struct {};

/// Standard input for the terminal calls (the Windows versions use the
/// console and ignore it).
const STDIN: sys.fd_t = if (sys.is_windows) 0 else posix.STDIN_FILENO;

/// A rendered frame to standard output.
fn flushOut(bytes: []const u8) void {
    if (sys.is_windows) return winpty.writeStdout(bytes);
    _ = c.write(posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}

/// This toolchain's std.c doesn't expose signal(3); declare the libc extern
/// directly (same pattern as zig_ai's execvp). Portable signal() over
/// sigaction per the guardian_shield lesson (platform-specific struct layout).
const SignalHandler = ?*const fn (c_int) callconv(.c) void;
extern "c" fn signal(sig: c_int, handler: SignalHandler) SignalHandler;


/// Copy-mode '/' search: jump the view so the next scrollback line OLDER than
/// the current top that contains `needle` sits at the top row. ASCII,
/// case-sensitive ('n' repeats from the new position).
fn searchScrollback(t: *lib.Terminal, needle: []const u8) void {
    if (needle.len == 0 or t.scrollback.len == 0) return;
    var line_buf: [512]u8 = undefined;
    const cur = @min(t.scrollback_offset, t.scrollback.len);
    var idx: usize = t.scrollback.len - cur; // history index of the view top
    while (idx > 0) {
        idx -= 1;
        const cells = t.scrollback.line(idx);
        var n: usize = 0;
        for (cells) |cell| {
            if (n >= line_buf.len) break;
            if (cell.width == 0 or cell.char == 0) continue;
            line_buf[n] = if (cell.char < 0x80) @intCast(cell.char) else '?';
            n += 1;
        }
        if (std.mem.indexOf(u8, line_buf[0..n], needle) != null) {
            t.scrollback_offset = t.scrollback.len - idx;
            return;
        }
    }
}

/// One SGR-encoded mouse report from the host terminal: ESC [ < b ; x ; y (M|m).
const MouseEvent = struct { btn: u32, col: u16, row: u16, press: bool, len: usize };

/// Parse an SGR mouse report at the start of `buf` (caller verified ESC [ <).
fn parseSgrMouse(buf: []const u8) ?MouseEvent {
    var nums = [3]u32{ 0, 0, 0 };
    var ni: usize = 0;
    var i: usize = 3;
    while (i < buf.len and i < 24) : (i += 1) {
        const ch = buf[i];
        if (ch >= '0' and ch <= '9') {
            nums[ni] = nums[ni] * 10 + (ch - '0');
        } else if (ch == ';') {
            ni += 1;
            if (ni > 2) return null;
        } else if (ch == 'M' or ch == 'm') {
            if (ni != 2) return null;
            return .{
                .btn = nums[0],
                .col = @intCast((@max(nums[1], 1) - 1) & 0xFFFF),
                .row = @intCast((@max(nums[2], 1) - 1) & 0xFFFF),
                .press = ch == 'M',
                .len = i + 1,
            };
        } else return null;
    }
    return null;
}

/// Route a host mouse event: wheel scrolls the pane under the cursor (or is
/// forwarded when its app tracks the mouse); a click on an unfocused pane
/// focuses it (and is consumed — first click selects, tmux-style); clicks on
/// the focused pane forward to tracking apps with pane-local coordinates.
fn handleMouse(sess: *lib.Session, ev: MouseEvent, force_redraw: *bool) void {
    const w = sess.getActiveWindow();
    var target: ?*lib.session.Pane = null;
    var tidx: usize = 0;
    for (w.panes.items, 0..) |p, pi| {
        if (p.rect.contains(ev.col, ev.row)) {
            target = p;
            tidx = pi;
            break;
        }
    }
    const pane = target orelse return;
    const t = &pane.terminal;
    const lr = ev.row - pane.rect.y;
    const lc = ev.col - pane.rect.x;

    if (ev.btn == 64 or ev.btn == 65) { // wheel
        if (!ev.press) return;
        if (t.modes.mouse_tracking != .none) {
            var b: [32]u8 = undefined;
            const seq = std.fmt.bufPrint(&b, "\x1b[<{d};{d};{d}M", .{ ev.btn, lc + 1, lr + 1 }) catch return;
            _ = pane.typeInput(seq);
        } else if (t.modes.alt_screen) {
            // xterm "alternate scroll": arrows for less/man.
            const seq: []const u8 = if (t.modes.app_cursor)
                (if (ev.btn == 64) "\x1bOA" else "\x1bOB")
            else
                (if (ev.btn == 64) "\x1b[A" else "\x1b[B");
            var k: usize = 0;
            while (k < 3) : (k += 1) _ = pane.typeInput(seq);
        } else {
            const cur = @min(t.scrollback_offset, t.scrollback.len);
            t.scrollback_offset = if (ev.btn == 64)
                @min(cur + 3, t.scrollback.len)
            else
                cur -| 3;
        }
        return;
    }

    if (ev.press and w.active_pane_idx != tidx) {
        w.panes.items[w.active_pane_idx].active = false;
        w.active_pane_idx = tidx;
        pane.active = true;
        force_redraw.* = true;
        return; // the focusing click is consumed
    }

    if (t.modes.mouse_tracking != .none and t.modes.mouse_sgr) {
        var b: [32]u8 = undefined;
        const fin: u8 = if (ev.press) 'M' else 'm';
        const seq = std.fmt.bufPrint(&b, "\x1b[<{d};{d};{d}{c}", .{ ev.btn, lc + 1, lr + 1, fin }) catch return;
        _ = pane.typeInput(seq);
    }
}

/// Run the visible multiplexer in this terminal until the user quits.
/// `session_name` names the session (`zterm new -s NAME`).
pub fn run(allocator: std.mem.Allocator, session_name: []const u8) !void {
    try runServer(allocator, session_name);
}



fn runServer(allocator: std.mem.Allocator, session_name: []const u8) !void {
    _ = fdlimit.raise();
    // Get terminal size (kept current via SIGWINCH below)
    var size = lib.pty.getTerminalSize(STDIN) catch lib.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    // A fresh PTY reports 0x0 until the host sets a winsize; `ws_row - 1`
    // below would underflow u16. Fall back until a real SIGWINCH arrives.
    if (size.ws_row < 2 or size.ws_col < 2) {
        size.ws_row = 24;
        size.ws_col = 80;
    }

    const rect = lib.Rect{
        .x = 0,
        .y = 0,
        .width = size.ws_col,
        .height = size.ws_row - 1, // -1 for status bar
    };

    // Create session manager
    var session_manager = lib.SessionManager.init(allocator);
    defer session_manager.deinit();

    // Create initial session
    const initial_session = try session_manager.createSession(session_name, rect, 10000);

    // Spawn shell in first pane
    const window = initial_session.getActiveWindow();
    const pane = window.getActivePane();

    const shell = if (sys.is_windows)
        (sys.getenv("COMSPEC") orelse "C:\\Windows\\System32\\cmd.exe")
    else if (std.c.getenv("SHELL")) |s| std.mem.sliceTo(s, 0) else "/bin/bash";
    const env = if (sys.is_windows) try winpty.environ() else std.c.environ;
    try pane.spawn(shell, env);

    // Initialize renderer
    var renderer = lib.Renderer.init(allocator);
    defer renderer.deinit();

    // Enter raw mode and alternate screen
    var raw_mode = try lib.RawMode.enter(STDIN);
    // Windows: the console cannot join a socket poll set; a thread forwards it.
    const stdin_fd: sys.fd_t = if (sys.is_windows) try winpty.stdinSocket() else STDIN;
    defer raw_mode.exit();

    renderer.beginFrame();
    try renderer.enterAltScreen();
    try renderer.hideCursor();
    try renderer.clearScreen();
    // SGR mouse (1000/1006): click-to-focus panes, wheel scrollback, and
    // forwarding to tracking apps. Host-native selection still works with the
    // usual modifier (⌥/Shift) as in tmux.
    try renderer.enableMouse();
    flushOut(renderer.getOutput());

    // Host terminal resize: the handler only sets a flag; the loop re-reads the
    // size and resizes the session. Portable signal() per the guardian_shield
    // lesson (sigaction's struct layout is platform-specific and has crashed
    // before). poll() returning EINTR is already swallowed by the `catch 0`.
    const winch = struct {
        var got = std.atomic.Value(bool).init(false);
        fn handle(_: c_int) callconv(.c) void {
            got.store(true, .monotonic);
        }
    };
    // Windows has no SIGWINCH: the console's size is re-read on every pass.
    if (!sys.is_windows) _ = signal(@intFromEnum(std.c.SIG.WINCH), winch.handle);

    // Input state
    var prefix_active = false;
    const cfg = lib.Config{};

    var running = true;
    var input_buf: [4096]u8 = undefined;
    var pty_buf: [65536]u8 = undefined;

    // Control socket — `zterm cli list/send/capture/split/...` drives THIS
    // visible mux (the wezterm-cli model). Best-effort: a mux without remote
    // control is degraded, not broken, so bind failures are swallowed.
    var control: ?ctl.Ctl = ctl.bind(allocator) catch null;
    defer if (control) |*ct| ct.deinit(allocator);

    // Layout/window changes need a clear + full repaint: dirty-row rendering
    // only touches rows the panes wrote, never cells the OLD layout owned.
    var force_redraw = false;

    // Copy mode (Ctrl-b [): keyboard scrollback navigation + '/' search over
    // the focused pane's history. Keys are consumed, never forwarded.
    var copy_mode = false;
    var search_input = false;
    var search_buf: [96]u8 = undefined;
    var search_len: usize = 0;
    var mode_hint_buf: [160]u8 = undefined;

    // Poll set rebuilt per iteration: stdin + every pane's PTY (all windows).
    var poll_fds: std.ArrayList(sys.pollfd) = .empty;
    defer poll_fds.deinit(allocator);
    var poll_panes: std.ArrayList(*lib.session.Pane) = .empty;
    defer poll_panes.deinit(allocator);
    var poll_windows: std.ArrayList(*lib.session.Window) = .empty;
    defer poll_windows.deinit(allocator);

    // Main event loop — poll() is portable across Linux (epoll equivalent) and
    // Darwin (kqueue equivalent) without per-platform code.
    while (running) {
        // Apply a pending host resize before anything reads pane geometry:
        // grid + PTY follow the new size (SIGWINCH reaches the shell), and a
        // clear + full redraw flushes stale rows the smaller frame won't touch.
        if (sys.is_windows) {
            if (lib.pty.getTerminalSize(STDIN) catch null) |ns| {
                if (ns.ws_row != size.ws_row or ns.ws_col != size.ws_col) winch.got.store(true, .monotonic);
            }
        }
        if (winch.got.swap(false, .monotonic)) {
            if (lib.pty.getTerminalSize(STDIN) catch null) |ns| {
                if (ns.ws_row < 2 or ns.ws_col < 2) continue; // bogus size; keep current
                size = ns;
                initial_session.resize(.{
                    .x = 0,
                    .y = 0,
                    .width = ns.ws_col,
                    .height = ns.ws_row - 1, // -1 for status bar
                }) catch {};
                renderer.beginFrame();
                try renderer.clearScreen();
                flushOut(renderer.getOutput());
            }
        }

        // Nobody is waited for: not a program that does not read what is typed,
        // nor a client of the control socket.
        const now = sys.monotonicNs();
        const ctl_ptr: ?*ctl.Ctl = if (control) |*ct| ct else null;
        var wake = @min(100, ctl.tendInput(ctl_ptr, initial_session, now));
        if (ctl_ptr) |ct| wake = @min(wake, ct.clients.tend(now));

        // Poll stdin + EVERY pane's PTY across all windows: a busy pane in a
        // background split/window must keep draining, or its app blocks on a
        // full PTY buffer the moment focus leaves it — the whole point of a
        // multiplexer is that it doesn't.
        poll_fds.clearRetainingCapacity();
        poll_panes.clearRetainingCapacity();
        poll_windows.clearRetainingCapacity();
        try poll_fds.append(allocator, .{ .fd = stdin_fd, .events = sys.POLL.IN, .revents = 0 });
        for (initial_session.windows.items) |w| {
            for (w.panes.items) |p| {
                const fd = p.getFd() orelse continue;
                const want_out: i16 = if (p.input.wantsPoll()) sys.POLL.OUT else 0;
                try poll_fds.append(allocator, .{ .fd = fd, .events = sys.POLL.IN | want_out, .revents = 0 });
                try poll_panes.append(allocator, p);
                try poll_windows.append(allocator, w);
            }
        }
        // Control socket and its clients last, so pane indices stay 1..len(poll_panes).
        const ctl_idx = poll_fds.items.len;
        if (ctl_ptr) |ct| {
            const can_accept = ct.clients.canAccept();
            if (!can_accept) wake = @min(wake, 10);
            try poll_fds.append(allocator, .{ .fd = ct.fd, .events = if (can_accept) sys.POLL.IN else 0, .revents = 0 });
            try ct.clients.addPolls(&poll_fds);
        }

        const n_ready = sys.poll(poll_fds.items, @intCast(@max(wake, 0))) catch 0;

        if (n_ready > 0) {
            // Handle user input from stdin
            if (poll_fds.items[0].revents & sys.POLL.IN != 0) {
                const n = sys.read(stdin_fd, &input_buf) catch 0;
                if (n == 0) {
                    running = false;
                } else {
                    var ii: usize = 0;
                    while (ii < n) : (ii += 1) {
                        const byte = input_buf[ii];
                        // SGR mouse report from the host (we enabled 1000/1006):
                        // consume it whole before prefix/typing dispatch.
                        if (byte == 0x1b and ii + 2 < n and input_buf[ii + 1] == '[' and input_buf[ii + 2] == '<') {
                            if (parseSgrMouse(input_buf[ii..n])) |ev| {
                                handleMouse(initial_session, ev, &force_redraw);
                                ii += ev.len - 1; // loop's increment finishes it
                                continue;
                            }
                        }
                        if (copy_mode) {
                            const cm_term = &initial_session.getActiveWindow().getActivePane().terminal;
                            if (search_input) {
                                if (byte == 0x0d) { // Enter → run the search
                                    search_input = false;
                                    searchScrollback(cm_term, search_buf[0..search_len]);
                                } else if (byte == 0x1b) { // Esc → cancel input
                                    search_input = false;
                                    search_len = 0;
                                } else if (byte == 0x7f or byte == 0x08) {
                                    if (search_len > 0) search_len -= 1;
                                } else if (byte >= 0x20 and byte < 0x7f and search_len < search_buf.len) {
                                    search_buf[search_len] = byte;
                                    search_len += 1;
                                }
                                continue;
                            }
                            const half: usize = @max(1, cm_term.grid.rows / 2);
                            const cur = @min(cm_term.scrollback_offset, cm_term.scrollback.len);
                            switch (byte) {
                                'k' => cm_term.scrollback_offset = @min(cur + 1, cm_term.scrollback.len),
                                'j' => cm_term.scrollback_offset = cur -| 1,
                                'u' => cm_term.scrollback_offset = @min(cur + half, cm_term.scrollback.len),
                                'd' => cm_term.scrollback_offset = cur -| half,
                                'g' => cm_term.scrollback_offset = cm_term.scrollback.len,
                                'G' => cm_term.scrollback_offset = 0,
                                '/' => {
                                    search_input = true;
                                    search_len = 0;
                                },
                                'n' => searchScrollback(cm_term, search_buf[0..search_len]),
                                'q', 0x1b, 0x0d => {
                                    copy_mode = false;
                                    cm_term.scrollback_offset = 0;
                                },
                                else => {},
                            }
                            continue;
                        }
                        if (prefix_active) {
                            // Handle prefix commands
                            prefix_active = false;

                            switch (byte) {
                                'd' => {
                                    // Detach
                                    running = false;
                                },
                                'c' => {
                                    // New window: select it BY INDEX (nextWindow
                                    // from window k of n lands on k+1, not the
                                    // new last window) and spawn its shell — a
                                    // pane without a spawned shell is dead air.
                                    if (initial_session.createWindow() catch null) |new_win| {
                                        _ = initial_session.selectWindow(new_win.index);
                                        new_win.getActivePane().spawn(shell, env) catch {};
                                    }
                                    force_redraw = true;
                                },
                                'n' => {
                                    // Next window
                                    initial_session.nextWindow();
                                    force_redraw = true;
                                },
                                'p' => {
                                    // Previous window
                                    initial_session.prevWindow();
                                    force_redraw = true;
                                },
                                '%' => {
                                    // Split horizontal + spawn a shell in the new pane
                                    const active_window = initial_session.getActiveWindow();
                                    if (active_window.split(.horizontal, 10000) catch null) |new_pane| {
                                        new_pane.spawn(shell, env) catch {};
                                    }
                                    force_redraw = true;
                                },
                                '"' => {
                                    // Split vertical + spawn a shell in the new pane
                                    const active_window = initial_session.getActiveWindow();
                                    if (active_window.split(.vertical, 10000) catch null) |new_pane| {
                                        new_pane.spawn(shell, env) catch {};
                                    }
                                    force_redraw = true;
                                },
                                'o' => {
                                    // Next pane
                                    initial_session.getActiveWindow().focusNext();
                                },
                                '[' => {
                                    // Copy mode: j/k u/d g/G scroll, / search,
                                    // n next match, q/Esc/Enter exit.
                                    copy_mode = true;
                                },
                                else => {
                                    // Unknown command, send raw
                                    const active_pane = initial_session.getActiveWindow().getActivePane();
                                    _ = active_pane.typeInput(&[_]u8{byte});
                                },
                            }
                        } else if (byte == cfg.prefix_key.char - 'a' + 1 and cfg.prefix_key.mods.ctrl) {
                            // Prefix key pressed (Ctrl-b = 0x02)
                            prefix_active = true;
                        } else if (byte == 0x02) {
                            // Ctrl-b
                            prefix_active = true;
                        } else {
                            // Send to active pane
                            const active_pane = initial_session.getActiveWindow().getActivePane();
                            _ = active_pane.typeInput(&[_]u8{byte});
                        }
                    }
                }
            }

            // Drain every pane with output ready (poll_fds[i+1] ↔ poll_panes[i]).
            // Panes created by a split THIS iteration aren't in the set yet;
            // the next iteration picks them up.
            for (poll_panes.items, 0..) |p, i| {
                if (poll_fds.items[i + 1].revents & sys.POLL.IN == 0) continue;
                const n = p.readOutput(&pty_buf) catch continue;
                if (n > 0) {
                    p.processOutput(pty_buf[0..n]);
                    // zterm IS this pane's terminal: answer its DA/CPR/OSC
                    // queries, or vim, fzf and friends wait and time out.
                    p.flushResponses();
                    // Output landing in a background window → status-bar '#'.
                    const w = poll_windows.items[i];
                    if (w != initial_session.getActiveWindow()) w.activity = true;
                }
            }

            if (ctl_ptr) |ct| {
                ct.clients.afterPoll(poll_fds.items[ctl_idx + 1 ..]);
                if (poll_fds.items[ctl_idx].revents & sys.POLL.IN != 0) ct.clients.letIn(ct.fd);
            }
        }
        // CLI clients (`zterm cli ...`) that want to drive this mux.
        if (ctl_ptr) |ct| {
            if (ctl.serve(ct, initial_session, shell, env, allocator)) force_redraw = true;
        }

        // Render
        renderer.beginFrame();
        try renderer.hideCursor();

        const active_window = initial_session.getActiveWindow();
        if (force_redraw) {
            force_redraw = false;
            try renderer.clearScreen();
            for (active_window.panes.items) |p| p.terminal.markAllDirty();
        }
        try renderer.renderWindow(active_window, active_window.panes.items.len > 1);

        // Status bar
        active_window.activity = false; // it's on screen; the flag is for others
        const focused_term = &active_window.getActivePane().terminal;
        const mode_hint: []const u8 = if (search_input)
            std.fmt.bufPrint(&mode_hint_buf, "SEARCH: {s}_", .{search_buf[0..search_len]}) catch ""
        else if (copy_mode)
            std.fmt.bufPrint(&mode_hint_buf, "COPY [{d}/{d}]  j/k u/d g/G scroll · / search · n next · q quit", .{
                @min(focused_term.scrollback_offset, focused_term.scrollback.len),
                focused_term.scrollback.len,
            }) catch ""
        else
            "";
        try renderer.renderStatusBar(
            &cfg.status_bar,
            initial_session,
            size.ws_row,
            size.ws_col,
            mode_hint,
        );

        // Position cursor
        const active_pane = active_window.getActivePane();
        const term = &active_pane.terminal;
        if (term.modes.cursor_visible) {
            try renderer.showCursor();
        }

        // Write output
        flushOut(renderer.getOutput());

        // Reap dead panes in the active window (any pane, not just the focused
        // one). Empty window → close it; last window empty → exit. The reflow
        // after removePane re-tiles the survivors over the freed space.
        var pi: usize = 0;
        while (pi < active_window.panes.items.len) {
            const p = active_window.panes.items[pi];
            if (p.isAlive()) {
                pi += 1;
                continue;
            }
            if (active_window.panes.items.len <= 1) {
                if (!initial_session.removeWindow(initial_session.active_window_idx)) {
                    running = false;
                }
                force_redraw = true;
                break; // active_window is gone (or we're exiting)
            }
            _ = active_window.removePaneReflow(p.id);
            force_redraw = true;
        }
    }

    // Cleanup
    renderer.beginFrame();
    try renderer.disableMouse();
    try renderer.exitAltScreen();
    try renderer.showCursor();
    flushOut(renderer.getOutput());
}



