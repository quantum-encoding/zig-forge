//! zssh: a terminal session on another machine, or one command there.

const std = @import("std");
const ssh = @import("zig_ssh");
const login = @import("login.zig");
const Io = std.Io;
const system = ssh.system;
const say = login.say;
const fail = login.fail;
const shown = ssh.text.shown;

const usage =
    \\zssh [options] [user@]host [command...]
    \\
++ "\n" ++ login.Options.help ++
    \\  -t                 a terminal there even for a command
    \\  -T                 no terminal
    \\  -s                 the command names a subsystem
    \\  --alive SECONDS    ask for a sign of life after so much silence; three misses end it
    \\
    \\In a terminal session, after Enter: ~. ends it, ~~ types a ~.
    \\
;

/// Lost connections and everything that is not the command's own status.
const own_failure = 255;

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    const io = if (login.one_thread) alone.io() else init.io;
    return run(init, io) catch |e| {
        if (e != error.Told) say("zssh: {t}", .{e});
        return own_failure;
    };
}

const Session = struct {
    pty: ?bool = null,
    subsystem: bool = false,
    alive: u32 = 0,
    command: []const u8 = "",
};

fn run(init: std.process.Init, io: Io) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var options: login.Options = .{};
    var session: Session = .{};
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        if (try options.take(arena, args, &i)) continue;
        const eql = std.mem.eql;
        if (eql(u8, args[i], "-t")) {
            session.pty = true;
        } else if (eql(u8, args[i], "-T")) {
            session.pty = false;
        } else if (eql(u8, args[i], "-s")) {
            session.subsystem = true;
        } else if (eql(u8, args[i], "--alive") and i + 1 < args.len) {
            i += 1;
            session.alive = std.fmt.parseInt(u32, args[i], 10) catch return fail("not a number of seconds: {s}", .{args[i]});
        } else if (eql(u8, args[i], "-h") or eql(u8, args[i], "--help")) {
            try system.writeAll(1, usage);
            return 0;
        } else return fail("unknown option {s}\n\n{s}", .{ args[i], usage });
        i += 1;
    }
    if (i == args.len) return fail("{s}", .{usage});
    try options.setDestination(args[i]);
    session.command = try std.mem.join(arena, " ", args[i + 1 ..]);
    if (session.subsystem and session.command.len == 0) return fail("which subsystem?", .{});

    var ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &ignore, null);
    const c = try login.Connection.open(init, io, &options);
    defer c.close();
    return talk(c, &session, init.environ_map.get("TERM") orelse "dumb");
}

var resized: std.atomic.Value(bool) = .init(false);

fn onResize(_: std.posix.SIG) callconv(.c) void {
    resized.store(true, .monotonic);
}

const Tilde = enum { line_start, tilde, elsewhere };

fn talk(c: *login.Connection, session: *const Session, term: []const u8) !u8 {
    const t = &c.client.t;
    const ch = &c.client.channels;
    const id = ch.openSession(t) catch |e| return fail("cannot open a session: {t}", .{e});
    while (true) switch (try c.wait()) {
        .channel => |e| switch (e) {
            .opened => break,
            .open_failed => |f| return fail("the server opens no session: {f}", .{shown(f.text)}),
            else => {},
        },
        .disconnect => |d| return fail("the server ended the connection: {f}", .{shown(d.text)}),
        else => {},
    };

    const want_pty = session.pty orelse (session.command.len == 0 and system.isTerminal(0));
    var before: ?std.posix.termios = null;
    if (want_pty) {
        const mode: ?std.posix.termios = std.posix.tcgetattr(0) catch null;
        const size = system.terminalSize(0) orelse std.mem.zeroInit(std.posix.winsize, .{ .col = 80, .row = 24 });
        var modes: [128]u8 = undefined;
        try ch.send(t, id, .{ .pty = .{ .term = term, .columns = size.col, .rows = size.row, .width = size.xpixel, .height = size.ypixel, .modes = if (mode) |m| encodeModes(&modes, m) else "\x00" } });
        before = mode;
    }
    try ch.send(t, id, if (session.subsystem) .{ .subsystem = session.command } else if (session.command.len != 0) .{ .exec = session.command } else .shell);

    // Raw mode only once the server has a terminal of its own to do the work.
    var raw = false;
    defer if (raw) std.posix.tcsetattr(0, .FLUSH, before.?) catch {};
    if (want_pty) {
        var act: std.posix.Sigaction = .{ .handler = .{ .handler = onResize }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.WINCH, &act, null);
    }

    var typed: [32 << 10]u8 = undefined;
    var input: [typed.len + 1]u8 = undefined;
    var from: usize = 0;
    var to: usize = 0;
    var input_ended = false;
    var eof_sent = false;
    var tilde: Tilde = .line_start;
    var status: ?u8 = null;
    var rekeyed = system.milliseconds();
    var heard = rekeyed;
    var closed = false;
    while (!closed) {
        while (c.client.next() catch |e| return c.broken(e)) |event| {
            heard = system.milliseconds();
            switch (event) {
                .channel => |e| switch (e) {
                    .data => |d| {
                        system.writeAll(1, d.bytes) catch return fail("cannot write the output", .{});
                        try ch.consumed(t, id, d.bytes.len);
                    },
                    .extended_data => |d| {
                        if (d.kind == ssh.channels.stderr) system.writeAll(2, d.bytes) catch return own_failure;
                        try ch.consumed(t, id, d.bytes.len);
                    },
                    .reply => |r| switch (r.asked) {
                        .pty => if (!r.ok) say("the server gives no terminal", .{}) else if (before) |mode| {
                            try std.posix.tcsetattr(0, .FLUSH, rawMode(mode));
                            raw = true;
                        },
                        .env => {},
                        .shell, .exec, .subsystem => if (!r.ok) return fail("the server does not start it", .{}),
                    },
                    .request => |r| {
                        switch (r.request) {
                            .exit_status => |n| status = if (n > 255) own_failure else @intCast(n),
                            .exit_signal => |s| {
                                say("ended by signal {f}", .{shown(s.name)});
                                status = own_failure;
                            },
                            else => {},
                        }
                        try ch.reply(t, id, true);
                    },
                    .closed => closed = true,
                    else => {},
                },
                .disconnect => |d| return fail("the server ended the connection: {f}", .{shown(d.text)}),
                else => {},
            }
            if (closed) break;
        }
        if (closed) break;

        if (from != to) {
            from += ch.write(t, id, input[from..to]) catch |e| switch (e) {
                // The command is over, and takes no more.
                error.NoChannel => to - from,
                else => return e,
            };
        }
        if (input_ended and from == to and !eof_sent) {
            try ch.sendEof(t, id);
            eof_sent = true;
        }
        if (resized.swap(false, .monotonic)) if (system.terminalSize(0)) |s|
            try ch.send(t, id, .{ .window_change = .{ .columns = s.col, .rows = s.row, .width = s.xpixel, .height = s.ypixel } });

        var p: system.Poll = .{};
        const sock = p.add(c.fd(), true, t.pendingOutput().len != 0);
        const stdin = if (!input_ended and from == to) p.add(0, true, false) else null;
        // A signal that comes just before the wait is seen after it.
        try p.wait(1000);
        try c.move(&p, sock);
        if (stdin) |s| if (p.readable(s)) {
            from = 0;
            to = system.read(0, &typed) catch 0;
            if (to == 0) input_ended = true;
            if (raw) {
                to = escapes(&input, typed[0..to], &tilde) orelse return fail("\r\nended here", .{});
            } else @memcpy(input[0..to], typed[0..to]);
        };

        const now = system.milliseconds();
        if (now - rekeyed > 60 * 60 * 1000) {
            t.rekey() catch |e| return c.broken(e);
            rekeyed = now;
        }
        if (session.alive != 0 and now - heard > @as(u64, session.alive) * 1000) {
            heard = now;
            if (!try ch.keepalive(t)) return fail("the server does not answer any more", .{});
        }
    }
    return status orelse own_failure;
}

/// Takes "~~" for "~" at the start of a line; null for "~.". `out` has room for one byte more
/// than `in`: a "~" may have been held back.
fn escapes(out: []u8, in: []const u8, state: *Tilde) ?usize {
    var n: usize = 0;
    for (in) |c| {
        if (state.* == .line_start and c == '~') {
            state.* = .tilde;
            continue;
        }
        if (state.* == .tilde) {
            if (c == '.') return null;
            if (c != '~') {
                out[n] = '~';
                n += 1;
            }
        }
        out[n] = c;
        n += 1;
        state.* = if (c == '\r' or c == '\n') .line_start else .elsewhere;
    }
    return n;
}

test escapes {
    for ([_][3][]const u8{
        .{ "ls\r", "~~x\r", "ls\r~x\r" },
        .{ "a~.", "~.", "a~.~." },
        .{ "\r~", "x", "\r~x" },
        .{ "~", "~", "~" },
    }) |c| {
        var out: [20]u8 = undefined;
        var state: Tilde = .line_start;
        var n = escapes(&out, c[0], &state).?;
        n += escapes(out[n..], c[1], &state).?;
        try std.testing.expectEqualStrings(c[2], out[0..n]);
    }
    var out: [20]u8 = undefined;
    var state: Tilde = .line_start;
    try std.testing.expectEqual(null, escapes(&out, "ls\r~.", &state));
}

fn rawMode(mode: std.posix.termios) std.posix.termios {
    var m = mode;
    m.iflag.IGNPAR = true;
    m.iflag.ISTRIP = false;
    m.iflag.INLCR = false;
    m.iflag.IGNCR = false;
    m.iflag.ICRNL = false;
    m.iflag.IXON = false;
    m.iflag.IXANY = false;
    m.iflag.IXOFF = false;
    m.lflag.ISIG = false;
    m.lflag.ICANON = false;
    m.lflag.ECHO = false;
    m.lflag.ECHOE = false;
    m.lflag.ECHOK = false;
    m.lflag.ECHONL = false;
    m.lflag.IEXTEN = false;
    m.oflag.OPOST = false;
    m.cc[@backingInt(std.posix.V.MIN)] = 1;
    m.cc[@backingInt(std.posix.V.TIME)] = 0;
    return m;
}

/// RFC 4254 section 8.
fn encodeModes(buf: *[128]u8, m: std.posix.termios) []const u8 {
    const V = std.posix.V;
    const list = [_]struct { u8, u32 }{
        .{ 1, m.cc[@backingInt(V.INTR)] },
        .{ 2, m.cc[@backingInt(V.QUIT)] },
        .{ 3, m.cc[@backingInt(V.ERASE)] },
        .{ 4, m.cc[@backingInt(V.KILL)] },
        .{ 5, m.cc[@backingInt(V.EOF)] },
        .{ 8, m.cc[@backingInt(V.START)] },
        .{ 9, m.cc[@backingInt(V.STOP)] },
        .{ 10, m.cc[@backingInt(V.SUSP)] },
        .{ 36, @intFromBool(m.iflag.ICRNL) },
        .{ 38, @intFromBool(m.iflag.IXON) },
        .{ 42, @intFromBool(m.iflag.IUTF8) },
        .{ 50, @intFromBool(m.lflag.ISIG) },
        .{ 51, @intFromBool(m.lflag.ICANON) },
        .{ 53, @intFromBool(m.lflag.ECHO) },
        .{ 54, @intFromBool(m.lflag.ECHOE) },
        .{ 55, @intFromBool(m.lflag.ECHOK) },
        .{ 59, @intFromBool(m.lflag.IEXTEN) },
        .{ 70, @intFromBool(m.oflag.OPOST) },
        .{ 72, @intFromBool(m.oflag.ONLCR) },
    };
    for (list, 0..) |entry, i| {
        buf[i * 5] = entry[0];
        std.mem.writeInt(u32, buf[i * 5 + 1 ..][0..4], entry[1], .big);
    }
    buf[list.len * 5] = 0;
    return buf[0 .. list.len * 5 + 1];
}
