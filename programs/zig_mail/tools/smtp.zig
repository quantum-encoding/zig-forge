//! What tools/compare_smtp.py drives: one JSON request in, one answer for each message out.

const std = @import("std");
const mail = @import("zig_mail");
const Connection = @import("net.zig").Connection;

const Request = struct {
    server: []const u8,
    port: u16,
    mode: enum { none, starttls, implicit },
    ca: []const u8,
    user: []const u8,
    password: []const u8,
    /// Only this one, whatever else is offered.
    mechanism: []const u8,
    from: []const u8,
    to: []const []const u8,
    messages: []const []const u8,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const q = try std.json.parseFromSliceLeaky(Request, a, try in.interface.allocRemaining(a, .limited(256 << 20)), .{});
    const ca = try std.Io.Dir.cwd().readFileAlloc(init.io, q.ca, a, .limited(1 << 20));
    var n: Connection = undefined;
    try n.open(a, init.io, "127.0.0.1", q.port, q.server, ca);
    defer n.close();
    var c: mail.smtp.Client = .init(if (q.mode == .implicit) try n.encrypt(a) else n.plain());
    try c.hello(a, "client.example");
    if (q.mode == .starttls) {
        try c.startTls(a);
        c.secured(try n.encrypt(a));
        try c.hello(a, "client.example");
    }
    if (q.user.len != 0) {
        if (q.mechanism.len != 0) {
            const m = mail.sasl.Mechanism.parse(q.mechanism).?;
            if (!c.extensions.auth.contains(m)) return error.NotOffered;
            c.extensions.auth = .initOne(m);
        }
        c.login(a, .{ .user = q.user, .secret = .{ .password = q.password } }, .{ .ctx = null, .fillFn = random }) catch |e| {
            std.debug.print("{s}: {s}\n", .{ @errorName(e), c.refusal.text });
            return e;
        };
    }
    const answers = try a.alloc([]const u8, q.messages.len);
    for (answers, q.messages) |*answer, m| {
        answer.* = if (c.send(a, .{ .from = q.from, .to = q.to }, m)) |r|
            if (r.accepted) "accepted" else r.reply.text
        else |e|
            @errorName(e);
    }
    c.quit(a);
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    try std.json.Stringify.value(answers, .{}, &out.interface);
    try out.interface.flush();
}

fn random(_: ?*anyopaque, out: []u8) void {
    @import("zig_tls").system.entropy.fill(out);
}
