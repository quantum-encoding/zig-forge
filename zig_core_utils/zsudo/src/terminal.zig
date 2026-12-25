//! The caller's terminal: its settings, changed and put back, and the password prompt.

const std = @import("std");
const os = @import("os.zig");
const secret = @import("secret.zig");
const procs = @import("procs.zig");
const reader = @import("reader.zig");
const SIG = os.SIG;
const T = os.Termios;

/// The settings to put back, while they are changed.
var before: ?struct { fd: os.fd_t, t: T } = null;

pub fn change(fd: os.fd_t, to: *const T, flush: bool) os.Failed!void {
    if (before == null) before = .{ .fd = fd, .t = try os.getTermios(fd) };
    try os.setTermios(fd, to, flush);
}

/// Put the settings back. Safe at any time, also twice.
pub fn restore(flush: bool) void {
    const b = before orelse return;
    before = null;
    os.setTermios(b.fd, &b.t, flush) catch {};
}

/// Leave the settings as they are now, for good.
pub fn forget() void {
    before = null;
}

pub fn isForeground(fd: os.fd_t) bool {
    return (os.foregroundOf(fd) catch return false) == (os.call(.getpgid, .{0}) catch return false);
}

/// Who may read from a terminal: one zsudo of an account at a time. Without this, the relay of
/// one could take part of a password that another is asking for.
pub const Turn = struct {
    fd: os.fd_t,
    at: u64,
    mine: bool = false,

    /// `file` is the account's, so that nobody can keep another account waiting.
    pub fn init(file: os.fd_t, tty: os.fd_t) os.Failed!Turn {
        return .{ .fd = file, .at = 1 << 20 | @as(u64, try os.ttyDevice(tty)) << 24 };
    }
    pub fn take(t: *Turn) os.Failed!bool {
        if (!t.mine) t.mine = try os.holdByte(t.fd, t.at, true);
        return t.mine;
    }
    pub fn give(t: *Turn) void {
        if (t.mine) _ = os.holdByte(t.fd, t.at, false) catch {};
        t.mine = false;
    }
};

pub const Answer = union(enum) {
    given,
    nothing,
    too_long,
    late,
    /// Another program waits for input from the terminal. Nothing was asked.
    shared,
    /// This other user has a program on the terminal. Nothing was asked.
    stranger: u32,
    /// One of these, or the foreground was lost, while the password was typed.
    exposed,
    signal: u32,
};

const longest_password = @import("hash.zig").max_password;
const patience: u64 = 300 * std.time.ns_per_s;

/// How long to wait for another zsudo that reads from the terminal.
const patience_for_turn: u64 = 60 * std.time.ns_per_s;

/// Ask for a password on the terminal, and nowhere else. It goes to `secret`.
///
/// A process of its own asks, in a group of its own that has the terminal's foreground, and one
/// single read gets the line, or ends early: see reader.zig. That is the wall. What is looked at
/// besides, before and again and again until the password is there, is who else is there: nothing
/// is asked while another user has a program on the terminal, or while one waits for input.
pub fn ask(fd: os.fd_t, signals: os.fd_t, turn: *Turn, who: Others, prompt: []const u8) os.Failed!Answer {
    const start = try os.sinceBoot();
    // With a password the turn is kept: the next one may not ask before this one is counted.
    var keep = false;
    defer if (!keep) turn.give();
    var told = false;
    var tries: usize = 0;
    while (true) {
        if (!try turn.take()) {
            if (!told) _ = try os.write(fd, "zsudo: waiting for another zsudo that reads from this terminal\n");
            told = true;
            if (try os.sinceBoot() - start >= patience_for_turn) return .shared;
            var p = [_]os.Poll{.{ .fd = signals, .events = os.IN }};
            _ = try os.poll(&p, 100);
            while (os.nextSignal(signals)) |s| switch (s) {
                SIG.HUP, SIG.INT, SIG.QUIT, SIG.TERM => return .{ .signal = s },
                SIG.TSTP => os.takeSignal(0, s),
                else => {},
            };
            continue;
        }
        if (!isForeground(fd)) {
            // Stop, as any program that reads from the terminal in the background does.
            turn.give();
            tries += 1;
            if (tries > 50) return error.Failed;
            os.takeSignal(0, SIG.TTIN);
            continue;
        }
        switch (try askOnce(fd, signals, who, prompt)) {
            // Only the process that asked got the key press; the rest of the job is to end too.
            .signal => |s| {
                os.kill(0, s);
                return .{ .signal = s };
            },
            .stranger => |uid| return .{ .stranger = uid },
            .given => {
                keep = true;
                return .given;
            },
            inline else => |_, tag| return @unionInit(Answer, @tagName(tag), {}),
        }
    }
}

const Report = extern struct {
    kind: enum(u32) { given, nothing, too_long, late, shared, stranger, exposed, failed, signal },
    value: u32 = 0,
    len: u32 = 0,
    text: [512]u8 = undefined,
};

const Once = union(enum) { given, nothing, too_long, late, shared, stranger: u32, exposed, signal: u32 };

/// Whose programs may be on the terminal.
pub const Others = struct { caller: u32, strangers_ok: bool };

/// Another user who has a program on the terminal, in its session or outside.
pub fn strangerOn(fd: os.fd_t, caller: u32) os.Failed!union(enum) { nobody, stranger: u32, not_all_seen } {
    const s: procs.Session = .{ .tty = fd, .id = @intCast(try os.call(.getsid, .{0})), .caller = caller, .parent = 0 };
    return switch (try s.look(.{ .everywhere = true, .within = first_look })) {
        .stranger => |uid| .{ .stranger = uid },
        .cut => .not_all_seen,
        .clear, .reader => .nobody,
    };
}

fn askOnce(fd: os.fd_t, signals: os.fd_t, who: Others, prompt: []const u8) os.Failed!Once {
    const group: i32 = @intCast(try os.call(.getpgid, .{0}));
    const session: procs.Session = .{ .tty = fd, .id = @intCast(try os.call(.getsid, .{0})), .caller = who.caller, .strangers_ok = who.strangers_ok, .parent = std.os.linux.getpid() };
    // The session's first process is outside what can be seen from here: so may others be.
    if (session.id == 0) return error.Failed;
    before = .{ .fd = fd, .t = try os.getTermios(fd) };
    var pair: [2]os.fd_t = undefined;
    // AF_UNIX, SOCK_SEQPACKET
    _ = try os.call(.socketpair, .{ 1, 5 | os.O.CLOEXEC, 0, &pair });
    const helper = try os.fork();
    if (helper == 0) {
        os.close(pair[0]);
        help(pair[1], group, session, prompt);
    }
    os.close(pair[1]);
    var open = true;
    // The terminal stays as it is: what is still being typed is for `swallow`.
    var hold = false;
    defer {
        if (open) os.close(pair[0]);
        var status: i32 = 0;
        _ = os.call(.wait4, .{ helper, &status, 0, 0 }) catch {};
        // It has done this itself, unless it was ended.
        if ((os.foregroundOf(fd) catch 0) == helper) {
            os.setForeground(fd, group) catch {};
            if (!hold) restore(true);
        } else if (!hold) forget();
        // Those that tried to read were stopped.
        os.kill(-group, SIG.CONT);
    }
    var r: Report = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&r));
    while (true) {
        var p = [_]os.Poll{ .{ .fd = signals, .events = os.IN }, .{ .fd = pair[0], .events = os.IN } };
        _ = try os.poll(&p, -1);
        while (os.nextSignal(signals)) |s| switch (s) {
            // Not from the keyboard: that is the helper's now. It ends when this closes.
            SIG.HUP, SIG.TERM => return .{ .signal = s },
            SIG.INT, SIG.QUIT => {
                hold = true;
                return .exposed;
            },
            else => {},
        };
        if (p[1].revents != 0) break;
    }
    const n = try os.read(pair[0], std.mem.asBytes(&r));
    os.close(pair[0]);
    open = false;
    if (n != @sizeOf(Report)) {
        // It was ended, nobody knows when.
        hold = true;
        return .exposed;
    }
    hold = r.kind == .exposed;
    switch (r.kind) {
        .given => {
            @memcpy(secret.all.password[0..r.len], r.text[0..r.len]);
            secret.all.password_len = r.len;
            return .given;
        },
        .failed => return error.Failed,
        .signal => return .{ .signal = r.value },
        .stranger => return .{ .stranger = r.value },
        inline .nothing, .too_long, .late, .shared, .exposed => |k| return @unionInit(Once, @tagName(k), {}),
    }
}

/// The process that asks. `job`: the group that gets the terminal back.
fn help(peer: os.fd_t, job: i32, session: procs.Session, prompt: []const u8) noreturn {
    const fd = session.tty;
    var r: Report = .{ .kind = .failed };
    @memset(&r.text, 0);
    // After the prompt every end but its three keys is somebody else's doing.
    r.kind = read(peer, session, prompt, &r) catch if (prompted) exposed(fd) else .failed;
    // Whoever has the foreground now, if it is not this process, took it while it was asking.
    const mine = isForeground(fd);
    if (!mine and (r.kind == .given or r.kind == .nothing or (r.kind == .signal and r.value == SIG.INT))) r.kind = .exposed;
    if (mine) {
        if (r.kind != .exposed) restore(true);
        os.setForeground(fd, job) catch {};
    }
    if (r.kind != .given) std.crypto.secureZero(u8, &r.text);
    _ = os.write(peer, std.mem.asBytes(&r)) catch {};
    std.crypto.secureZero(u8, std.mem.asBytes(&r));
    os.exit(0);
}

/// Between two looks at the session while the password is typed.
const look_every: u64 = 200 * std.time.ns_per_ms;
/// Every so many of these are looks at all processes, not only the session's.
const far_look = 5;
/// How long a look may take when nothing is being typed.
const first_look: u64 = 300 * std.time.ns_per_ms;

var prompted = false;

/// Nobody is to read what is still in the terminal's buffer.
fn exposed(fd: os.fd_t) @FieldType(Report, "kind") {
    os.flushInput(fd);
    return .exposed;
}

/// After `ask` said `exposed`: throw away what is still being typed, so that the rest of a password
/// is not shown and does not become a command. Until Enter, or nothing for a second.
pub fn swallow(fd: os.fd_t) void {
    const start = os.sinceBoot() catch return restore(true);
    var quiet = (os.getTermios(fd) catch return forget()).hidden();
    quiet.lflag = 0;
    var b: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &b);
    while (isForeground(fd) and (os.sinceBoot() catch 0) -% start < 10 * std.time.ns_per_s) {
        if (changed(fd, quiet)) os.setTermios(fd, &quiet, false) catch break;
        var p = [_]os.Poll{.{ .fd = fd, .events = os.IN }};
        if ((os.poll(&p, 1000) catch break) == 0) break;
        // The terminal was opened not to wait: another may have been faster.
        const n = os.read(fd, &b) catch {
            if (os.last != .AGAIN) break;
            os.sleep(std.time.ns_per_ms);
            continue;
        };
        if (n == 0 or std.mem.indexOfAny(u8, b[0..n], "\r\n") != null) break;
    }
    if (isForeground(fd)) restore(true) else forget();
}

fn changed(fd: os.fd_t, ours: T) bool {
    return !(os.getTermios(fd) catch return true).readsLike(ours);
}

fn somebody(seen: procs.Session.Seen) bool {
    return seen == .stranger or seen == .reader;
}

fn read(peer: os.fd_t, session: procs.Session, prompt: []const u8, r: *Report) os.Failed!@FieldType(Report, "kind") {
    const fd = session.tty;
    const signals = try os.signalFd();
    _ = try os.call(.setpgid, .{ 0, 0 });
    try os.setForeground(fd, std.os.linux.getpid());
    if (!isForeground(fd)) return error.Failed;
    // Twice, since one that was just about to wait cannot be told from one that is busy.
    for (0..2) |i| {
        if (i > 0) os.sleep(20 * std.time.ns_per_ms);
        switch (try session.look(.{ .waiting = true, .everywhere = true, .within = first_look })) {
            .clear, .cut => {},
            .stranger => |uid| {
                r.value = uid;
                return .stranger;
            },
            .reader => return .shared,
        }
    }

    const ours = (try os.getTermios(fd)).hidden();
    try os.setTermios(fd, &ours, true);
    if (!(try os.getTermios(fd)).readsLike(ours)) return .shared;

    var line = try reader.Reader.init();
    defer line.stop();
    if (!try line.start(fd)) return .shared;
    // One that sends every read away again and again is noticed before anything is typed.
    os.sleep(50 * std.time.ns_per_ms);
    if (line.result() != null or line.lost()) return .shared;
    var watched = session;
    watched.own = line.pid;
    procs.until = line.ended;

    prompted = true;
    _ = try os.write(fd, prompt);
    const deadline = try os.sinceBoot() + patience;
    var next_look: u64 = 0;
    var looks: usize = 0;
    const got: i32 = while (true) {
        const now = try os.sinceBoot();
        if (now >= deadline or line.slept()) return .late;
        if (now >= next_look) {
            looks += 1;
            if (line.lost() or changed(fd, ours) or !isForeground(fd) or somebody(try watched.look(.{ .everywhere = looks % far_look == 0 }))) return exposed(fd);
            next_look = try os.sinceBoot() + look_every;
        }
        var p = [_]os.Poll{ .{ .fd = signals, .events = os.IN }, .{ .fd = line.ended, .events = os.IN }, .{ .fd = peer, .events = 0 } };
        _ = try os.poll(&p, @intCast((next_look -| now) / std.time.ns_per_ms + 1));
        // The process that asked for this has ended, or has had a signal.
        if (p[2].revents != 0) return .failed;
        while (os.nextSignal(signals)) |s| switch (s) {
            SIG.HUP, SIG.TERM => {
                r.value = s;
                return .signal;
            },
            // No key makes one, unless somebody has changed that.
            SIG.INT, SIG.QUIT, SIG.TSTP => return exposed(fd),
            else => {},
        };
        if (p[1].revents != 0) break line.result() orelse return error.Failed;
    };
    procs.until = -1;
    const text = line.text();
    const last = if (got > 0) text[text.len - 1] else 0;
    // Before all else: what came after the read ended would go to whoever reads next.
    if ((last != '\n' and last != T.give_up and last != T.no_more) or changed(fd, ours)) return exposed(fd);
    if (line.slept()) return .late;
    _ = os.write(fd, "\n") catch {};
    if (last == T.give_up) {
        r.value = SIG.INT;
        return .signal;
    }
    // Ctrl-\ and Ctrl-Z do nothing here. Who pressed them did not mean them as part of a password.
    if (last == T.no_more or std.mem.indexOfAny(u8, text, "\x1a\x1c") != null) return .nothing;
    if (!isForeground(fd) or somebody(try watched.look(.{ .waiting = true, .everywhere = true, .within = first_look }))) return exposed(fd);
    const n = text.len - 1;
    if (n > longest_password or n > r.text.len) return .too_long;
    @memcpy(r.text[0..n], text[0..n]);
    r.len = @intCast(n);
    return if (n == 0) .nothing else .given;
}
