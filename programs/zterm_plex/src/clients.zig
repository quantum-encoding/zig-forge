//! The clients of a unix socket, for a loop that has other things to do.
//!
//! `zterm server` and the visible multiplexer each serve their panes and their
//! clients from one loop, so neither may ever wait for a client. A connection
//! is accepted at once and heard when it has something to say (`letIn`,
//! `afterPoll`), its request is handed out when it is complete (`next`), and
//! the answer is sent as it is read (`sendAndClose`). `tend` ends the patience
//! with those that say or read nothing; everything has a limit.

const std = @import("std");
const posix = std.posix;
const c = std.c;
const sys = @import("sys.zig");
const pty = @import("pty.zig");
const fdlimit = @import("fdlimit.zig");

/// Largest request accepted. A brief pasted through `send` is the big case;
/// anything past this is a mistake or an attack, not a message.
pub const MAX_REQUEST: usize = 8 << 20;

fn close(fd: sys.fd_t) void {
    _ = sys.close(fd);
}

/// Connections the kernel queues for a server while its single-threaded
/// loop is busy. A front end opens one `view` stream per visible pane, all at
/// once, and on macOS a connect to a full unix-socket queue fails at once with
/// ECONNREFUSED, which a client reads as "zterm is not running". The kernel
/// takes less if its own limit is lower: kern.ipc.somaxconn is 128 on macOS,
/// net.core.somaxconn 4096 on Linux.
pub const listen_backlog = 1024;

/// How long the loop goes on accepting clients that wait, or serving requests,
/// before it looks after the panes again.
pub const accept_ns: u64 = 5 * std.time.ns_per_ms;

fn paccept(lfd: sys.fd_t) !sys.fd_t {
    // Windows: no process inherits a socket (panes start with bInheritHandles
    // FALSE), so there is no close-on-exec race to guard.
    if (sys.is_windows) return sys.acceptConn(lfd);
    const f = pty.cloexecUnderLock(c.accept, .{ lfd, null, null });
    if (f < 0) return error.AcceptFailed;
    return f;
}
/// A connection that has not said yet what it wants. Accepting one never waits
/// for it: it is read when it has something to read.
pub const Caller = struct {
    conn: sys.fd_t,
    since_ns: u64,
    /// When its last bytes came; meaningless while `in` is empty.
    heard_ns: u64 = 0,
    in: std.ArrayList(u8) = .empty,
    /// The request is complete, or never will be.
    ready: bool = false,

    fn deinit(self: *Caller, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) close(self.conn);
        self.conn = -1;
        self.in.deinit(alloc);
        self.in = .empty;
    }
};

/// How many callers may be waited for. One more takes the place of the oldest
/// that has said nothing, so a caller that speaks always gets in.
pub const MAX_CALLERS: usize = 256;
/// When descriptors are short, a client is let go after this long without a
/// sign of life. Between connecting and speaking a client needs far less.
pub const IDLE_NS: u64 = 100 * std.time.ns_per_ms;
/// How long a caller may say nothing.
pub const SILENCE_NS: u64 = 5 * std.time.ns_per_s;
/// A request need not end in a newline (hand-typed `nc -U` often omits it):
/// after this long without another byte it is taken as it is.
pub const REQUEST_PAUSE_NS: u64 = 500 * std.time.ns_per_ms;
/// How long one request may take to arrive.
pub const REQUEST_NS: u64 = 30 * std.time.ns_per_s;

/// What requests that are still arriving may hold together. One of the largest
/// size always fits.
const MAX_ARRIVING_BYTES: usize = 64 << 20;

/// The answer to a request, sent once it is complete.
pub const Answer = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn put(self: *Answer, bytes: []const u8) void {
        self.bytes.appendSlice(self.alloc, bytes) catch {};
    }

    pub fn json(self: *Answer, value: anytype) void {
        const j = std.json.Stringify.valueAlloc(self.alloc, value, .{}) catch
            return self.put("{\"ok\":false,\"error\":\"out of memory\"}\n");
        defer self.alloc.free(j);
        self.put(j);
        self.put("\n");
    }
};

/// An answer its client has not taken yet. The connection is closed behind it.
pub const Sending = struct {
    conn: sys.fd_t,
    out: std.ArrayList(u8),
    out_off: usize = 0,
    /// When the client last took some of it.
    moved_ns: u64,

    fn deinit(self: *Sending, alloc: std.mem.Allocator) void {
        if (self.conn >= 0) close(self.conn);
        self.conn = -1;
        self.out.deinit(alloc);
        self.out = .empty;
    }
};

/// A client that takes nothing of its answer for this long is dropped.
pub const ANSWER_PATIENCE_NS: u64 = 2 * std.time.ns_per_s;
/// Limits on answers that wait for their clients; the oldest goes first.
pub const MAX_SENDING: usize = 256;
pub const MAX_SENDING_BYTES: usize = 64 << 20;

/// Write what is owed from `off`, as far as the socket takes it. False when
/// the connection is broken.
pub fn flushOut(conn: sys.fd_t, out: *std.ArrayList(u8), off: *usize) bool {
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
pub fn sweep(list: anytype, alloc: std.mem.Allocator) void {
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

/// A request that is complete. Whoever takes it owns both.
pub const Request = struct { conn: sys.fd_t, bytes: std.ArrayList(u8) };

/// What must be done by when: `true` once `since` is `limit` ago, else the time
/// that is left goes into `soonest`.
pub fn overdue(soonest: *u64, now: u64, since: u64, limit: u64) bool {
    const gone = now -| since;
    if (gone >= limit) return true;
    soonest.* = @min(soonest.*, limit - gone);
    return false;
}

pub const Clients = struct {
    alloc: std.mem.Allocator,
    /// In the order they came.
    callers: std.ArrayList(Caller) = .empty,
    sending: std.ArrayList(Sending) = .empty,
    /// Let go to serve a request; what a client keeps open for good never uses
    /// it up.
    reserve: fdlimit.Reserve = .{},
    /// Who says so on stderr when a client cannot be accepted. Null for nobody.
    who: ?[]const u8 = null,
    /// The last accept failed: that has been said.
    accept_failed: bool = false,
    /// How many entries of a poll set `addPolls` made.
    polled: usize = 0,

    pub fn deinit(self: *Clients) void {
        self.reserve.release();
        for (self.callers.items) |*x| x.deinit(self.alloc);
        self.callers.deinit(self.alloc);
        for (self.sending.items) |*x| x.deinit(self.alloc);
        self.sending.deinit(self.alloc);
    }

    // ── the poll loop ────────────────────────────────────────────────────────────────────────────────

    /// Whether there is a descriptor for one more client. If not, listeners
    /// are left alone and looked at again soon.
    pub fn canAccept(self: *Clients) bool {
        return self.reserve.fill() > 0;
    }

    /// Append everyone to a poll set. Nothing may be added to or taken from
    /// the lists before `afterPoll`.
    pub fn addPolls(self: *Clients, set: *std.ArrayList(sys.pollfd)) !void {
        sweep(&self.callers, self.alloc);
        sweep(&self.sending, self.alloc);
        for (self.callers.items) |x| try set.append(self.alloc, .{ .fd = x.conn, .events = if (x.ready) 0 else sys.POLL.IN, .revents = 0 });
        for (self.sending.items) |x| try set.append(self.alloc, .{ .fd = x.conn, .events = sys.POLL.OUT, .revents = 0 });
        self.polled = self.callers.items.len;
    }

    /// Hear the callers that have something to say. `set` begins with the
    /// entries `addPolls` made; `tend` looks after the answers.
    pub fn afterPoll(self: *Clients, set: []const sys.pollfd) void {
        for (self.callers.items[0..self.polled], set[0..self.polled]) |*x, p| {
            if (p.revents != 0 and x.conn >= 0 and !x.ready) self.hear(x);
        }
    }

    /// The oldest request that is complete, taken out of the list.
    pub fn next(self: *Clients) ?Request {
        for (self.callers.items) |*x| {
            if (x.conn < 0 or !x.ready) continue;
            const r: Request = .{ .conn = x.conn, .bytes = x.in };
            x.* = .{ .conn = -1, .since_ns = 0 };
            return r;
        }
        return null;
    }

    /// Flush what clients are owed, and end the patience with those that say
    /// or take nothing. Returns in how many ms the loop must come back.
    pub fn tend(self: *Clients, now: u64) i64 {
        var soonest: u64 = std.time.ns_per_s;
        for (self.callers.items) |*x| {
            if (x.conn < 0) continue;
            if (x.ready) {
                soonest = 0;
                continue;
            }
            // What came while the loop was busy counts.
            if (x.in.items.len == 0) {
                if (now -| x.since_ns >= SILENCE_NS) self.hear(x);
                if (x.conn >= 0 and x.in.items.len == 0 and overdue(&soonest, now, x.since_ns, SILENCE_NS)) x.deinit(self.alloc);
            } else {
                if (now -| x.heard_ns >= REQUEST_PAUSE_NS) self.hear(x);
                if (x.conn >= 0 and !x.ready) {
                    if (overdue(&soonest, now, x.since_ns, REQUEST_NS)) {
                        x.deinit(self.alloc);
                    } else if (overdue(&soonest, now, x.heard_ns, REQUEST_PAUSE_NS)) x.ready = true;
                }
            }
            if (x.ready) soonest = 0;
        }
        for (self.sending.items) |*x| {
            if (x.conn < 0) continue;
            const before = x.out_off;
            if (!flushOut(x.conn, &x.out, &x.out_off) or x.out.items.len == 0) {
                x.deinit(self.alloc);
                continue;
            }
            if (x.out_off != before) x.moved_ns = now;
            if (overdue(&soonest, now, x.moved_ns, ANSWER_PATIENCE_NS)) x.deinit(self.alloc);
        }
        return @intCast((soonest + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }

    /// Accept the clients that wait, for as long as `accept_ns`.
    pub fn letIn(self: *Clients, lfd: sys.fd_t) void {
        const start = sys.monotonicNs();
        while (true) {
            var waiting: usize = 0;
            for (self.callers.items) |x| waiting += @intFromBool(x.conn >= 0);
            if (waiting >= MAX_CALLERS and !self.dropCaller(sys.monotonicNs())) return; // all are about to be served
            const conn = self.acceptClient(lfd) orelse return;
            sys.setNonblock(conn);
            self.callers.append(self.alloc, .{ .conn = conn, .since_ns = sys.monotonicNs() }) catch {
                close(conn);
                return;
            };
            // Most have their request behind them already.
            self.hear(&self.callers.items[self.callers.items.len - 1]);
            if (sys.monotonicNs() -% start >= accept_ns) return;
            var more = [1]sys.pollfd{.{ .fd = lfd, .events = sys.POLL.IN, .revents = 0 }};
            if ((sys.poll(&more, 0) catch 0) == 0 or more[0].revents & sys.POLL.IN == 0) return;
        }
    }

    /// Read all that a caller has sent. Never waits.
    fn hear(self: *Clients, x: *Caller) void {
        while (x.in.items.len < MAX_REQUEST) {
            if (x.in.capacity - x.in.items.len < 4096 and !self.mayGrow(x)) return x.deinit(self.alloc);
            x.in.ensureUnusedCapacity(self.alloc, 4096) catch return x.deinit(self.alloc);
            const room = x.in.unusedCapacitySlice();
            const n = sys.read(x.conn, room[0..@min(room.len, MAX_REQUEST - x.in.items.len)]) catch |err| {
                if (err != error.WouldBlock and !x.ready) x.deinit(self.alloc);
                return;
            };
            if (n == 0) { // the end of the connection ends the request
                if (x.in.items.len == 0) return x.deinit(self.alloc);
                x.ready = true;
                return;
            }
            x.heard_ns = sys.monotonicNs();
            if (std.mem.indexOfScalar(u8, room[0..n], '\n') != null) x.ready = true;
            x.in.items.len += n;
        }
        x.ready = true;
    }

    /// Keep what callers hold together within `MAX_ARRIVING_BYTES` before `x`
    /// takes more: the largest unfinished request goes, one that has gone quiet
    /// before one that still arrives. False if there is none beside `x`.
    fn mayGrow(self: *Clients, x: *const Caller) bool {
        const quiet = sys.monotonicNs() -| IDLE_NS;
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

    /// Send an answer and close behind it. What the client does not take at
    /// once is sent as it takes it. `ans` is used up.
    pub fn sendAndClose(self: *Clients, conn: sys.fd_t, ans: *Answer) void {
        var x: Sending = .{ .conn = conn, .out = ans.bytes, .moved_ns = sys.monotonicNs() };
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

    // ── descriptors ──────────────────────────────────────────────────────────────────────────────────

    /// Accept a connection, with one of the reserve let go: a client is
    /// answered even when panes and viewers have used up every other
    /// descriptor. Without it accept() fails, and macOS drops the client
    /// without a word.
    fn acceptClient(self: *Clients, lfd: sys.fd_t) ?sys.fd_t {
        // With none left the client waits in the kernel's queue.
        while (self.reserve.fill() == 0) if (!self.dropIdle()) return null;
        self.reserve.releaseOne();
        defer while (self.reserve.fill() < fdlimit.Reserve.size) if (!self.dropIdle()) break;
        const conn = paccept(lfd) catch {
            if (self.who != null and !self.accept_failed) std.debug.print("{s}: a client could not be accepted ({s})\n", .{ self.who.?, if (sys.is_windows) "accept failed" else @tagName(posix.errno(-1)) });
            self.accept_failed = true;
            return null;
        };
        self.accept_failed = false;
        return conn;
    }

    /// Whether `n` more descriptors can be had for good, beside one that a
    /// client holds already.
    pub fn makeRoom(self: *Clients, comptime n: usize) bool {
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
    fn dropIdle(self: *Clients) bool {
        const now = sys.monotonicNs();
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
    fn dropCaller(self: *Clients, before: u64) bool {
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

    /// Whether half of the reserve is there for others while a client's
    /// connection stays open for a few seconds.
    pub fn mayWait(self: *Clients) bool {
        while (self.reserve.fill() < fdlimit.Reserve.size / 2) if (!self.dropIdle()) return false;
        return true;
    }
};
