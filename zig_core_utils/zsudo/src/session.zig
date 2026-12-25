//! Running the command. It gets a session and a terminal of its own, so that it cannot type
//! into the caller's. Three processes take part:
//!
//!   relay    this program, in the caller's session: it carries bytes between the terminals
//!   leader   its child, root: the head of the new session, which starts, stops and waits for
//!   command  the program itself, as the target user, in a process group of its own
//!
//! As long as only its output goes to the caller's terminal, or it is in a pipeline, the command
//! starts in the background of its terminal. When it wants to read, the kernel stops it, and
//! only then is the caller's typing passed on: the next program in the pipeline may need it.

const std = @import("std");
const os = @import("os.zig");
const terminal = @import("terminal.zig");
const SIG = os.SIG;

pub const Job = struct {
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    uid: u32,
    gid: u32,
    groups: []const u32,
    /// The caller's terminal, if there is one.
    tty: ?os.fd_t,
    signals: os.fd_t,
    /// For reading from the caller's terminal.
    turn: ?*terminal.Turn,
    /// Whether what the command was allowed by is still so; asked just before the start. Null:
    /// for root.
    still_allowed: ?*const fn () bool,
    /// For what happens after the start.
    note: *const fn ([]const u8) void,
};

pub const End = union(enum) { exit: u8, signal: u32, not_started: os.E };

/// Become the target user for good, and make sure of it.
fn become(j: *const Job) os.Failed!void {
    _ = try os.call(.setgroups, .{ j.groups.len, j.groups.ptr });
    _ = try os.call(.setresgid, .{ j.gid, j.gid, j.gid });
    _ = try os.call(.setresuid, .{ j.uid, j.uid, j.uid });
    const u = try os.uids();
    const g = try os.gids();
    os.last = .PERM;
    if (u.real != j.uid or u.effective != j.uid or u.saved != j.uid) return error.Failed;
    if (g.real != j.gid or g.effective != j.gid or g.saved != j.gid) return error.Failed;
    if (try os.call(.getgroups, .{ 0, 0 }) != j.groups.len) return error.Failed;
    if (j.uid == 0) return;
    for ([_]usize{ 0, 1, 2 }) |i| {
        var a = [3]u32{ std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32) };
        a[i] = 0;
        if (os.call(.setresuid, .{ a[0], a[1], a[2] })) |_| {
            os.last = .PERM;
            return error.Failed;
        } else |_| {}
    }
}

/// Longer than this from the last check to the start, and there is no start: a caller can stop
/// this process for as long as it likes, and what was true then need not be true any more.
const patience = 1 * std.time.ns_per_s;

/// Never returns if all goes well. STALE: it is not allowed any more; TIMEDOUT: too late.
fn start(j: *const Job) os.E {
    const checked = os.sinceBoot() catch return os.last;
    if (j.still_allowed) |f| if (!f()) return .STALE;
    become(j) catch return os.last;
    // KEYCTL_JOIN_SESSION_KEYRING: the caller's keys are not the command's.
    if (os.call(.keyctl, .{ 1, 0, 0, 0, 0 })) |_| {} else |_| if (os.last != .NOSYS) return os.last;
    // Nothing of this program's is left open for the command, whatever its flags.
    _ = os.call(.close_range, .{ 3, std.math.maxInt(u32), 4 }) catch return os.last;
    os.unblockSignals() catch return os.last;
    if (j.still_allowed != null and (os.sinceBoot() catch return os.last) - checked > patience) return .TIMEDOUT;
    _ = os.call(.execve, .{ j.path, j.argv, j.envp }) catch {};
    return os.last;
}

/// Without a terminal there is nothing to protect or to carry: the command takes the place of
/// this program.
pub fn replace(j: *const Job) End {
    return .{ .not_started = start(j) };
}

const Message = extern struct {
    kind: enum(u32) { stopped, exited, killed, not_started, signal, foreground, background },
    value: u32 = 0,

    fn send(m: Message, fd: os.fd_t) void {
        _ = os.write(fd, std.mem.asBytes(&m)) catch {};
    }
    const Got = union(enum) { none, end, one: Message };
    fn get(fd: os.fd_t) Got {
        var m: Message = undefined;
        const n = os.read(fd, std.mem.asBytes(&m)) catch n: {
            // The other side ended with a message of ours unread. That is said once, before
            // what it had sent.
            if (os.last == .CONNRESET) break :n os.read(fd, std.mem.asBytes(&m)) catch return .end;
            return if (os.last == .AGAIN) .none else .end;
        };
        return if (n == @sizeOf(Message)) .{ .one = m } else .end;
    }
};

pub fn run(j: *const Job) os.Failed!End {
    const tty = j.tty.?;
    const device = try os.ttyDevice(tty);
    var is_tty: [3]bool = undefined;
    for (&is_tty, 0..) |*x, i| x.* = (os.ttyDevice(@intCast(i)) catch null) == device;
    const pty = try os.openPty();
    _ = try os.call(.fchown, .{ pty.slave, j.uid, @as(u32, std.math.maxInt(u32)) });
    var t = try os.getTermios(tty);
    var r: Relay = .{ .tty = tty, .pty = pty.master, .slave = pty.slave, .signals = j.signals, .peer = undefined, .turn = j.turn.?, .note = j.note };
    r.whole = is_tty[0] and is_tty[1] and terminal.isForeground(tty);
    // The caller's terminal still turns line ends into what it needs, until it is given over.
    if (!r.whole) t.oflag &= ~@as(u32, os.Termios.OPOST);
    try os.setTermios(pty.slave, &t, false);
    if (os.getWinsize(tty)) |w| try os.setWinsize(pty.slave, &w) else |_| {}

    var pair: [2]os.fd_t = undefined;
    // AF_UNIX, SOCK_SEQPACKET, closed on exec, not waiting.
    _ = try os.call(.socketpair, .{ 1, 5 | os.O.CLOEXEC | os.O.NONBLOCK, 0, &pair });
    const leader = try os.fork();
    if (leader == 0) {
        os.close(pair[0]);
        os.close(pty.master);
        os.close(tty);
        os.close(j.signals);
        os.close(j.turn.?.fd);
        lead(j, pair[1], pty.slave, is_tty, r.whole);
    }
    os.close(pair[1]);
    r.peer = pair[0];
    if (r.whole) r.takeOver();
    const end = r.loop();
    var status: i32 = 0;
    _ = os.call(.wait4, .{ leader, &status, 0, 0 }) catch {};
    return end;
}

// ── The leader ──────────────────────────────────────────────────────────────

fn lead(j: *const Job, peer: os.fd_t, slave: os.fd_t, is_tty: [3]bool, whole: bool) noreturn {
    const command = begin(j, slave, is_tty, whole) catch {
        (Message{ .kind = .not_started, .value = @intFromEnum(os.last) }).send(peer);
        os.exit(1);
    };
    const signals = os.signalFd() catch os.exit(1);
    // The other end of a pipe must see it end with the command, not with this process.
    if (os.openAt(os.cwd, "/dev/null", os.O.RDWR, 0)) |n| {
        for (0..3) |i| _ = os.call(.dup3, .{ n, i, 0 }) catch {};
        os.close(n);
    } else |_| for (0..3) |i| os.close(@intCast(i));

    var peer_open = true;
    // Since when the terminal, or the relay, has been gone.
    var alone: ?u64 = null;
    var told = false;
    while (true) {
        var status: i32 = 0;
        // Without waiting, stopped ones too.
        while ((os.call(.wait4, .{ command, &status, 1 | 2, 0 }) catch os.exit(1)) != 0) {
            const s: u32 = @bitCast(status);
            const low = s & 0x7f;
            if (s & 0xff == 0x7f) {
                (Message{ .kind = .stopped, .value = s >> 8 & 0xff }).send(peer);
                continue;
            }
            if (told) j.note("the command that outlived its terminal has ended");
            (if (low == 0) Message{ .kind = .exited, .value = s >> 8 & 0xff } else Message{ .kind = .killed, .value = low }).send(peer);
            os.exit(0);
        }
        if (alone) |from| if (!told and (os.sinceBoot() catch 0) -| from > 5 * std.time.ns_per_s) {
            told = true;
            j.note("the caller's terminal is gone, and the command is still running");
        };
        var p = [_]os.Poll{ .{ .fd = signals, .events = os.IN }, .{ .fd = if (peer_open) peer else -1, .events = os.IN } };
        _ = os.poll(&p, if (alone != null and !told) 1000 else -1) catch os.exit(1);
        while (os.nextSignal(signals)) |s| if (s == SIG.HUP and alone == null) {
            // The kernel tells only the group in the foreground.
            alone = os.sinceBoot() catch 0;
            os.kill(-command, SIG.HUP);
            os.kill(-command, SIG.CONT);
        };
        if (p[1].revents != 0) switch (Message.get(peer)) {
            .none => {},
            .end => {
                peer_open = false;
                alone = alone orelse os.sinceBoot() catch 0;
                os.kill(-command, SIG.HUP);
                os.kill(-command, SIG.CONT);
            },
            .one => |m| switch (m.kind) {
                .signal => {
                    os.kill(-command, m.value);
                    // One that is stopped could not act on it.
                    if (m.value == SIG.HUP or m.value == SIG.TERM) os.kill(-command, SIG.CONT);
                },
                .foreground, .background => {
                    os.setForeground(slave, if (m.kind == .foreground) command else std.os.linux.getpid()) catch {};
                    os.kill(-command, SIG.CONT);
                },
                else => {},
            },
        };
    }
}

fn begin(j: *const Job, slave: os.fd_t, is_tty: [3]bool, whole: bool) os.Failed!i32 {
    _ = try os.call(.setsid, .{});
    // TIOCSCTTY
    _ = try os.ioctl(slave, 0x540e, 0);
    var fail: [2]os.fd_t = undefined;
    _ = try os.call(.pipe2, .{ &fail, os.O.CLOEXEC });
    const me = std.os.linux.getpid();
    const command = try os.fork();
    if (command == 0) {
        const e = child(j, slave, is_tty, whole, me);
        _ = os.write(fail[1], std.mem.asBytes(&@as(u32, @intFromEnum(e)))) catch {};
        os.exit(127);
    }
    os.close(fail[1]);
    defer os.close(fail[0]);
    var e: u32 = 0;
    if (try os.read(fail[0], std.mem.asBytes(&e)) == 0) return command;
    var status: i32 = 0;
    _ = os.call(.wait4, .{ command, &status, 0, 0 }) catch {};
    os.last = @enumFromInt(@as(u16, @truncate(e)));
    return error.Failed;
}

fn child(j: *const Job, slave: os.fd_t, is_tty: [3]bool, whole: bool, leader: i32) os.E {
    _ = os.call(.setpgid, .{ 0, 0 }) catch return os.last;
    os.setForeground(slave, if (whole) std.os.linux.getpid() else leader) catch return os.last;
    for (is_tty, 0..) |x, i| if (x) {
        _ = os.call(.dup3, .{ slave, i, 0 }) catch return os.last;
    };
    return start(j);
}

// ── The relay ───────────────────────────────────────────────────────────────

const Buffer = struct {
    b: [16384]u8 = undefined,
    from: usize = 0,
    to: usize = 0,

    fn empty(x: Buffer) bool {
        return x.from == x.to;
    }
    /// False: the other side is gone.
    fn fill(x: *Buffer, fd: os.fd_t) bool {
        const n = os.read(fd, &x.b) catch return os.last == .AGAIN;
        x.from = 0;
        x.to = n;
        return n > 0;
    }
    fn drain(x: *Buffer, fd: os.fd_t) bool {
        x.from += os.write(fd, x.b[x.from..x.to]) catch return os.last == .AGAIN;
        return true;
    }
};

const Relay = struct {
    tty: os.fd_t,
    pty: os.fd_t,
    slave: os.fd_t,
    signals: os.fd_t,
    peer: os.fd_t,
    turn: *terminal.Turn,
    note: *const fn ([]const u8) void,
    /// The caller's typing is wanted, but another zsudo is reading it.
    waiting: bool = false,
    /// The command has the caller's terminal to itself from the start.
    whole: bool = false,
    /// The caller's typing is passed on, and the terminal's own editing is off.
    typing: bool = false,
    /// The caller's terminal is gone.
    gone: bool = false,
    pty_open: bool = true,
    in: Buffer = .{},
    out: Buffer = .{},

    fn takeOver(r: *Relay) void {
        r.waiting = !(r.turn.take() catch false);
        if (r.waiting) return;
        const t = os.getTermios(r.tty) catch return r.turn.give();
        if (!r.whole) {
            // From here on the new terminal does what the caller's did.
            r.whole = true;
            if (os.getTermios(r.slave)) |x| {
                var s = x;
                s.oflag |= t.oflag & os.Termios.OPOST;
                os.setTermios(r.slave, &s, false) catch {};
            } else |_| {}
        }
        terminal.change(r.tty, &t.raw(), false) catch return r.turn.give();
        r.typing = true;
    }

    fn giveBack(r: *Relay) void {
        r.typing = false;
        r.waiting = false;
        terminal.restore(false);
        r.turn.give();
    }

    /// The terminal is somebody else's now, settings and all.
    fn stopTyping(r: *Relay) void {
        terminal.forget();
        r.typing = false;
        r.waiting = false;
        r.turn.give();
    }

    fn resized(r: *Relay) void {
        const w = os.getWinsize(r.tty) catch return;
        os.setWinsize(r.slave, &w) catch {};
    }

    /// After this program was stopped, or was moved between background and foreground.
    fn resumed(r: *Relay) void {
        r.resized();
        const front = terminal.isForeground(r.tty);
        if (front and r.whole and !r.typing) r.takeOver();
        if (!front) r.stopTyping();
        (Message{ .kind = if (front and r.whole) .foreground else .background }).send(r.peer);
    }

    fn stopped(r: *Relay, sig: u32) void {
        const wants_terminal = sig == SIG.TTIN or sig == SIG.TTOU;
        if (wants_terminal and !r.gone and terminal.isForeground(r.tty)) {
            if (!r.typing) r.takeOver();
            // It stays stopped until it is its turn.
            return if (r.typing) (Message{ .kind = .foreground }).send(r.peer);
        }
        r.finish(200);
        r.giveBack();
        const from = os.sinceBoot() catch 0;
        // The whole job, as the terminal would have done it.
        os.takeSignal(0, if (sig == SIG.STOP or wants_terminal) sig else SIG.TSTP);
        // Where nobody can start a job again it does not stop. Then do not spin.
        if ((os.sinceBoot() catch 0) -| from < 10 * std.time.ns_per_ms) os.sleep(200 * std.time.ns_per_ms);
        r.resumed();
    }

    /// Reading from the caller's terminal failed.
    fn unreadable(r: *Relay) void {
        const there = if (os.getTermios(r.tty)) |_| true else |_| false;
        if (there and !terminal.isForeground(r.tty)) r.stopTyping() else r.hungUp();
    }

    fn hungUp(r: *Relay) void {
        if (r.gone) return;
        r.gone = true;
        r.stopTyping();
        (Message{ .kind = .signal, .value = SIG.HUP }).send(r.peer);
        // Closing both ends of the new terminal hangs that up as well.
        os.close(r.slave);
        os.close(r.pty);
        r.pty_open = false;
    }

    /// Carry over what the command wrote and this program has not, for a limited time.
    fn finish(r: *Relay, ms: u64) void {
        const until = (os.sinceBoot() catch return) + ms * std.time.ns_per_ms;
        while (!r.gone and (os.sinceBoot() catch return) < until) {
            if (!r.out.empty()) {
                if (!r.out.drain(r.tty)) return;
                if (r.out.empty()) continue;
                var p = [_]os.Poll{.{ .fd = r.tty, .events = os.OUT }};
                _ = os.poll(&p, 50) catch return;
                continue;
            }
            const n = os.read(r.pty, &r.out.b) catch {
                // The end, once nobody has the other side open any more.
                if (os.last != .AGAIN) return;
                // What was written a moment ago may still be on its way through the kernel.
                var p = [_]os.Poll{.{ .fd = r.pty, .events = os.IN }};
                if ((os.poll(&p, 100) catch return) == 0) return;
                continue;
            };
            if (n == 0) return;
            r.out.from = 0;
            r.out.to = n;
        }
    }

    fn loop(r: *Relay) End {
        while (true) {
            const reads = r.typing and r.in.empty();
            var p = [_]os.Poll{
                .{ .fd = r.signals, .events = os.IN },
                .{ .fd = r.peer, .events = os.IN },
                .{ .fd = if (r.gone) -1 else r.tty, .events = (if (reads) @as(i16, os.IN) else 0) | (if (r.out.empty()) @as(i16, 0) else os.OUT) },
                .{ .fd = if (r.pty_open) r.pty else -1, .events = (if (r.out.empty()) @as(i16, os.IN) else 0) | (if (r.in.empty()) @as(i16, 0) else os.OUT) },
            };
            _ = os.poll(&p, if (r.waiting) 100 else -1) catch {
                r.hungUp();
                continue;
            };
            if (r.waiting and terminal.isForeground(r.tty)) {
                r.takeOver();
                if (r.typing) (Message{ .kind = .foreground }).send(r.peer);
            }
            while (os.nextSignal(r.signals)) |s| switch (s) {
                SIG.WINCH => r.resized(),
                SIG.CONT => r.resumed(),
                SIG.HUP => r.hungUp(),
                SIG.INT, SIG.QUIT, SIG.TERM, SIG.TSTP, SIG.USR1, SIG.USR2 => (Message{ .kind = .signal, .value = s }).send(r.peer),
                else => {},
            };
            if (p[1].revents != 0) switch (Message.get(r.peer)) {
                .none => {},
                .end => {
                    r.giveBack();
                    r.note("the process that looks after the command has died");
                    return .{ .exit = 1 };
                },
                .one => |m| switch (m.kind) {
                    .stopped => r.stopped(m.value),
                    .exited, .killed, .not_started => {
                        if (!r.gone) os.close(r.slave);
                        r.finish(2000);
                        r.giveBack();
                        return switch (m.kind) {
                            .exited => .{ .exit = @truncate(m.value) },
                            .killed => .{ .signal = m.value },
                            else => .{ .not_started = @enumFromInt(@as(u16, @truncate(m.value))) },
                        };
                    },
                    else => {},
                },
            };
            if (p[2].fd >= 0 and !r.gone) {
                const e = p[2].revents;
                if (e & (os.HUP | os.ERR) != 0) r.hungUp();
                if (!r.gone and e & os.OUT != 0 and !r.out.drain(r.tty)) r.hungUp();
                if (!r.gone and e & os.IN != 0 and reads and r.typing and !r.in.fill(r.tty)) r.unreadable();
            }
            if (p[3].fd >= 0 and r.pty_open) {
                const e = p[3].revents;
                if (e & os.OUT != 0) _ = r.in.drain(r.pty);
                if (e & os.IN != 0 and r.out.empty()) _ = r.out.fill(r.pty);
            }
        }
    }
};
