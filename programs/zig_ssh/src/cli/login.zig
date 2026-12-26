//! What zssh, zscp and zsftp share: the options that say where to and as whom, checking the
//! host key, and logging in.

const std = @import("std");
const builtin = @import("builtin");
const ssh = @import("zig_ssh");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const system = ssh.system;
const shown = ssh.text.shown;
const shownLines = ssh.text.shownLines;

/// Without a libc, which is how it is built for Zigix, everything happens on one thread.
pub const one_thread = builtin.os.tag == .linux and builtin.abi == .none;

/// Already said on stderr.
pub const Told = error{Told};

pub fn say(comptime format: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w: FdWriter = .init(2, &buf);
    w.writer.print(format ++ "\n", args) catch return;
    w.writer.flush() catch return;
}

pub fn fail(comptime format: []const u8, args: anytype) Told {
    say(format, args);
    return error.Told;
}

pub const FdWriter = struct {
    fd: system.fd_t,
    writer: Io.Writer,

    pub fn init(fd: system.fd_t, buf: []u8) FdWriter {
        return .{ .fd = fd, .writer = .{ .buffer = buf, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const f: *FdWriter = @alignCast(@fieldParentPtr("writer", w));
        system.writeAll(f.fd, w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            system.writeAll(f.fd, d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| system.writeAll(f.fd, last) catch return error.WriteFailed;
        return n + last.len * splat;
    }
};

pub const Options = struct {
    host: []const u8 = "",
    port: u16 = 22,
    user: ?[]const u8 = null,
    identities: std.ArrayList([]const u8) = .empty,
    known_hosts: ?[]const u8 = null,
    use_agent: bool = true,
    batch: bool = false,
    accept_new: bool = false,
    verbose: bool = false,

    pub const help =
        \\  -p PORT            port of the server (22)
        \\  -l USER            user to log in as
        \\  -i FILE            private key file; may be given more than once
        \\  --known-hosts FILE known host keys (~/.ssh/known_hosts)
        \\  --accept-new       add the key of an unknown host without asking
        \\  --no-agent         do not use the agent of SSH_AUTH_SOCK
        \\  --batch            never ask for anything
        \\  -v                 say what is done
        \\
    ;

    /// Takes `args[i.*]` and its value, if it is one of these options.
    pub fn take(o: *Options, arena: Allocator, args: []const [:0]const u8, i: *usize) (Told || Allocator.Error)!bool {
        const arg = args[i.*];
        const eql = std.mem.eql;
        if (eql(u8, arg, "--accept-new")) {
            o.accept_new = true;
        } else if (eql(u8, arg, "--no-agent")) {
            o.use_agent = false;
        } else if (eql(u8, arg, "--batch")) {
            o.batch = true;
        } else if (eql(u8, arg, "-v")) {
            o.verbose = true;
        } else if (eql(u8, arg, "-p") or eql(u8, arg, "-l") or eql(u8, arg, "-i") or eql(u8, arg, "--known-hosts")) {
            i.* += 1;
            if (i.* == args.len) return fail("{s} needs a value", .{arg});
            const value = args[i.*];
            if (eql(u8, arg, "-p")) {
                o.port = std.fmt.parseInt(u16, value, 10) catch 0;
                if (o.port == 0) return fail("not a port: {s}", .{value});
            } else if (eql(u8, arg, "-l")) {
                o.user = value;
            } else if (eql(u8, arg, "-i")) {
                try o.identities.append(arena, value);
            } else o.known_hosts = value;
        } else return false;
        i.* += 1;
        return true;
    }

    /// `[user@]host`; an IPv6 address may stand in brackets.
    pub fn setDestination(o: *Options, text: []const u8) Told!void {
        var host = text;
        if (std.mem.lastIndexOfScalar(u8, text, '@')) |at| {
            o.user = text[0..at];
            host = text[at + 1 ..];
        }
        if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
        if (host.len == 0 or host[0] == '-') return fail("not a host: {s}", .{text});
        if (o.user) |u| if (u.len == 0) return fail("not a user: {s}", .{text});
        o.host = host;
    }
};

pub const Connection = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    options: *const Options,
    home: ?[]const u8,
    agent_path: ?[]const u8,
    client: ssh.Client,
    stream: Io.net.Stream,

    /// Connected and logged in.
    pub fn open(init: std.process.Init, io: Io, options: *const Options) !*Connection {
        const c = try init.arena.allocator().create(Connection);
        const env = init.environ_map;
        const user = options.user orelse env.get("USER") orelse env.get("LOGNAME") orelse
            return fail("which user? Say so with -l", .{});
        c.* = .{
            .gpa = init.gpa,
            .arena = init.arena.allocator(),
            .io = io,
            .options = options,
            .home = env.get("HOME"),
            .agent_path = if (options.use_agent) env.get("SSH_AUTH_SOCK") else null,
            .client = undefined,
            .stream = undefined,
        };
        c.client = ssh.Client.init(c.gpa, .{ .entropy = system.entropy }, user) catch |e| switch (e) {
            error.MessageTooLong => return fail("the user name is too long", .{}),
            else => return e,
        };
        errdefer c.client.deinit();
        c.stream = c.connect() catch |e| return fail("cannot connect to {s} port {d}: {t}", .{ options.host, options.port, e });
        errdefer c.stream.close(io);
        try c.login();
        return c;
    }

    pub fn close(c: *Connection) void {
        c.client.t.disconnect(.by_application, "");
        // Whether it still arrives does not matter.
        _ = system.sendNow(c.fd(), c.client.t.pendingOutput()) catch 0;
        c.client.deinit();
        c.stream.close(c.io);
    }

    pub fn fd(c: *const Connection) system.fd_t {
        return c.stream.socket.handle;
    }

    fn connect(c: *Connection) !Io.net.Stream {
        const o = c.options;
        if (Io.net.IpAddress.resolve(c.io, o.host, o.port)) |address| {
            return address.connect(c.io, .{ .mode = .stream });
        } else |_| {}
        const name: Io.net.HostName = try .init(o.host);
        return name.connect(c.io, o.port, .{ .mode = .stream });
    }

    fn note(c: *const Connection, comptime format: []const u8, args: anytype) void {
        if (c.options.verbose) say(format, args);
    }

    /// Sends and receives until there is an event.
    pub fn wait(c: *Connection) !ssh.client.Event {
        while (true) {
            if (c.client.next() catch |e| return c.broken(e)) |event| return event;
            var p: system.Poll = .{};
            _ = p.add(c.fd(), true, c.client.t.pendingOutput().len != 0);
            try p.wait(-1);
            try c.move(&p, 0);
        }
    }

    /// Reads and writes the socket as far as `poll` found it ready.
    pub fn move(c: *Connection, p: *const system.Poll, i: usize) !void {
        const t = &c.client.t;
        if (p.writable(i) and t.pendingOutput().len != 0) {
            const n = system.sendNow(c.fd(), t.pendingOutput()) catch |e| switch (e) {
                error.WouldBlock => 0,
                // What the server said last may still be there to read.
                error.IoFailed => if (p.readable(i)) 0 else return fail("the connection is lost", .{}),
            };
            t.sent(n);
        }
        if (p.readable(i)) {
            const room = t.recvBuffer();
            const n = system.read(c.fd(), room) catch |e| switch (e) {
                error.WouldBlock => return,
                error.IoFailed => return fail("the connection is lost", .{}),
            };
            if (n == 0) return fail("the server closed the connection", .{});
            t.received(n);
        }
    }

    /// Says what went wrong, and tells the server.
    pub fn broken(c: *Connection, e: ssh.transport.Error) Told {
        _ = system.sendNow(c.fd(), c.client.t.pendingOutput()) catch 0;
        return switch (e) {
            error.NotSsh => fail("this is not an SSH 2 server", .{}),
            error.NoCommonAlgorithm => fail("the server ({f}) has none of the algorithms zssh has: Ed25519 host keys, curve25519 or ML-KEM key exchange, AES-256-GCM or ChaCha20-Poly1305", .{shown(c.client.t.peerVersion())}),
            error.StrictKexRequired => fail("the server ({f}) is too old: it chose ChaCha20-Poly1305 and has no strict key exchange", .{shown(c.client.t.peerVersion())}),
            error.BadSignature => fail("the server does not have the private key of the host key it shows", .{}),
            error.HostKeyChanged => fail("the server came with another host key in the middle of the connection", .{}),
            else => fail("the connection is broken: {t}", .{e}),
        };
    }

    // ---- the host key ----

    fn checkHostKey(c: *Connection, key: ssh.keys.PublicKey) !void {
        const o = c.options;
        const path = o.known_hosts orelse try std.fs.path.join(c.arena, &.{ c.home orelse return fail("HOME is not set: where are the known hosts? Say so with --known-hosts", .{}), ".ssh/known_hosts" });
        const text = Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(16 << 20)) catch |e| switch (e) {
            error.FileNotFound => try c.gpa.dupe(u8, ""),
            else => return fail("cannot read {s}: {t}", .{ path, e }),
        };
        defer c.gpa.free(text);
        var name_buf: [ssh.known_hosts.max_name]u8 = undefined;
        const name = ssh.known_hosts.fileName(&name_buf, o.host, o.port) catch return fail("the host's name is too long", .{});
        switch (ssh.known_hosts.check(text, name, key)) {
            .known => c.note("host key {s} is known", .{key.fingerprint()}),
            .revoked => |r| return fail("STOP: the host key of {s} is revoked by line {d} of {s}. The key: {s}", .{ name, r.line, path, key.fingerprint() }),
            .changed => |old| return fail(
                \\STOP: the host key of {s} has changed.
                \\
                \\Someone may be between you and the server, or the server was set up anew.
                \\  now:   {s}
                \\  known: {s}  ({s} line {d})
                \\
                \\Not connected. Ask the server's administrator for the fingerprint of the key it
                \\should have. Only if it is the one above, delete line {d} and connect again.
            , .{ name, key.fingerprint(), old.key.fingerprint(), path, old.line, old.line }),
            .unknown => |u| {
                // Someone in between could offer the one kind that is not known: a person has to look.
                if (u.other_kinds) say("CAREFUL: {s} is known by other kinds of keys, which are not supported here, and not by an Ed25519 key.", .{name});
                if (!o.accept_new or u.other_kinds) {
                    if (o.batch) return fail("the host key of {s} is not known: {s}", .{ name, key.fingerprint() });
                    say("The host key of {s} is not known. Its fingerprint is\n  {s}", .{ name, key.fingerprint() });
                    if (!try c.yes("Is that right? Type yes to connect and remember it: ")) return fail("not connected", .{});
                }
                c.remember(path, text, name, key) catch |e| say("cannot add the host key to {s}: {t}", .{ path, e });
            },
        }
    }

    fn remember(c: *Connection, path: []const u8, old: []const u8, name: []const u8, key: ssh.keys.PublicKey) !void {
        var buf: [ssh.known_hosts.max_line]u8 = undefined;
        const line = try ssh.known_hosts.newLine(&buf, name, key, null);
        if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDir(c.io, dir, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        const file = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
        defer _ = std.posix.system.close(file);
        if (old.len != 0 and old[old.len - 1] != '\n') try system.writeAll(file, "\n");
        try system.writeAll(file, line);
        say("Added the host key {s} of {s} to {s}.", .{ key.fingerprint(), name, path });
    }

    // ---- logging in ----

    const Candidate = struct {
        key: ssh.keys.PublicKey,
        from: union(enum) { agent, file: struct { path: []const u8, text: []const u8 } },
    };

    fn login(c: *Connection) !void {
        var candidates: std.ArrayList(Candidate) = .empty;
        defer for (candidates.items) |k| switch (k.from) {
            .agent => {},
            .file => |f| std.crypto.secureZero(u8, @constCast(f.text)),
        };
        var collected = false;
        var next_key: usize = 0;
        var passwords: u8 = 0;
        var asked: u8 = 0;
        while (true) switch (try c.wait()) {
            .host_key => |key| {
                try c.checkHostKey(key);
                c.client.acceptHostKey() catch |e| return c.broken(e);
                c.note("connected to {f}", .{shown(c.client.t.peerVersion())});
            },
            .banner => |text| say("{f}", .{shownLines(std.mem.trimEnd(u8, text, "\r\n"))}),
            .open => return,
            .login => |l| {
                if (l.partial) c.note("accepted, and the server wants more", .{});
                if (l.methods.contains("publickey")) {
                    if (!collected) try c.collectKeys(&candidates);
                    collected = true;
                    if (next_key < candidates.items.len) {
                        const k = candidates.items[next_key];
                        next_key += 1;
                        c.note("offering key {s}", .{k.key.fingerprint()});
                        c.client.offerKey(k.key) catch |e| return c.broken(e);
                        continue;
                    }
                }
                if (!c.options.batch) {
                    if (l.methods.contains("keyboard-interactive") and asked < 3) {
                        asked += 1;
                        c.client.interactive() catch |e| return c.broken(e);
                        continue;
                    }
                    if (l.methods.contains("password") and passwords < 3) {
                        passwords += 1;
                        var buf: [1024]u8 = undefined;
                        defer std.crypto.secureZero(u8, &buf);
                        const user = c.client.user_buf[0..c.client.user_len];
                        const prompt = try std.fmt.allocPrint(c.arena, "Password for {f}@{s}: ", .{ shown(user), c.options.host });
                        c.client.password(try readLine(prompt, &buf, false)) catch |e| return c.broken(e);
                        continue;
                    }
                }
                return fail("not logged in: the server takes {f}, and nothing here was right", .{shown(l.methods.text)});
            },
            .sign => |data| {
                const k = candidates.items[next_key - 1];
                const sig = switch (k.from) {
                    .agent => try c.agentSignature(k.key, data),
                    .file => |f| try c.fileSignature(f.path, f.text, data),
                };
                c.client.signature(sig) catch |e| return c.broken(e);
            },
            .questions => |q| try c.answer(q),
            .password_expired => |text| return fail("the server wants a new password, which has to be set another way: {f}", .{shown(text)}),
            .disconnect => |d| return fail("the server ended the connection: {f}", .{shown(d.text)}),
            .channel => {},
        };
    }

    fn collectKeys(c: *Connection, list: *std.ArrayList(Candidate)) !void {
        for (c.options.identities.items) |path| try c.addFile(list, path, true);
        if (c.agent_path) |path| c.addAgent(list, path) catch |e| c.note("no keys from the agent: {t}", .{e});
        if (c.options.identities.items.len == 0) {
            if (c.home) |home| try c.addFile(list, try std.fs.path.join(c.arena, &.{ home, ".ssh/id_ed25519" }), false);
        }
    }

    fn addFile(c: *Connection, list: *std.ArrayList(Candidate), path: []const u8, asked_for: bool) !void {
        const text = Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(ssh.key_file.max_file)) catch |e| {
            if (asked_for) return fail("cannot read the key {s}: {t}", .{ path, e });
            return;
        };
        const key = ssh.key_file.publicKey(c.gpa, text) catch |e| {
            if (asked_for) return fail("cannot use the key {s}: {t}", .{ path, e });
            return;
        };
        try list.append(c.arena, .{ .key = key, .from = .{ .file = .{ .path = path, .text = text } } });
    }

    fn fileSignature(c: *Connection, path: []const u8, text: []const u8, data: []const u8) ![64]u8 {
        var pass: [1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &pass);
        var given: ?[]const u8 = null;
        for (0..4) |_| {
            var loaded = ssh.key_file.parse(c.gpa, text, given) catch |e| switch (e) {
                error.PassphraseNeeded, error.WrongPassphrase => {
                    if (c.options.batch) return fail("the key {s} has a passphrase", .{path});
                    const prompt = try std.fmt.allocPrint(c.arena, "{s}assphrase for the key {s}: ", .{ if (e == error.WrongPassphrase) "Wrong. P" else "P", path });
                    given = try readLine(prompt, &pass, false);
                    continue;
                },
                else => return fail("cannot use the key {s}: {t}", .{ path, e }),
            };
            defer loaded.deinit(c.gpa);
            return loaded.key.signer().sign(data) catch return fail("the key {s} cannot sign", .{path});
        }
        return fail("no passphrase for the key {s}", .{path});
    }

    fn agentAsk(c: *Connection, path: []const u8, request: []const u8) ![]u8 {
        const address: Io.net.UnixAddress = try .init(path);
        const stream = try address.connect(c.io);
        defer stream.close(c.io);
        const s = stream.socket.handle;
        try system.writeAll(s, request);
        var head: [4]u8 = undefined;
        try readAll(s, &head);
        const answer_text = try c.arena.alloc(u8, try ssh.agent.answerLength(head));
        try readAll(s, answer_text);
        return answer_text;
    }

    fn readAll(s: system.fd_t, buf: []u8) !void {
        var at: usize = 0;
        while (at < buf.len) {
            const n = try system.read(s, buf[at..]);
            if (n == 0) return error.EndOfStream;
            at += n;
        }
    }

    fn addAgent(c: *Connection, list: *std.ArrayList(Candidate), path: []const u8) !void {
        var it: ssh.agent.Identities = try .init(try c.agentAsk(path, &ssh.agent.list_request));
        while (try it.next()) |id| {
            // A server closes the connection after a handful of wrong keys.
            if (list.items.len == 5) break;
            for (list.items) |k| {
                if (k.key.eql(id.key)) break;
            } else try list.append(c.arena, .{ .key = id.key, .from = .agent });
        }
    }

    fn agentSignature(c: *Connection, key: ssh.keys.PublicKey, data: []const u8) ![64]u8 {
        var buf: [1280]u8 = undefined;
        const request = try ssh.agent.signRequest(&buf, key, data);
        const reply = c.agentAsk(c.agent_path.?, request) catch |e| return fail("the agent does not answer: {t}", .{e});
        return ssh.agent.readSignature(reply, key, data) catch |e| fail("the agent did not sign: {t}", .{e});
    }

    fn answer(c: *Connection, questions: ssh.client.Questions) !void {
        var q = questions;
        if (q.name.len != 0) say("{f}", .{shown(q.name)});
        if (q.instruction.len != 0) say("{f}", .{shownLines(q.instruction)});
        var answers: std.ArrayList([]const u8) = .empty;
        defer for (answers.items) |a| std.crypto.secureZero(u8, @constCast(a));
        while (q.next()) |question| {
            const buf = try c.arena.alloc(u8, 1024);
            // Whose words these are: a server could ask for the passphrase of a key as we do.
            const prompt = try std.fmt.allocPrint(c.arena, "({f}@{s}) {f}", .{ shown(c.client.user_buf[0..c.client.user_len]), c.options.host, shown(question.text) });
            try answers.append(c.arena, try readLine(prompt, buf, question.echo));
        }
        c.client.answer(answers.items) catch |e| return c.broken(e);
    }

    fn yes(_: *Connection, prompt: []const u8) !bool {
        var buf: [16]u8 = undefined;
        return std.mem.eql(u8, readLine(prompt, &buf, true) catch return false, "yes");
    }
};

/// A line from the terminal itself, whatever stdin is. Secrets are not echoed. Ctrl-C gives up.
fn readLine(prompt: []const u8, buf: []u8, echo: bool) ![]const u8 {
    const tty = std.posix.openat(std.posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch
        return fail("there is no terminal to ask on: {s}", .{prompt});
    defer _ = std.posix.system.close(tty);
    const before = std.posix.tcgetattr(tty) catch return fail("there is no terminal to ask on", .{});
    var mode = before;
    mode.lflag.ECHO = echo;
    // So that the terminal is always put right again.
    mode.lflag.ISIG = false;
    // Ctrl-C ends the line, so that it is read at once.
    mode.cc[@backingInt(std.posix.V.EOL)] = 3;
    try std.posix.tcsetattr(tty, .FLUSH, mode);
    defer std.posix.tcsetattr(tty, .FLUSH, before) catch {};
    try system.writeAll(tty, prompt);
    var n: usize = 0;
    while (true) {
        var one: [1]u8 = undefined;
        if (try system.read(tty, &one) == 0) return fail("", .{});
        switch (one[0]) {
            '\n', '\r' => break,
            3 => return fail("", .{}),
            else => {
                if (n == buf.len) return fail("too long", .{});
                buf[n] = one[0];
                n += 1;
            },
        }
    }
    if (!echo) try system.writeAll(tty, "\n");
    return buf[0..n];
}
