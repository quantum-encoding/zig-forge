//! Control socket for the INTERACTIVE mux — the `wezterm cli` analogue.
//!
//! The visible multiplexer (bare `zterm`) binds a unix socket and answers the same
//! one-line protocol `zterm cli` speaks, so a driver (mac-drive, an agent, a
//! script) can list/send/capture/split the panes of the terminal the user is
//! actually looking at — not a separate headless pool (that's `zterm server`).
//!
//!     zterm cli list                → [{"pane":0,"window":0,"active":true,...}]
//!     zterm cli send 0 ls -la       → types into pane 0 (no implicit Enter)
//!     zterm cli enter 0             → presses Return in pane 0
//!     zterm cli capture 0           → pane 0's grid as plain text
//!     zterm cli split h|v           → split the active pane + spawn a shell
//!     zterm cli new-window          → new window + shell, focused
//!     zterm cli focus <pane>        → focus that pane (switches window too)
//!     zterm cli kill <pane>         → kill the pane (refused for the last one)
//!
//! Pane ids are FLAT INDICES over windows-then-panes at the time of the call —
//! stable between layout changes; re-`list` after split/kill.
//!
//! The mux draws and types from the loop that serves this socket, so it never
//! waits for a client (`Clients`) nor for a program to read what is typed
//! (`tendInput`). A `send` is answered when its pane has the text. Input the
//! terminal takes none of for 0.25 s is DROPPED: a sender is told, keys and
//! pastes typed at the mux go without a word.
//!
//! Socket: $ZTERM_SOCKET, else /tmp/zterm-<uid>.sock (same default as zterm,
//! a path another zterm still answers on is left to it, and this mux then
//! runs without a control socket, as inside a pane of `zterm server`);
//! on Windows %TEMP%\zterm.sock, an AF_UNIX socket in the user's own temp
//! directory.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const session = @import("session.zig");
const pty = @import("pty.zig");
const terminal = @import("terminal.zig");
const sys = @import("sys.zig");
const clients = @import("clients.zig");
const Answer = clients.Answer;

pub const Ctl = struct {
    fd: sys.fd_t,
    path: [:0]u8,
    ident: ?PathIdent = null,
    clients: clients.Clients,
    typing: std.ArrayList(Typing) = .empty,

    /// A `send` whose text its pane has not taken yet. Its sender is told when
    /// it has.
    const Typing = struct {
        conn: sys.fd_t,
        /// The pane's `InputQueue.ident`, and its `taken` once all is in.
        queue: u64,
        end: u64,
        len: usize,
        json: bool,
    };

    pub fn deinit(self: *Ctl, alloc: std.mem.Allocator) void {
        for (self.typing.items) |x| _ = sys.close(x.conn);
        self.typing.deinit(alloc);
        self.clients.deinit();
        if (self.fd >= 0) _ = sys.close(self.fd);
        if (sys.is_windows) {
            _ = sys.deletePath(self.path);
        } else unlinkIfOurs(self.path, self.ident);
        alloc.free(self.path);
    }

    /// Answer the senders whose text is in, or whose pane is gone. With `lost`,
    /// also those whose text that pane does not read.
    fn typed(self: *Ctl, sess: *session.Session, lost: ?*session.Pane) void {
        var kept: usize = 0;
        for (self.typing.items) |x| {
            const p: ?*session.Pane = find: for (sess.windows.items) |w| {
                for (w.panes.items) |p| if (p.input.id == x.queue) break :find p;
            } else null;
            var why_buf: [96]u8 = undefined;
            var why: ?[]const u8 = null;
            if (p == null) {
                why = "no such pane";
            } else if (p.?.input.taken < x.end) {
                if (p != lost) {
                    self.typing.items[kept] = x;
                    kept += 1;
                    continue;
                }
                const left: usize = @intCast(@min(x.end - p.?.input.taken, x.len));
                why = std.fmt.bufPrint(&why_buf, "the pane stopped reading after {d} of {d} bytes", .{ x.len - left, x.len }) catch "the pane stopped reading";
            }
            var ans: Answer = .{ .alloc = self.clients.alloc };
            if (x.json) {
                if (why) |w| ans.json(.{ .ok = false, .@"error" = w }) else ans.json(.{ .ok = true });
            } else if (why) |w| {
                ans.put("err ");
                ans.put(w);
                ans.put("\n");
            } else ans.put("ok\n");
            self.clients.sendAndClose(x.conn, &ans);
        }
        self.typing.items.len = kept;
    }
};

/// What a bound path names, so the socket can be told from a later one there.
pub const PathIdent = struct { dev: u64, ino: u64 };

pub fn pathIdent(path: [*:0]const u8) ?PathIdent {
    // Windows: no identity is taken, so shutdown leaves its socket files in
    // place (`unlinkIfOurs` needs one). The next server replaces a stale file
    // before it binds, and a connect — what baton and clients test — fails on
    // one, so a leftover file is never mistaken for a live door.
    if (sys.is_windows) return null;
    // Zig 0.16 declares no std.c.fstatat for Linux (it routes through
    // statx); Darwin and the BSDs get the right $INODE64 symbol from std.c.
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (c.statx(c.AT.FDCWD, path, c.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &stx) != 0) return null;
        return .{ .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor, .ino = stx.ino };
    }
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    // dev_t is signed on Darwin/BSD: reinterpret, never @intCast — it is an
    // identity key, not a number (same rule as zdedupe/src/pstat.zig).
    return .{ .dev = @bitCast(@as(i64, st.dev)), .ino = @intCast(st.ino) };
}

/// Unlink `path` only while it still names the socket bound as `ident`:
/// another zterm may have bound there since, and removing its path would
/// leave it running and unreachable. The check and the unlink are two steps;
/// the window between them is microseconds.
pub fn unlinkIfOurs(path: [:0]const u8, ident: ?PathIdent) void {
    if (sys.is_windows) return; // see pathIdent
    const mine = ident orelse return;
    const now = pathIdent(path.ptr) orelse return;
    if (now.dev != mine.dev or now.ino != mine.ino) return;
    if (c.unlink(path.ptr) != 0) {
        // Say so: a door left on disk makes the NEXT server's bind fail.
        std.debug.print("zterm: could not remove {s} ({s}); the next server cannot bind it until it is removed\n", .{ path, @tagName(posix.errno(-1)) });
    }
}

/// Is a zterm already answering at `path`? The listener dies with its
/// process, so a connect is the test. One refusal is not yet an answer:
/// macOS also refuses while a busy server's accept queue is full, so a path
/// that exists is asked again for half a second. Linux says EAGAIN for a full
/// queue, which only a live listener has.
pub fn socketIsLive(path: [:0]const u8) bool {
    if (sys.is_windows) {
        const fd = sys.unixConnect(path) catch return false;
        _ = sys.close(fd);
        return true;
    }
    var addr = fillAddr(path) catch return false;
    var tries: u8 = 0;
    while (true) {
        const fd = pty.cloexecUnderLock(c.socket, .{ c.AF.UNIX, c.SOCK.STREAM, @as(c_uint, 0) });
        if (fd < 0) return false;
        defer _ = c.close(fd);
        sys.setNonblock(fd);
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0) return true;
        switch (posix.errno(-1)) {
            .AGAIN, .INPROGRESS => return true,
            .INTR => continue,
            .CONNREFUSED => {},
            else => return false,
        }
        tries += 1;
        if (tries > 5) return false;
        sys.sleepMs(100);
    }
}

pub fn socketPath(alloc: std.mem.Allocator) ![:0]u8 {
    if (sys.getenv("ZTERM_SOCKET")) |s| return alloc.dupeSentinel(u8, s, 0);
    return defaultSocketPath(alloc);
}

/// The control socket's path when $ZTERM_SOCKET does not name one.
pub fn defaultSocketPath(alloc: std.mem.Allocator) ![:0]u8 {
    if (sys.is_windows) {
        const tmp = sys.getenv("TEMP") orelse sys.getenv("TMP") orelse "C:\\Windows\\Temp";
        return std.fmt.allocPrintSentinel(alloc, "{s}\\zterm.sock", .{tmp}, 0);
    }
    return std.fmt.allocPrintSentinel(alloc, "/tmp/zterm-{d}.sock", .{c.getuid()}, 0);
}

/// Build a sockaddr_un for `path`, REFUSING a path that does not fit.
///
/// `sun_path` is 108 bytes on Linux and 104 on macOS, including the NUL. The
/// old version truncated silently, which is worse than failing: bind() lands
/// on a different (often nonexistent-directory) path and reports only
/// BindFailed, and a client whose truncated path happens to exist connects to
/// the WRONG socket — typing into somebody else's mux. A long $ZTERM_SOCKET
/// (a deep scratch or $TMPDIR) is the realistic way to hit this.
pub fn fillAddr(path: []const u8) error{SocketPathTooLong}!c.sockaddr.un {
    var addr: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (path.len == 0 or path.len >= addr.path.len) return error.SocketPathTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// A listening socket at `path`, as `bind` makes one.
fn listenForTest(path: [:0]const u8) !c_int {
    var addr = try fillAddr(path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    try std.testing.expect(fd >= 0);
    errdefer _ = c.close(fd);
    try std.testing.expect(c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0);
    try std.testing.expect(c.listen(fd, 1) == 0);
    return fd;
}

test "a socket is live while its listener is, and stale after" {
    if (sys.is_windows) return error.SkipZigTest;
    const path = "zterm-live-test.sock"; // relative, to stay short
    _ = c.unlink(path);
    defer _ = c.unlink(path);
    try std.testing.expect(!socketIsLive(path));
    const fd = try listenForTest(path);
    try std.testing.expect(socketIsLive(path));
    _ = c.close(fd);
    try std.testing.expect(!socketIsLive(path)); // the file is still there
    try std.testing.expect(pathIdent(path) != null);
}

test "a busy server, its accept queue full, still counts as live" {
    if (sys.is_windows) return error.SkipZigTest;
    const path = "zterm-busy-test.sock";
    _ = c.unlink(path);
    defer _ = c.unlink(path);
    const lfd = try listenForTest(path);
    defer _ = c.close(lfd);
    sys.setNonblock(lfd); // the accepts below never wait
    var addr = try fillAddr(path);
    var held: [64]c_int = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |f| {
        _ = c.close(f);
    };
    while (n < held.len) {
        const f = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        try std.testing.expect(f >= 0);
        held[n] = f;
        n += 1;
        sys.setNonblock(f);
        if (c.connect(f, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) break; // full
    }
    try std.testing.expect(n < held.len);
    const server = try std.Thread.spawn(.{}, struct {
        fn run(l: c_int) void {
            sys.sleepMs(150);
            for (0..2) |_| {
                const f = c.accept(l, null, null);
                if (f >= 0) _ = c.close(f);
            }
        }
    }.run, .{lfd});
    defer server.join();
    try std.testing.expect(socketIsLive(path));
}

test "a zterm removes the path it bound, never one bound there since" {
    if (sys.is_windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "zterm-ours-test.sock";
    _ = c.unlink(path);
    defer _ = c.unlink(path);
    var ours: Ctl = .{ .clients = .{ .alloc = alloc }, .fd = try listenForTest(path), .path = try alloc.dupeSentinel(u8, path, 0), .ident = pathIdent(path) };
    // Kept under another name, so its inode number is not reused.
    const aside = "zterm-ours-test.old";
    _ = c.unlink(aside);
    defer _ = c.unlink(aside);
    try std.testing.expect(c.rename(path, aside) == 0);
    const theirs = try listenForTest(path);
    defer _ = c.close(theirs);
    ours.deinit(alloc);
    try std.testing.expect(socketIsLive(path));

    var last: Ctl = .{ .clients = .{ .alloc = alloc }, .fd = try listenForTest("zterm-ours-test2.sock"), .path = try alloc.dupeSentinel(u8, "zterm-ours-test2.sock", 0), .ident = pathIdent("zterm-ours-test2.sock") };
    last.deinit(alloc);
    try std.testing.expect(pathIdent("zterm-ours-test2.sock") == null);
}

test "fillAddr refuses a path that would be truncated" {
    if (sys.is_windows) return error.SkipZigTest; // sys.unixAddr is the Windows builder
    var ok_buf: [64]u8 = undefined;
    @memset(&ok_buf, 'a');
    ok_buf[0] = '/';
    const a = try fillAddr(&ok_buf);
    try std.testing.expectEqualSlices(u8, &ok_buf, a.path[0..ok_buf.len]);
    try std.testing.expectEqual(@as(u8, 0), a.path[ok_buf.len]);

    const max = @as(c.sockaddr.un, undefined).path.len;
    var long_buf: [256]u8 = undefined;
    @memset(&long_buf, 'b');
    // Exactly one byte short of the array fits (room for the NUL)...
    _ = try fillAddr(long_buf[0 .. max - 1]);
    // ...a path filling the array (no NUL room) and anything longer do not.
    try std.testing.expectError(error.SocketPathTooLong, fillAddr(long_buf[0..max]));
    try std.testing.expectError(error.SocketPathTooLong, fillAddr(long_buf[0 .. max + 40]));
    try std.testing.expectError(error.SocketPathTooLong, fillAddr(""));
}

/// Bind + listen. Errors are the caller's to swallow — a mux without a control
/// socket is degraded, not broken.
pub fn bind(alloc: std.mem.Allocator) !Ctl {
    const path = try socketPath(alloc);
    errdefer alloc.free(path);
    // A pane of `zterm server` inherits the server's $ZTERM_SOCKET: that path
    // is the server's, and its clients', for as long as it answers.
    if (socketIsLive(path)) return error.SocketInUse;
    if (sys.is_windows) return .{ .fd = try sys.unixListen(path), .path = path, .clients = .{ .alloc = alloc } };
    _ = c.unlink(path.ptr);
    // Spawned shells must not inherit the listener (or any accepted conn —
    // see accept()): a child holding a conn open means the CLI never sees EOF
    // and hangs after `split`/`new-window`. Created under the fork lock.
    const fd = pty.cloexecUnderLock(c.socket, .{ c.AF.UNIX, c.SOCK.STREAM, @as(c_uint, 0) });
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = c.close(fd);
    var addr = try fillAddr(path);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) return error.BindFailed;
    // Owner-only: this socket types into the user's shell — default umask
    // leaves it 0755 and any LOCAL user could drive the terminal.
    _ = c.chmod(path.ptr, 0o600);
    if (c.listen(fd, clients.listen_backlog) < 0) return error.ListenFailed;
    return .{ .fd = fd, .path = path, .ident = pathIdent(path.ptr), .clients = .{ .alloc = alloc } };
}

/// Flat pane addressing: windows in order, panes in order within each.
const PaneRef = struct { window: *session.Window, win_idx: usize, pane: *session.Pane, pane_idx: usize };

fn nthPane(sess: *session.Session, n: usize) ?PaneRef {
    var i: usize = 0;
    for (sess.windows.items, 0..) |w, wi| {
        for (w.panes.items, 0..) |p, pi| {
            if (i == n) return .{ .window = w, .win_idx = wi, .pane = p, .pane_idx = pi };
            i += 1;
        }
    }
    return null;
}

/// Hand every pane the input it has room for now, and give up what a program
/// does not read; `control`'s senders are told. Returns in how many ms the loop
/// must come back.
pub fn tendInput(control: ?*Ctl, sess: *session.Session, now: u64) i64 {
    var next: u64 = std.time.ns_per_s;
    for (sess.windows.items) |w| for (w.panes.items) |p| {
        const fd = p.getFd() orelse continue;
        switch (p.input.tend(fd, now)) {
            .empty => {},
            .waiting => |ns| next = @min(next, ns),
            .lost => {
                if (control) |ct| ct.typed(sess, p);
                p.input.drop(p.allocator);
            },
        }
    };
    if (control) |ct| ct.typed(sess, null);
    return @intCast((next + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
}

/// What a request does to the screen: `true` when the layout or the focus
/// changed (the caller clears and redraws everything).
pub fn serve(
    self: *Ctl,
    sess: *session.Session,
    shell: []const u8,
    env: [*:null]const ?[*:0]const u8,
    alloc: std.mem.Allocator,
) bool {
    var redraw = false;
    const start = sys.monotonicNs();
    while (self.clients.next()) |x| {
        var bytes = x.bytes;
        defer bytes.deinit(alloc);
        // Serving may take descriptors: a split needs some.
        self.clients.reserve.release();
        defer _ = self.clients.reserve.fill();
        var ans: Answer = .{ .alloc = alloc };
        var req: Request = .{ .ctl = self, .conn = x.conn, .ans = &ans };
        if (bytes.items.len >= clients.MAX_REQUEST) {
            ans.put("{\"ok\":false,\"error\":\"request larger than 8 MiB\"}\n");
        } else if (handle(&req, std.mem.trimEnd(u8, bytes.items, "\r\n"), sess, shell, env, alloc) catch false) redraw = true;
        if (req.kept) ans.bytes.deinit(alloc) else self.clients.sendAndClose(x.conn, &ans);
        if (sys.monotonicNs() -% start >= clients.accept_ns) break;
    }
    return redraw;
}

/// A request being served, and what is said to it.
const Request = struct {
    ctl: *Ctl,
    conn: sys.fd_t,
    ans: *Answer,
    /// Its answer comes later (`Ctl.typing`).
    kept: bool = false,
};

/// Type `text` into a pane; the sender is told once the pane has it.
fn typeFor(req: *Request, p: *session.Pane, text: []const u8, json: bool, alloc: std.mem.Allocator) void {
    p.terminal.scrollback_offset = 0; // typing snaps to the live bottom
    if (text.len > 0 and !p.typeInput(text)) {
        req.ans.put(if (json) "{\"ok\":false,\"error\":\"send failed\"}\n" else "err send failed\n");
        return;
    }
    if (p.input.owed() > 0 and req.ctl.clients.mayWait()) {
        if (req.ctl.typing.append(alloc, .{ .conn = req.conn, .queue = p.input.ident(), .end = p.input.given, .len = text.len, .json = json })) {
            req.kept = true;
            return;
        } else |_| {}
    }
    req.ans.put(if (json) "{\"ok\":true}\n" else "ok\n");
}

fn handle(
    req: *Request,
    line: []const u8,
    sess: *session.Session,
    shell: []const u8,
    env: [*:null]const ?[*:0]const u8,
    alloc: std.mem.Allocator,
) !bool {
    // Protocol v2: a request starting with '{' is JSON — binary-safe text
    // (newlines in `send`), `split` with a queued `run` command, `capture`
    // with scrollback depth + SGR escapes. The line protocol stays for
    // hand-typed use.
    if (line.len > 0 and line[0] == '{') return handleJson(req, line, sess, shell, env, alloc);

    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const cmd = it.next() orelse return false;

    if (std.mem.eql(u8, cmd, "list")) {
        try doList(req.ans, sess, alloc);
        return false;
    } else if (std.mem.eql(u8, cmd, "send")) {
        const id = std.fmt.parseInt(usize, it.next() orelse "", 10) catch {
            req.ans.put("err usage: send <pane> <text>\n");
            return false;
        };
        const ref = nthPane(sess, id) orelse {
            req.ans.put("err no such pane\n");
            return false;
        };
        typeFor(req, ref.pane, it.rest(), false, alloc);
        return false;
    } else if (std.mem.eql(u8, cmd, "enter")) {
        const id = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return false;
        const ref = nthPane(sess, id) orelse {
            req.ans.put("err no such pane\n");
            return false;
        };
        _ = ref.pane.typeInput("\r");
        req.ans.put("ok\n");
        return false;
    } else if (std.mem.eql(u8, cmd, "capture")) {
        const id = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return false;
        const ref = nthPane(sess, id) orelse {
            req.ans.put("err no such pane\n");
            return false;
        };
        try appendCapture(&req.ans.bytes, ref.pane, alloc, 0, false);
        return false;
    } else if (std.mem.eql(u8, cmd, "split")) {
        const dir = it.next() orelse "h";
        return doSplit(req.ans, sess, shell, env, dir, null);
    } else if (std.mem.eql(u8, cmd, "new-window")) {
        const new_win = sess.createWindow() catch {
            req.ans.put("{\"ok\":false,\"error\":\"create failed\"}\n");
            return false;
        };
        _ = sess.selectWindow(new_win.index);
        new_win.getActivePane().spawn(shell, env) catch {
            req.ans.put("{\"ok\":false,\"error\":\"spawn failed\"}\n");
            return true;
        };
        writePaneOk(req.ans, flatIndexOf(sess, new_win.getActivePane()) orelse 0);
        return true;
    } else if (std.mem.eql(u8, cmd, "focus")) {
        const id = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return false;
        const ref = nthPane(sess, id) orelse {
            req.ans.put("err no such pane\n");
            return false;
        };
        _ = sess.selectWindow(ref.win_idx);
        ref.window.panes.items[ref.window.active_pane_idx].active = false;
        ref.window.active_pane_idx = ref.pane_idx;
        ref.pane.active = true;
        req.ans.put("ok\n");
        return true;
    } else if (std.mem.eql(u8, cmd, "kill")) {
        const id = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return false;
        const ref = nthPane(sess, id) orelse {
            req.ans.put("err no such pane\n");
            return false;
        };
        if (ref.window.panes.items.len <= 1) {
            if (!sess.removeWindow(ref.win_idx)) {
                req.ans.put("err cannot kill the last pane\n");
                return false;
            }
            req.ans.put("ok\n");
            return true;
        }
        _ = ref.window.removePaneReflow(ref.pane.id);
        req.ans.put("ok\n");
        return true;
    }
    req.ans.put("err unknown command\n");
    return false;
}

/// Emit the pane list as JSON (both protocol front-ends). Serialized with
/// std.json.Stringify per the repo JSON-IN-FMT convention — no hand escaping.
const PaneInfo = struct {
    pane: usize,
    window: usize,
    active: bool,
    rows: u16,
    cols: u16,
    pid: i64,
    cwd: []const u8,
};

fn doList(ans: *Answer, sess: *session.Session, alloc: std.mem.Allocator) !void {
    var infos: std.ArrayList(PaneInfo) = .empty;
    defer infos.deinit(alloc);
    var flat: usize = 0;
    for (sess.windows.items, 0..) |w, wi| {
        for (w.panes.items, 0..) |p, pi| {
            const grid = &p.terminal.grid;
            try infos.append(alloc, .{
                .pane = flat,
                .window = wi,
                .active = wi == sess.active_window_idx and pi == w.active_pane_idx,
                .rows = grid.rows,
                .cols = grid.cols,
                .pid = if (p.pty) |pt| (if (pt.child_pid) |cp| @intCast(cp) else 0) else 0,
                .cwd = p.cwd[0..p.cwd_len],
            });
            flat += 1;
        }
    }
    ans.json(infos.items);
}

/// Split the active pane, spawn a shell, optionally queue `run` to be typed
/// when the shell is up (Pane.setBootCommand — spawn-time typing races zsh's
/// TCSAFLUSH tty init). Shared by both protocol front-ends.
fn doSplit(
    ans: *Answer,
    sess: *session.Session,
    shell: []const u8,
    env: [*:null]const ?[*:0]const u8,
    dir: []const u8,
    run: ?[]const u8,
) bool {
    const d: session.SplitDirection = if (dir.len > 0 and (dir[0] == 'v' or dir[0] == 'V'))
        .vertical
    else
        .horizontal;
    const w = sess.getActiveWindow();
    const new_pane = w.split(d, 10_000) catch {
        ans.put("{\"ok\":false,\"error\":\"split failed\"}\n");
        return false;
    };
    new_pane.spawn(shell, env) catch {
        ans.put("{\"ok\":false,\"error\":\"spawn failed\"}\n");
        return true;
    };
    if (run) |r| if (r.len > 0) new_pane.setBootCommand(r);
    writePaneOk(ans, flatIndexOf(sess, new_pane) orelse 0);
    return true;
}

/// `{"ok":true,"pane":N}` — serialized, never hand-formatted (JSON-IN-FMT).
fn writePaneOk(ans: *Answer, pane: usize) void {
    ans.json(.{ .ok = true, .pane = pane });
}

/// JSON front-end: {"cmd":"send","pane":1,"text":"line1\nline2"},
/// {"cmd":"split","dir":"h","run":"claude\n"},
/// {"cmd":"capture","pane":0,"lines":100,"escapes":true}, plus
/// list/enter/focus/kill/new-window mirroring the line protocol.
fn handleJson(
    req: *Request,
    line: []const u8,
    sess: *session.Session,
    shell: []const u8,
    env: [*:null]const ?[*:0]const u8,
    alloc: std.mem.Allocator,
) !bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
        req.ans.put("{\"ok\":false,\"error\":\"bad json\"}\n");
        return false;
    };
    defer parsed.deinit();
    const v = parsed.value;
    if (v != .object) {
        req.ans.put("{\"ok\":false,\"error\":\"expected object\"}\n");
        return false;
    }
    const cmd = jsonStr(v, "cmd") orelse {
        req.ans.put("{\"ok\":false,\"error\":\"missing cmd\"}\n");
        return false;
    };
    const pane_idx: usize = @intCast(@max(jsonInt(v, "pane") orelse 0, 0));

    if (std.mem.eql(u8, cmd, "send")) {
        const ref = nthPane(sess, pane_idx) orelse {
            req.ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
            return false;
        };
        const text = jsonStr(v, "text") orelse "";
        typeFor(req, ref.pane, text, true, alloc);
        return false;
    } else if (std.mem.eql(u8, cmd, "split")) {
        return doSplit(req.ans, sess, shell, env, jsonStr(v, "dir") orelse "h", jsonStr(v, "run"));
    } else if (std.mem.eql(u8, cmd, "capture")) {
        const ref = nthPane(sess, pane_idx) orelse {
            req.ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
            return false;
        };
        const lines: usize = @intCast(@max(jsonInt(v, "lines") orelse 0, 0));
        const escapes = jsonBool(v, "escapes") orelse false;
        try appendCapture(&req.ans.bytes, ref.pane, alloc, lines, escapes);
        return false;
    }
    if (std.mem.eql(u8, cmd, "list")) {
        try doList(req.ans, sess, alloc);
        return false;
    } else if (std.mem.eql(u8, cmd, "enter")) {
        const ref = nthPane(sess, pane_idx) orelse {
            req.ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
            return false;
        };
        _ = ref.pane.typeInput("\r");
        req.ans.put("{\"ok\":true}\n");
        return false;
    } else if (std.mem.eql(u8, cmd, "focus")) {
        const ref = nthPane(sess, pane_idx) orelse {
            req.ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
            return false;
        };
        _ = sess.selectWindow(ref.win_idx);
        ref.window.panes.items[ref.window.active_pane_idx].active = false;
        ref.window.active_pane_idx = ref.pane_idx;
        ref.pane.active = true;
        req.ans.put("{\"ok\":true}\n");
        return true;
    } else if (std.mem.eql(u8, cmd, "kill")) {
        const ref = nthPane(sess, pane_idx) orelse {
            req.ans.put("{\"ok\":false,\"error\":\"no such pane\"}\n");
            return false;
        };
        if (ref.window.panes.items.len <= 1) {
            if (!sess.removeWindow(ref.win_idx)) {
                req.ans.put("{\"ok\":false,\"error\":\"cannot kill the last pane\"}\n");
                return false;
            }
            req.ans.put("{\"ok\":true}\n");
            return true;
        }
        _ = ref.window.removePaneReflow(ref.pane.id);
        req.ans.put("{\"ok\":true}\n");
        return true;
    } else if (std.mem.eql(u8, cmd, "new-window")) {
        const new_win = sess.createWindow() catch {
            req.ans.put("{\"ok\":false,\"error\":\"create failed\"}\n");
            return false;
        };
        _ = sess.selectWindow(new_win.index);
        new_win.getActivePane().spawn(shell, env) catch {
            req.ans.put("{\"ok\":false,\"error\":\"spawn failed\"}\n");
            return true;
        };
        if (jsonStr(v, "run")) |r| if (r.len > 0) new_win.getActivePane().setBootCommand(r);
        req.ans.put("{\"ok\":true}\n");
        return true;
    }
    req.ans.put("{\"ok\":false,\"error\":\"unknown cmd\"}\n");
    return false;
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

fn flatIndexOf(sess: *session.Session, pane: *session.Pane) ?usize {
    var i: usize = 0;
    for (sess.windows.items) |w| {
        for (w.panes.items) |p| {
            if (p == pane) return i;
            i += 1;
        }
    }
    return null;
}

/// Append one row of cells as UTF-8 (trailing blanks trimmed). `escapes`
/// re-emits SGR at every style change so colors/attrs survive the capture
/// (wezterm's `get-text --escapes`). Skips wide-glyph continuation cells
/// (char 0 / width 0) — they'd emit NULs.
pub fn appendRow(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    cells: []const terminal.Cell,
    escapes: bool,
    last_style: *terminal.Cell,
) !void {
    const line_start = out.items.len;
    var trim_to = out.items.len; // end of the last non-blank cell
    for (cells) |cell| {
        if (cell.width == 0 or cell.char == 0) continue;
        if (escapes and !(cell.attrs.eql(last_style.attrs) and
            cell.fg.eql(last_style.fg) and cell.bg.eql(last_style.bg)))
        {
            try appendSgr(out, alloc, &cell);
            last_style.* = cell;
        }
        var ub: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cell.char, &ub) catch continue;
        try out.appendSlice(alloc, ub[0..len]);
        const blank = cell.char == ' ' and cell.attrs.eql(terminal.CellAttrs.default) and
            cell.bg == .default;
        if (!blank) trim_to = out.items.len;
    }
    if (!escapes) {
        // Plain text: cut trailing blanks entirely.
        while (out.items.len > line_start and out.items[out.items.len - 1] == ' ') {
            out.items.len -= 1;
        }
    } else if (trim_to > line_start) {
        out.items.len = trim_to;
    } else {
        out.items.len = line_start;
    }
    try out.append(alloc, '\n');
}

fn appendSgr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cell: *const terminal.Cell) !void {
    var buf: [64]u8 = undefined;
    try out.appendSlice(alloc, "\x1b[0");
    const a = cell.attrs;
    if (a.bold) try out.appendSlice(alloc, ";1");
    if (a.dim) try out.appendSlice(alloc, ";2");
    if (a.italic) try out.appendSlice(alloc, ";3");
    if (a.underline) try out.appendSlice(alloc, ";4");
    if (a.blink) try out.appendSlice(alloc, ";5");
    if (a.inverse) try out.appendSlice(alloc, ";7");
    if (a.strikethrough) try out.appendSlice(alloc, ";9");
    switch (cell.fg) {
        .default => {},
        .indexed => |i| try out.appendSlice(alloc, std.fmt.bufPrint(&buf, ";38;5;{d}", .{i}) catch ""),
        .rgb => |col| try out.appendSlice(alloc, std.fmt.bufPrint(&buf, ";38;2;{d};{d};{d}", .{ col.r, col.g, col.b }) catch ""),
    }
    switch (cell.bg) {
        .default => {},
        .indexed => |i| try out.appendSlice(alloc, std.fmt.bufPrint(&buf, ";48;5;{d}", .{i}) catch ""),
        .rgb => |col| try out.appendSlice(alloc, std.fmt.bufPrint(&buf, ";48;2;{d};{d};{d}", .{ col.r, col.g, col.b }) catch ""),
    }
    try out.append(alloc, 'm');
}

/// The pane's content as text: the last `hist_lines` scrollback rows, then the
/// live grid. `escapes` preserves colors/attrs as SGR.
pub fn appendCapture(out: *std.ArrayList(u8), pane: *session.Pane, alloc: std.mem.Allocator, hist_lines: usize, escapes: bool) !void {
    const term = &pane.terminal;
    const grid = term.getCurrentGrid();

    var last_style = terminal.Cell.default;

    const back = @min(hist_lines, term.scrollback.len);
    var i: usize = term.scrollback.len - back;
    while (i < term.scrollback.len) : (i += 1) {
        try appendRow(out, alloc, term.scrollback.line(i), escapes, &last_style);
    }
    var r: u16 = 0;
    while (r < grid.rows) : (r += 1) {
        try appendRow(out, alloc, grid.rowSlice(r), escapes, &last_style);
    }
    if (escapes) try out.appendSlice(alloc, "\x1b[0m");
}
