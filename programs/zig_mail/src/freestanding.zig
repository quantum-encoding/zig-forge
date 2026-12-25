//! Compiled for freestanding targets by `zig build freestanding`, so that an operating system
//! call in the core fails the build. Never linked into anything.

const std = @import("std");
const mail = @import("zig_mail");

export fn zig_mail_freestanding(ptr: [*]const u8, len: usize, mem: [*]u8, mem_len: usize, entropy: *const mail.Entropy) usize {
    var fba: std.heap.FixedBufferAllocator = .init(mem[0..mem_len]);
    const a = fba.allocator();
    var m = mail.Message.parse(a, ptr[0..len], .{}) catch return 0;
    defer m.deinit();
    const root = m.root();
    const from = mail.address.parseMailboxes(a, (root.field("From") orelse return 0).value) catch return 0;
    const subject = root.textOf(a, "Subject") catch return 0;
    const body = root.textBody(a) catch return 0;
    const name = root.fileName(a) catch return 0;
    var out: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    mail.compose.write(&w, &.{
        .from = from,
        .subject = subject orelse "",
        .date = root.sentAt() orelse return 0,
        .body = .{ .multipart = .{ .parts = &.{
            .{ .text = .{ .text = body } },
            .{ .data = .{ .bytes = body, .disposition = .{ .file_name = name } } },
        } } },
    }, .{ .entropy = entropy.* }) catch return 0;
    return w.buffered().len;
}

export fn zig_mail_freestanding_auth(ptr: [*]const u8, len: usize, mem: [*]u8, mem_len: usize, resolver: *const mail.dns.Resolver, key: *const mail.dkim.PrivateKey) usize {
    var fba: std.heap.FixedBufferAllocator = .init(mem[0..mem_len]);
    const a = fba.allocator();
    const m = ptr[0..len];
    const query: mail.spf.Query = .{ .ip = .{ .v4 = .{ 192, 0, 2, 1 } }, .helo = "h.example" };
    const spf = mail.spf.check(a, resolver.*, query) catch return 0;
    const dkim = mail.dkim.verify(a, m, resolver.*, .{ .now = 0 }) catch return 0;
    const author = mail.dmarc.authorDomain(a, (mail.Message.parse(a, m, .{}) catch return 0).root()) catch return 0;
    const dmarc = mail.dmarc.check(a, resolver.*, .{ .author = author, .spf = spf.domain }) catch return 0;
    const chain = mail.arc.verify(a, m, resolver.*) catch return 0;
    const list = mail.authres.items(a, .{ .spf = .{ .result = spf, .query = query }, .dkim = dkim, .dmarc = .{ .result = dmarc, .author = author }, .arc = chain }) catch return 0;
    const results = mail.authres.write(a, "h.example", list) catch return 0;
    const signed = mail.dkim.sign(a, m, .{ .domain = author, .selector = "s", .key = key, .now = 0 }) catch return 0;
    const sealed = mail.arc.seal(a, m, .{ .domain = author, .selector = "s", .key = key, .now = 0, .results = results, .chain = chain }) catch return 0;
    return signed.len + sealed.len;
}

export fn zig_mail_freestanding_net(mem: [*]u8, mem_len: usize, transport: *const mail.Transport, entropy: *const mail.Entropy, handler: *const mail.smtp_server.Handler) usize {
    var fba: std.heap.FixedBufferAllocator = .init(mem[0..mem_len]);
    const a = fba.allocator();
    const me: mail.sasl.Credentials = .{ .user = "u", .secret = .{ .password = "p" } };
    var c: mail.smtp.Client = .init(transport.*);
    c.hello(a, "h.example") catch return 0;
    c.startTls(a) catch return 0;
    c.secured(transport.*);
    c.login(a, me, entropy.*) catch return 0;
    const sent = c.send(a, .{ .from = "", .to = &.{"b@b.example"} }, "x") catch return 0;
    c.quit(a);
    const policy = mail.mta_sts.Policy.parse(a, sent.reply.text) catch return 0;
    if (!policy.allows("mx.example")) return 0;

    var s: mail.smtp_server.Session = .init(a, &.{ .name = "h.example" }, handler.*, transport.*);
    defer s.deinit();
    _ = s.run() catch return 0;

    var i: mail.imap.Client = .init(transport.*);
    i.hello(a) catch return 0;
    i.login(a, me, entropy.*) catch return 0;
    const boxes = i.list(a, .{ .wire = "*" }) catch return 0;
    _ = i.select(a, .inbox, true) catch return 0;
    const found = i.search(a, &.{.unseen}) catch return 0;
    const got = i.fetch(a, found, .{ .flags = true, .received = true, .envelope = true, .structure = true, .sections = &.{.{}} }) catch return 0;
    i.store(a, found, .add, .{ .seen = true }) catch return 0;
    _ = i.move(a, found, .inbox) catch return 0;
    i.expunge(a, found) catch return 0;
    _ = i.append(a, .inbox, "x", .{}, null) catch return 0;
    i.idle(a) catch return 0;
    i.idleNext(a) catch return 0;
    i.idleDone(a) catch return 0;
    i.logout(a);
    return got.len + boxes.len;
}
