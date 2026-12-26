//! Session Management
//!
//! Manages the hierarchy of sessions, windows, and panes.
//! Each session can have multiple windows, and each window can have multiple panes.

const std = @import("std");
const pty_mod = @import("pty.zig");
const sys = @import("sys.zig");
const InputQueue = @import("input_queue.zig").InputQueue;
const terminal_mod = @import("terminal.zig");
const parser_mod = @import("parser.zig");
const config = @import("config.zig");

const Pty = pty_mod.Pty;
const Terminal = terminal_mod.Terminal;
const Parser = parser_mod.Parser;

/// Unique identifier for panes
pub const PaneId = u32;

/// Pane split direction
pub const SplitDirection = enum {
    horizontal, // Split left/right
    vertical, // Split top/bottom
};

/// Rectangle representing pane dimensions
pub const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,

    pub fn contains(self: Rect, x: u16, y: u16) bool {
        return x >= self.x and x < self.x + self.width and
            y >= self.y and y < self.y + self.height;
    }

    pub fn splitHorizontal(self: Rect, ratio: f32) struct { left: Rect, right: Rect } {
        const left_width: u16 = @intFromFloat(@as(f32, @floatFromInt(self.width)) * ratio);
        const right_width = self.width - left_width - 1; // -1 for border

        return .{
            .left = .{
                .x = self.x,
                .y = self.y,
                .width = left_width,
                .height = self.height,
            },
            .right = .{
                .x = self.x + left_width + 1,
                .y = self.y,
                .width = right_width,
                .height = self.height,
            },
        };
    }

    pub fn splitVertical(self: Rect, ratio: f32) struct { top: Rect, bottom: Rect } {
        const top_height: u16 = @intFromFloat(@as(f32, @floatFromInt(self.height)) * ratio);
        const bottom_height = self.height - top_height - 1; // -1 for border

        return .{
            .top = .{
                .x = self.x,
                .y = self.y,
                .width = self.width,
                .height = top_height,
            },
            .bottom = .{
                .x = self.x,
                .y = self.y + top_height + 1,
                .width = self.width,
                .height = bottom_height,
            },
        };
    }
};

/// A single pane (terminal + shell)
pub const Pane = struct {
    id: PaneId,
    allocator: std.mem.Allocator,

    // PTY and process
    pty: ?Pty,

    // Terminal emulation
    terminal: Terminal,
    parser: Parser,

    // Pane geometry within window
    rect: Rect,

    // Pane state
    active: bool,
    zoomed: bool,
    title: [256]u8,
    title_len: usize,

    // Working directory
    cwd: [std.fs.max_path_bytes]u8,
    cwd_len: usize,

    /// Queued input delivered on the shell's FIRST OUTPUT (its prompt).
    /// Writing at spawn time races the shell's tty init — zsh calls
    /// tcsetattr(TCSAFLUSH) which DISCARDS anything typed before it's up.
    boot_cmd: [1024]u8,
    boot_len: usize,

    /// Input the program has not read yet, for hosts that use `typeInput` and
    /// tend it from their loop.
    input: InputQueue = .{},

    /// Set once this pane's child exit has been handed to the host. The pane's
    /// master fd keeps reporting EOF/HUP on every poll forever, so without
    /// this latch each drain would re-raise the same exit and the host would
    /// redraw its "process exited" bar every frame.
    exit_reported: bool = false,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, id: PaneId, rect: Rect, scrollback: u32) !*Self {
        const pane = try allocator.create(Self);
        errdefer allocator.destroy(pane);

        pane.* = .{
            .id = id,
            .allocator = allocator,
            .pty = null,
            .terminal = try Terminal.init(allocator, rect.height, rect.width, scrollback),
            .parser = Parser.init(),
            .rect = rect,
            .active = false,
            .zoomed = false,
            .title = undefined,
            .title_len = 0,
            .cwd = undefined,
            .cwd_len = 0,
            .boot_cmd = undefined,
            .boot_len = 0,
        };

        return pane;
    }

    /// Queue input to be typed once the shell shows signs of life (first
    /// output). A trailing newline is the caller's choice.
    pub fn setBootCommand(self: *Self, cmd: []const u8) void {
        const n = @min(cmd.len, self.boot_cmd.len);
        @memcpy(self.boot_cmd[0..n], cmd[0..n]);
        self.boot_len = n;
        // A POSIX tty takes LF as end-of-line; a Windows console's Enter is
        // CR, and a bare LF there is not a submit.
        if (sys.is_windows) {
            for (self.boot_cmd[0..n], 0..) |*ch, i| {
                if (ch.* == '\n' and (i == 0 or self.boot_cmd[i - 1] != '\r')) ch.* = '\r';
            }
        }
    }

    pub fn deinit(self: *Self) void {
        if (self.pty) |*p| {
            p.close();
        }
        self.terminal.deinit();
        self.input.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Spawn a shell in this pane
    pub fn spawn(self: *Self, shell: []const u8, env: [*:null]const ?[*:0]const u8) !void {
        return self.spawnIn(shell, env, null);
    }

    /// Spawn a shell in this pane, starting in `cwd` (null = inherit). The
    /// directory is recorded as the pane's cwd, which is what `list` reports
    /// where the platform cannot read a live one.
    pub fn spawnIn(self: *Self, shell: []const u8, env: [*:null]const ?[*:0]const u8, cwd: ?[]const u8) !void {
        var cwd_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const cwd_z: ?[*:0]const u8 = if (cwd) |d| blk: {
            if (d.len == 0 or d.len > std.fs.max_path_bytes) return error.CwdTooLong;
            @memcpy(cwd_buf[0..d.len], d);
            cwd_buf[d.len] = 0;
            break :blk @ptrCast(&cwd_buf);
        } else null;

        var pty = try Pty.create();
        errdefer pty.close();

        // Set PTY size to match terminal
        try pty.setSize(self.rect.height, self.rect.width);

        // A login shell, as Terminal.app and tmux start one: argv[0] is the
        // shell's name with a leading `-`. Only a login shell reads
        // /etc/zprofile (path_helper: /etc/paths, so /usr/local/bin) and
        // ~/.zprofile. An app opened from the Dock inherits launchd's
        // /usr/bin:/bin:/usr/sbin:/sbin, so a non-login shell in it cannot find
        // anything installed under /usr/local/bin or added in ~/.zprofile.
        if (shell.len == 0 or shell.len > 254) return error.ShellPathTooLong;
        var shell_buf: [256:0]u8 = undefined;
        @memcpy(shell_buf[0..shell.len], shell);
        shell_buf[shell.len] = 0;

        // Windows has no login-shell convention: argv[0] is the program's
        // own name (cmd.exe would read a leading `-` as part of its command).
        const base = std.fs.path.basename(shell);
        var name_buf: [256:0]u8 = undefined;
        if (sys.is_windows) {
            @memcpy(name_buf[0..shell.len], shell);
            name_buf[shell.len] = 0;
        } else {
            name_buf[0] = '-';
            @memcpy(name_buf[1 .. 1 + base.len], base);
            name_buf[1 + base.len] = 0;
        }

        const argv = [_:null]?[*:0]const u8{&name_buf};
        try pty.spawnIn(&shell_buf, &argv, env, cwd_z);

        self.pty = pty;
        if (cwd) |d| {
            @memcpy(self.cwd[0..d.len], d);
            self.cwd_len = d.len;
        }
    }

    /// Run `argv` as this pane's own process, starting in `cwd` (null =
    /// inherit). `argv[0]` is the absolute path executed (execve does no PATH
    /// search) and is also what the program sees as its name. No shell is
    /// started and nothing is typed: the program IS the pane.
    pub fn spawnArgvIn(self: *Self, alloc: std.mem.Allocator, argv: []const [:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: ?[]const u8) !void {
        if (argv.len == 0 or !std.fs.path.isAbsolute(argv[0])) return error.ArgvNeedsAbsolutePath;
        var cwd_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const cwd_z: ?[*:0]const u8 = if (cwd) |d| blk: {
            if (d.len == 0 or d.len > std.fs.max_path_bytes) return error.CwdTooLong;
            @memcpy(cwd_buf[0..d.len], d);
            cwd_buf[d.len] = 0;
            break :blk @ptrCast(&cwd_buf);
        } else null;

        // The vector execve reads: every entry, then the terminating null.
        const vec = try alloc.allocSentinel(?[*:0]const u8, argv.len, null);
        defer alloc.free(vec);
        for (argv, 0..) |a, i| vec[i] = a.ptr;

        var pty = try Pty.create();
        errdefer pty.close();
        try pty.setSize(self.rect.height, self.rect.width);
        try pty.spawnIn(argv[0].ptr, vec.ptr, env, cwd_z);

        self.pty = pty;
        if (cwd) |d| {
            @memcpy(self.cwd[0..d.len], d);
            self.cwd_len = d.len;
        }
    }

    /// Process input data from the PTY.
    ///
    /// Fast path: while the parser is in ground state, sweep the input in
    /// 16-byte SIMD chunks. A chunk that is entirely printable ASCII
    /// (0x20..0x7E — no control bytes, no DEL, no UTF-8 lead/continuation)
    /// bypasses the state machine entirely and is bulk-written to the grid.
    /// Any control/non-ASCII byte (or a non-ground parser state) drops to the
    /// scalar state machine for that byte, then the sweep resumes.
    pub fn processOutput(self: *Self, data: []const u8) void {
        // First output = the shell survived its tty init; deliver the queued
        // boot command now (see setBootCommand for why not at spawn).
        if (self.boot_len > 0 and data.len > 0) {
            const n = self.boot_len;
            self.boot_len = 0;
            self.sendInput(self.boot_cmd[0..n]) catch {};
        }
        feedOutput(&self.parser, &self.terminal, data);
    }

    /// Answer the terminal queries this pane's application asked (DA1/DA2,
    /// CPR, OSC 10/11): the emulator queues each reply as it parses the
    /// query, and this writes them back to the application. Call after
    /// `processOutput` wherever zterm IS the terminal — the visible mux and
    /// `zterm server`. NOT called inside `processOutput`: an embedding host
    /// (the Swift app) drains the same queue through `zterm_take_responses`
    /// and writes the replies itself, and would otherwise answer twice.
    pub fn flushResponses(self: *Self) void {
        const t = &self.terminal;
        if (t.resp_len == 0) return;
        _ = self.typeInput(t.resp_pending[0..t.resp_len]);
        t.resp_len = 0;
    }

    /// Type `data`, behind what still waits to be read. Never waits: the host
    /// calls `input.tend` until all of it is in. False if it cannot be typed.
    pub fn typeInput(self: *Self, data: []const u8) bool {
        const fd = self.getFd() orelse return false;
        return self.input.push(self.allocator, fd, data);
    }

    /// Send input to the PTY
    pub fn sendInput(self: *Self, data: []const u8) !void {
        _ = try self.writeInput(data);
    }

    /// Like `sendInput` but reports how many bytes reached the PTY. Can be
    /// short of `data.len` when the child has stopped reading — see
    /// `Pty.write`. Callers that must not silently drop input (paste) use this.
    pub fn writeInput(self: *Self, data: []const u8) !usize {
        if (self.pty) |*p| {
            return p.write(data);
        }
        return 0;
    }

    /// Read available output from PTY
    pub fn readOutput(self: *Self, buf: []u8) !usize {
        if (self.pty) |*p| {
            return p.read(buf);
        }
        return 0;
    }

    /// Resize the pane
    pub fn resize(self: *Self, rect: Rect) !void {
        self.rect = rect;
        try self.terminal.resize(rect.height, rect.width);
        if (self.pty) |*p| {
            try p.setSize(rect.height, rect.width);
        }
    }

    /// Check if the pane's process is still alive
    pub fn isAlive(self: *Self) bool {
        if (self.pty) |*p| {
            return p.isAlive();
        }
        return false;
    }

    /// Re-export so consumers don't have to reach through pty_mod.
    pub const PtyExitStatus = pty_mod.Pty.ExitStatus;

    /// How this pane's child ended, or null while it is still running / was
    /// never spawned. Only populated once `isAlive` has observed the exit.
    pub fn exitStatus(self: *const Self) ?PtyExitStatus {
        if (self.pty) |*p| return p.exit_status;
        return null;
    }

    /// Get the master fd for polling (the relay socket, on Windows)
    pub fn getFd(self: *const Self) ?sys.fd_t {
        if (self.pty) |p| {
            return p.master_fd;
        }
        return null;
    }
};

/// A window containing panes
pub const Window = struct {
    allocator: std.mem.Allocator,
    panes: std.ArrayListUnmanaged(*Pane),
    active_pane_idx: usize,
    name: [64]u8,
    name_len: usize,
    index: u8, // Window number within session
    layout: Layout,
    next_pane_id: PaneId,
    /// The extent the panes tile (window-local layout space).
    rect: Rect,
    /// Output arrived while this window was in the background (status-bar
    /// activity marker; the owner clears it when the window is shown).
    activity: bool = false,

    pub const Layout = enum {
        single,
        horizontal_split,
        vertical_split,
        tiled,
    };

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, index: u8, rect: Rect, scrollback: u32) !*Self {
        const window = try allocator.create(Self);
        errdefer allocator.destroy(window);

        window.* = .{
            .allocator = allocator,
            .panes = .empty,
            .active_pane_idx = 0,
            .name = undefined,
            .name_len = 0,
            .index = index,
            .layout = .single,
            .next_pane_id = 1,
            .rect = rect,
        };

        // Create initial pane
        const pane = try Pane.init(allocator, window.next_pane_id, rect, scrollback);
        window.next_pane_id += 1;
        pane.active = true;

        try window.panes.append(allocator, pane);

        return window;
    }

    pub fn deinit(self: *Self) void {
        for (self.panes.items) |pane| {
            pane.deinit();
        }
        self.panes.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Get the currently active pane
    pub fn getActivePane(self: *Self) *Pane {
        return self.panes.items[self.active_pane_idx];
    }

    /// Split the active pane
    pub fn split(self: *Self, direction: SplitDirection, scrollback: u32) !*Pane {
        const active = self.getActivePane();
        const rect = active.rect;

        // Calculate new rects based on direction
        var active_rect: Rect = undefined;
        var new_rect: Rect = undefined;

        switch (direction) {
            .horizontal => {
                const split_result = rect.splitHorizontal(0.5);
                active_rect = split_result.left;
                new_rect = split_result.right;
            },
            .vertical => {
                const split_result = rect.splitVertical(0.5);
                active_rect = split_result.top;
                new_rect = split_result.bottom;
            },
        }

        // Resize active pane
        try active.resize(active_rect);

        // Create new pane
        const new_pane = try Pane.init(self.allocator, self.next_pane_id, new_rect, scrollback);
        self.next_pane_id += 1;

        try self.panes.append(self.allocator, new_pane);

        // Update layout
        self.layout = switch (direction) {
            .horizontal => .horizontal_split,
            .vertical => .vertical_split,
        };

        return new_pane;
    }

    /// Focus next pane
    pub fn focusNext(self: *Self) void {
        self.panes.items[self.active_pane_idx].active = false;
        self.active_pane_idx = (self.active_pane_idx + 1) % self.panes.items.len;
        self.panes.items[self.active_pane_idx].active = true;
    }

    /// Focus previous pane
    pub fn focusPrev(self: *Self) void {
        self.panes.items[self.active_pane_idx].active = false;
        if (self.active_pane_idx == 0) {
            self.active_pane_idx = self.panes.items.len - 1;
        } else {
            self.active_pane_idx -= 1;
        }
        self.panes.items[self.active_pane_idx].active = true;
    }

    /// Focus pane by ID
    pub fn focusPane(self: *Self, pane_id: PaneId) bool {
        for (self.panes.items, 0..) |pane, i| {
            if (pane.id == pane_id) {
                self.panes.items[self.active_pane_idx].active = false;
                self.active_pane_idx = i;
                pane.active = true;
                return true;
            }
        }
        return false;
    }

    /// Remove a pane
    pub fn removePane(self: *Self, pane_id: PaneId) bool {
        for (self.panes.items, 0..) |pane, i| {
            if (pane.id == pane_id) {
                pane.deinit();
                _ = self.panes.orderedRemove(i);

                // Adjust active pane index
                if (self.panes.items.len > 0) {
                    if (self.active_pane_idx >= self.panes.items.len) {
                        self.active_pane_idx = self.panes.items.len - 1;
                    }
                    self.panes.items[self.active_pane_idx].active = true;
                }

                return true;
            }
        }
        return false;
    }

    /// Resize all panes to fit the new window size, PRESERVING the layout:
    /// every pane-edge coordinate is scaled proportionally from the old window
    /// extent onto the new one. Shared edges map identically (the mapping is a
    /// pure function of the coordinate), so adjacency — including nested
    /// splits the old equal-retile destroyed — survives. Rounding may widen a
    /// border gap by one cell; never overlaps (monotonic map, widths clamped).
    pub fn resize(self: *Self, rect: Rect) !void {
        if (self.panes.items.len == 0) {
            self.rect = rect;
            return;
        }
        if (self.panes.items.len == 1) {
            self.rect = rect;
            try self.panes.items[0].resize(rect);
            return;
        }

        const old = self.rect;
        const mapX = struct {
            fn f(v: u16, o: Rect, n: Rect) u16 {
                if (o.width == 0) return n.x;
                const rel: u32 = v - o.x;
                return n.x + @as(u16, @intCast(@min(rel * n.width / o.width, n.width)));
            }
        }.f;
        const mapY = struct {
            fn f(v: u16, o: Rect, n: Rect) u16 {
                if (o.height == 0) return n.y;
                const rel: u32 = v - o.y;
                return n.y + @as(u16, @intCast(@min(rel * n.height / o.height, n.height)));
            }
        }.f;

        for (self.panes.items) |pane| {
            const r = pane.rect;
            const nx = mapX(r.x, old, rect);
            const ny = mapY(r.y, old, rect);
            // A pane flush against the old right/bottom edge stays flush; an
            // interior edge (borders a gap column/row) maps through the gap.
            const flush_right = r.x + r.width >= old.x + old.width;
            const flush_bottom = r.y + r.height >= old.y + old.height;
            const nw = if (flush_right)
                (rect.x + rect.width) -| nx
            else
                mapX(r.x + r.width, old, rect) -| nx;
            const nh = if (flush_bottom)
                (rect.y + rect.height) -| ny
            else
                mapY(r.y + r.height, old, rect) -| ny;
            try pane.resize(.{
                .x = nx,
                .y = ny,
                .width = @max(nw, 1),
                .height = @max(nh, 1),
            });
        }
        self.rect = rect;
    }

    /// Remove a pane and grow a neighbor over the freed space (plus the border
    /// gap). Neighbor search order: left, right, above, below — a neighbor
    /// must span the removed pane's full cross-axis extent so the result is
    /// still a clean tiling. Falls back to remove-without-reflow (background
    /// shows through the hole) when no such neighbor exists.
    pub fn removePaneReflow(self: *Self, pane_id: PaneId) bool {
        var removed_rect: ?Rect = null;
        for (self.panes.items) |p| {
            if (p.id == pane_id) removed_rect = p.rect;
        }
        const r = removed_rect orelse return false;
        if (!self.removePane(pane_id)) return false;

        for (self.panes.items) |p| {
            const q = p.rect;
            if (q.y == r.y and q.height == r.height and q.x + q.width + 1 == r.x) {
                p.resize(.{ .x = q.x, .y = q.y, .width = q.width + r.width + 1, .height = q.height }) catch {};
                return true;
            }
        }
        for (self.panes.items) |p| {
            const q = p.rect;
            if (q.y == r.y and q.height == r.height and r.x + r.width + 1 == q.x) {
                p.resize(.{ .x = r.x, .y = q.y, .width = q.width + r.width + 1, .height = q.height }) catch {};
                return true;
            }
        }
        for (self.panes.items) |p| {
            const q = p.rect;
            if (q.x == r.x and q.width == r.width and q.y + q.height + 1 == r.y) {
                p.resize(.{ .x = q.x, .y = q.y, .width = q.width, .height = q.height + r.height + 1 }) catch {};
                return true;
            }
        }
        for (self.panes.items) |p| {
            const q = p.rect;
            if (q.x == r.x and q.width == r.width and r.y + r.height + 1 == q.y) {
                p.resize(.{ .x = q.x, .y = r.y, .width = q.width, .height = q.height + r.height + 1 }) catch {};
                return true;
            }
        }
        return true;
    }

    /// Set window name
    pub fn setName(self: *Self, name: []const u8) void {
        const len = @min(name.len, self.name.len);
        @memcpy(self.name[0..len], name[0..len]);
        self.name_len = len;
    }

    /// Get window name
    pub fn getName(self: *const Self) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// A session containing windows
pub const Session = struct {
    allocator: std.mem.Allocator,
    windows: std.ArrayListUnmanaged(*Window),
    active_window_idx: usize,
    last_window_idx: ?usize,
    name: [64]u8,
    name_len: usize,
    rect: Rect, // Total terminal size

    // Configuration
    scrollback_lines: u32,

    /// The shell the session was started with, for the shells of its later
    /// panes (splits, new windows): splitting a session started with an
    /// explicit shell must not quietly switch to $SHELL. Owned. Null when
    /// none was recorded (the first pane ran a program, not a shell).
    shell: ?[]u8 = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, name: []const u8, rect: Rect, scrollback: u32) !*Self {
        const session = try allocator.create(Self);
        errdefer allocator.destroy(session);

        const name_len = @min(name.len, 64);
        var name_buf: [64]u8 = undefined;
        @memcpy(name_buf[0..name_len], name[0..name_len]);

        session.* = .{
            .allocator = allocator,
            .windows = .empty,
            .active_window_idx = 0,
            .last_window_idx = null,
            .name = name_buf,
            .name_len = name_len,
            .rect = rect,
            .scrollback_lines = scrollback,
        };

        // Create initial window
        const window = try Window.init(allocator, 0, rect, scrollback);
        try session.windows.append(allocator, window);

        return session;
    }

    pub fn deinit(self: *Self) void {
        for (self.windows.items) |window| {
            window.deinit();
        }
        self.windows.deinit(self.allocator);
        if (self.shell) |s| self.allocator.free(s);
        self.allocator.destroy(self);
    }

    /// Record the shell later panes are spawned with (copied).
    pub fn setShell(self: *Self, path: []const u8) !void {
        const copy = try self.allocator.dupe(u8, path);
        if (self.shell) |s| self.allocator.free(s);
        self.shell = copy;
    }

    /// Get the currently active window
    pub fn getActiveWindow(self: *Self) *Window {
        return self.windows.items[self.active_window_idx];
    }

    /// Create a new window
    pub fn createWindow(self: *Self) !*Window {
        const index: u8 = @intCast(self.windows.items.len);
        const window = try Window.init(self.allocator, index, self.rect, self.scrollback_lines);
        try self.windows.append(self.allocator, window);
        return window;
    }

    /// Switch to window by index
    pub fn selectWindow(self: *Self, index: usize) bool {
        if (index < self.windows.items.len) {
            self.last_window_idx = self.active_window_idx;
            self.active_window_idx = index;
            return true;
        }
        return false;
    }

    /// Switch to next window
    pub fn nextWindow(self: *Self) void {
        self.last_window_idx = self.active_window_idx;
        self.active_window_idx = (self.active_window_idx + 1) % self.windows.items.len;
    }

    /// Switch to previous window
    pub fn prevWindow(self: *Self) void {
        self.last_window_idx = self.active_window_idx;
        if (self.active_window_idx == 0) {
            self.active_window_idx = self.windows.items.len - 1;
        } else {
            self.active_window_idx -= 1;
        }
    }

    /// Switch to last window
    pub fn lastWindow(self: *Self) void {
        if (self.last_window_idx) |last| {
            const current = self.active_window_idx;
            self.active_window_idx = last;
            self.last_window_idx = current;
        }
    }

    /// Remove window by index
    pub fn removeWindow(self: *Self, index: usize) bool {
        if (index >= self.windows.items.len) return false;
        if (self.windows.items.len <= 1) return false; // Keep at least one window

        const window = self.windows.items[index];
        window.deinit();
        _ = self.windows.orderedRemove(index);

        // Adjust indices
        if (self.active_window_idx >= self.windows.items.len) {
            self.active_window_idx = self.windows.items.len - 1;
        }
        self.last_window_idx = null;

        // Re-index remaining windows
        for (self.windows.items, 0..) |w, i| {
            w.index = @intCast(i);
        }

        return true;
    }

    /// Resize all windows
    pub fn resize(self: *Self, rect: Rect) !void {
        self.rect = rect;
        for (self.windows.items) |window| {
            try window.resize(rect);
        }
    }

    /// Set session name
    pub fn setName(self: *Self, name: []const u8) void {
        const len = @min(name.len, self.name.len);
        @memcpy(self.name[0..len], name[0..len]);
        self.name_len = len;
    }

    /// Get session name
    pub fn getName(self: *const Self) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Session manager - holds all sessions
pub const SessionManager = struct {
    allocator: std.mem.Allocator,
    sessions: std.ArrayListUnmanaged(*Session),
    active_session_idx: usize,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .allocator = allocator,
            .sessions = .empty,
            .active_session_idx = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.sessions.items) |session| {
            session.deinit();
        }
        self.sessions.deinit(self.allocator);
    }

    /// Create a new session
    pub fn createSession(self: *Self, name: []const u8, rect: Rect, scrollback: u32) !*Session {
        const session = try Session.init(self.allocator, name, rect, scrollback);
        try self.sessions.append(self.allocator, session);
        return session;
    }

    /// Get active session
    pub fn getActiveSession(self: *Self) ?*Session {
        if (self.sessions.items.len == 0) return null;
        return self.sessions.items[self.active_session_idx];
    }

    /// Switch to session by name
    pub fn selectSession(self: *Self, name: []const u8) bool {
        for (self.sessions.items, 0..) |session, i| {
            if (std.mem.eql(u8, session.getName(), name)) {
                self.active_session_idx = i;
                return true;
            }
        }
        return false;
    }

    /// Remove session by name
    pub fn removeSession(self: *Self, name: []const u8) bool {
        for (self.sessions.items, 0..) |session, i| {
            if (std.mem.eql(u8, session.getName(), name)) {
                session.deinit();
                _ = self.sessions.orderedRemove(i);

                if (self.sessions.items.len > 0) {
                    if (self.active_session_idx >= self.sessions.items.len) {
                        self.active_session_idx = self.sessions.items.len - 1;
                    }
                }
                return true;
            }
        }
        return false;
    }

    /// Get all sessions
    pub fn getSessions(self: *const Self) []*Session {
        return self.sessions.items;
    }

    /// Get count of sessions
    pub fn count(self: *const Self) usize {
        return self.sessions.items.len;
    }
};

// =============================================================================
// Tests
// =============================================================================

/// Feed application output to an emulator — `processOutput`'s loop, apart
/// from the Pane so it can be tested against the plain state machine.
///
/// In ground state, printable ASCII (0x20..0x7E) never goes through the
/// parser: runs of 16+ are found with SIMD, shorter ones (a short line:
/// `seq`, logs, `ls -1`) with a scalar scan, and each run is one
/// putPrintableRun. Every other byte, and every byte outside ground state,
/// takes the state machine. Equivalent to feeding each byte to the parser:
/// in ground state it maps printable ASCII straight to putChar, which
/// putPrintableRun matches while the charset in GL is ASCII (the test below
/// holds all three together, line drawing included).
pub fn feedOutput(parser: *Parser, term: *Terminal, data: []const u8) void {
    const V = @Vector(16, u8);
    const lo: V = @splat(0x20); // first printable
    const hi: V = @splat(0x7F); // DEL — exclusive upper bound

    var i: usize = 0;
    while (i < data.len) {
        // The bulk path does no charset mapping, so it is taken only while
        // printable ASCII prints as itself (not in line drawing, not with a
        // single shift pending); otherwise every byte goes to putChar.
        if (parser.state == .ground and term.asciiPassThrough()) {
            var end = i;
            // Whole 16-byte chunks of printable ASCII first, then a scalar tail.
            while (end + 16 <= data.len) {
                const chunk: V = data[end..][0..16].*;
                if (@reduce(.And, chunk >= lo) and @reduce(.And, chunk < hi)) {
                    end += 16;
                } else break;
            }
            while (end < data.len and data[end] >= 0x20 and data[end] < 0x7F) end += 1;
            if (end > i) {
                term.putPrintableRun(data[i..end]);
                i = end;
                continue;
            }
        }
        parser_mod.applyAction(term, parser.feed(data[i]));
        i += 1;
    }
}

test "feedOutput's bulk paths leave the emulator exactly as the per-byte parser does" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xfeed_0417);
    const rnd = prng.random();
    // Pieces a real stream is made of, short printable runs above all.
    const pieces = [_][]const u8{
        "1",          "42",                 "hello",             "0123456789abcdef0123", "\n",      "\r\n", "\r",
        "\t",         "\x1b[31m",           "\x1b[0m",           "\x1b[2J",              "\x1b[H",  "\x1b[5;7H",
        "\x1b[K",     "\x1b[3A",            "\x1b]0;title\x07",  "日本",                 "é",       "\x08",
        "\x1b[?7l",   "\x1b[?7h",           "\x1b[2;5r",         "\x1bM",                "\x1b[4h", "\x1b[1@",
        "\x1b(0qqq",  "\x1b(B",             "\x0e",              "\x0f",                 "~",       " ",
        "ab\x7fcd",   "\x1b)0",             "\x1b*0",             "\x1bN",                "\x1b7",  "\x1b8",
        "lqqqqqqqqqqqqqqqqqqqqk",           "\x1b(A#",            "\x1bn",                "\x1b#8",
    };
    for (0..300) |round| {
        var a = try Terminal.init(alloc, 6, 13, 50);
        defer a.deinit();
        var b = try Terminal.init(alloc, 6, 13, 50);
        defer b.deinit();
        var pa = Parser.init();
        var pb = Parser.init();
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(alloc);
        for (0..60) |_| try stream.appendSlice(alloc, pieces[rnd.uintLessThan(usize, pieces.len)]);
        // Delivered in random chunk sizes, as reads from a PTY are.
        var off: usize = 0;
        while (off < stream.items.len) {
            const n = @min(stream.items.len - off, 1 + rnd.uintLessThan(usize, 40));
            feedOutput(&pa, &a, stream.items[off .. off + n]);
            off += n;
        }
        for (stream.items) |byte| parser_mod.applyAction(&b, pb.feed(byte));

        errdefer std.debug.print("round {d}: stream {any}\n", .{ round, stream.items });
        try std.testing.expectEqual(b.cursor.row, a.cursor.row);
        try std.testing.expectEqual(b.cursor.col, a.cursor.col);
        try std.testing.expectEqual(b.pending_wrap, a.pending_wrap);
        try std.testing.expectEqual(b.scrollback.len, a.scrollback.len);
        var r: u16 = 0;
        while (r < a.grid.rows) : (r += 1) {
            try std.testing.expectEqual(b.grid.isRowWrapped(r), a.grid.isRowWrapped(r));
            var c: u16 = 0;
            while (c < a.grid.cols) : (c += 1) {
                const ca = a.grid.getCellConst(r, c);
                const cb = b.grid.getCellConst(r, c);
                try std.testing.expectEqual(cb.char, ca.char);
                try std.testing.expectEqual(cb.width, ca.width);
                try std.testing.expect(std.meta.eql(cb.fg, ca.fg));
                try std.testing.expect(std.meta.eql(cb.attrs, ca.attrs));
            }
        }
    }
}

fn screenRow(term: *Terminal, row: u16, buf: []u8) []const u8 {
    var n: usize = 0;
    var c: u16 = 0;
    while (c < term.grid.cols) : (c += 1) {
        const ch = term.grid.getCellConst(row, c).char;
        if (ch == 0) continue;
        n += std.unicode.utf8Encode(ch, buf[n..]) catch break;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

test "DEC line drawing: designation, SO/SI, single shift, DECSC, bulk runs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        // ESC ( 0 puts line drawing in G0 (GL); ESC ( B takes it back.
        .{ .in = "\x1b(0lqk\x1b(Bx", .want = "┌─┐x" },
        // G1 = line drawing; SO shifts it in, SI back out.
        .{ .in = "\x1b)0a\x0eqx\x0fq", .want = "a─│q" },
        // SS2: ONE character from G2.
        .{ .in = "\x1b*0\x1bNqq", .want = "─q" },
        // DECSC saves the charset state, DECRC restores it: the ASCII q is
        // overwritten at the restored column by a line-drawing one.
        .{ .in = "\x1b(0\x1b7\x1b(Bq\x1b8q", .want = "─" },
        // A run long enough for the SIMD path is still mapped.
        .{ .in = "\x1b(0lqqqqqqqqqqqqqqqqqqqqk", .want = "┌────────────────────┐" },
        // UK: # is the pound sign.
        .{ .in = "\x1b(A#1", .want = "£1" },
        // RIS resets to ASCII.
        .{ .in = "\x1b(0\x1bcq", .want = "q" },
        // An unknown set leaves the designation as it was.
        .{ .in = "\x1b(0\x1b(Kq", .want = "─" },
        // Escapes with intermediates are not their final byte alone:
        // ESC ( 7 designates (nothing), it must not save the cursor.
        .{ .in = "ab\x1b(7c", .want = "abc" },
    };
    for (cases) |cs| {
        var t = try Terminal.init(alloc, 3, 30, 10);
        defer t.deinit();
        var p = Parser.init();
        feedOutput(&p, &t, cs.in);
        var buf: [256]u8 = undefined;
        const got = screenRow(&t, 0, &buf);
        errdefer std.debug.print("input {any}: got '{s}' want '{s}'\n", .{ cs.in, got, cs.want });
        try std.testing.expectEqualStrings(cs.want, got);
    }
}

test "rect split horizontal" {
    const rect = Rect{ .x = 0, .y = 0, .width = 80, .height = 24 };
    const split = rect.splitHorizontal(0.5);

    try std.testing.expectEqual(@as(u16, 0), split.left.x);
    try std.testing.expectEqual(@as(u16, 40), split.left.width);
    try std.testing.expectEqual(@as(u16, 41), split.right.x);
}

test "rect split vertical" {
    const rect = Rect{ .x = 0, .y = 0, .width = 80, .height = 24 };
    const split = rect.splitVertical(0.5);

    try std.testing.expectEqual(@as(u16, 0), split.top.y);
    try std.testing.expectEqual(@as(u16, 12), split.top.height);
    try std.testing.expectEqual(@as(u16, 13), split.bottom.y);
}

test "session manager create session" {
    const allocator = std.testing.allocator;

    var manager = SessionManager.init(allocator);
    defer manager.deinit();

    const rect = Rect{ .x = 0, .y = 0, .width = 80, .height = 24 };
    const session = try manager.createSession("test", rect, 100);

    try std.testing.expectEqualStrings("test", session.getName());
    try std.testing.expectEqual(@as(usize, 1), manager.count());
}

test "window split" {
    const allocator = std.testing.allocator;

    const rect = Rect{ .x = 0, .y = 0, .width = 80, .height = 24 };
    const window = try Window.init(allocator, 0, rect, 100);
    defer window.deinit();

    try std.testing.expectEqual(@as(usize, 1), window.panes.items.len);

    _ = try window.split(.horizontal, 100);

    try std.testing.expectEqual(@as(usize, 2), window.panes.items.len);
}
