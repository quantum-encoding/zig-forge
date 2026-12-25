//! What tools/compare_auth.py drives: one JSON request a line in, one JSON answer a line out.

const std = @import("std");
const mail = @import("zig_mail");
const suite = @import("suite.zig");

const Request = struct {
    op: enum { sign, seal, verify, chain, spf },
    zone: []const suite.Record = &.{},
    message: []const u8 = "",
    key: []const u8 = "",
    domain: []const u8 = "",
    selector: []const u8 = "",
    header_canon: mail.dkim.Canon = .relaxed,
    body_canon: mail.dkim.Canon = .relaxed,
    ip: []const u8 = "",
    helo: []const u8 = "",
    mail_from: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    var buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const all = try in.interface.allocRemaining(init.gpa, .limited(256 << 20));
    defer init.gpa.free(all);
    var out_buf: [1 << 16]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var lines = std.mem.tokenizeScalar(u8, all, '\n');
    while (lines.next()) |line| {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const q = try std.json.parseFromSliceLeaky(Request, a, line, .{});
        const entries = try a.alloc(mail.zone.Entry, q.zone.len);
        for (entries, q.zone) |*e, r| e.* = try suite.entry(r);
        var zone: mail.zone.Zone = .{ .entries = entries };
        var results: std.ArrayList([]const u8) = .empty;
        switch (q.op) {
            .sign, .seal => {
                const key: mail.dkim.PrivateKey = try .fromPem(q.key);
                try results.append(a, if (q.op == .sign)
                    try mail.dkim.sign(a, q.message, .{ .domain = q.domain, .selector = q.selector, .key = &key, .now = 1000, .header_canon = q.header_canon, .body_canon = q.body_canon })
                else
                    try mail.arc.seal(a, q.message, .{ .domain = q.domain, .selector = q.selector, .key = &key, .now = 1000, .results = "mx.example; none", .chain = try mail.arc.verify(a, q.message, zone.resolver()) }));
            },
            .verify => for (try mail.dkim.verify(a, q.message, zone.resolver(), .{ .now = 1000, .allow_partial_body = true })) |r| {
                try results.append(a, @tagName(r.status));
                try results.append(a, @tagName(r.reason));
            },
            .chain => try results.append(a, @tagName((try mail.arc.verify(a, q.message, zone.resolver())).status)),
            .spf => {
                const r = try mail.spf.check(a, zone.resolver(), .{ .ip = try .parse(q.ip), .helo = q.helo, .mail_from = q.mail_from });
                try results.append(a, @tagName(r.status));
                try results.append(a, r.explanation orelse "");
            },
        }
        try std.json.Stringify.value(results.items, .{}, &out.interface);
        try out.interface.writeByte('\n');
    }
    try out.interface.flush();
}
