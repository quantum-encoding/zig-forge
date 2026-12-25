//! Runs the cases tools/suites.py writes and says which of them do not come out as they should.

const std = @import("std");
const mail = @import("zig_mail");

pub const Record = struct { name: []const u8, type: []const u8, value: []const u8 = "", preference: u16 = 0 };
const Case = struct {
    suite: []const u8,
    name: []const u8,
    zone: []const Record,
    ip: []const u8 = "",
    helo: []const u8 = "",
    mail_from: []const u8 = "",
    message: []const u8 = "",
    /// Hexadecimal.
    key: []const u8 = "",
    signature: []const u8 = "",
    want: []const []const u8,
    explanation: ?[]const u8 = null,
};

pub fn entry(r: Record) !mail.zone.Entry {
    const eq = std.mem.eql;
    return .{ .name = r.name, .data = if (eq(u8, r.type, "TIMEOUT")) .failure else if (eq(u8, r.type, "CNAME"))
        .{ .alias = r.value }
    else
        .{ .record = if (eq(u8, r.type, "TXT"))
            .{ .txt = r.value }
        else if (eq(u8, r.type, "PTR"))
            .{ .ptr = r.value }
        else if (eq(u8, r.type, "MX"))
            .{ .mx = .{ .preference = r.preference, .host = r.value } }
        else if (eq(u8, r.type, "A"))
            .{ .a = (try mail.spf.Ip.parse(r.value)).v4 }
        else if (eq(u8, r.type, "AAAA"))
            .{ .aaaa = (try mail.spf.Ip.parse(r.value)).v6 }
        else
            return error.UnknownType } };
}

fn hex(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return std.fmt.hexToBytes(try a.alloc(u8, s.len / 2), s);
}

pub fn main(init: std.process.Init) !void {
    var buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const all = try in.interface.allocRemaining(init.gpa, .limited(64 << 20));
    defer init.gpa.free(all);
    var lines = std.mem.tokenizeScalar(u8, all, '\n');
    var bad: usize = 0;
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const c = try std.json.parseFromSliceLeaky(Case, a, line, .{ .ignore_unknown_fields = true });
        const entries = try a.alloc(mail.zone.Entry, c.zone.len);
        for (entries, c.zone) |*e, r| e.* = try entry(r);
        var zone: mail.zone.Zone = .{ .entries = entries };
        var got: []const u8 = undefined;
        var said: ?[]const u8 = null;
        if (std.mem.eql(u8, c.suite, "spf")) {
            const r = try mail.spf.check(a, zone.resolver(), .{ .ip = try .parse(c.ip), .helo = c.helo, .mail_from = c.mail_from, .receiver = "receiver.example", .now = 1 });
            got = @tagName(r.status);
            said = r.explanation;
        } else if (std.mem.eql(u8, c.suite, "rsa")) {
            const k = try mail.rsa.PublicKey.fromDer(try hex(a, c.key));
            got = if (k.verify(&mail.rsa.sha256(try hex(a, c.message)), try hex(a, c.signature))) "valid" else "invalid";
        } else got = @tagName((try mail.arc.verify(a, c.message, zone.resolver())).status);
        const fits = for (c.want) |w| (if (std.mem.eql(u8, w, got)) break true) else false;
        // Without regard to case: the suite has the digits of IPv6 addresses in capitals, RFC 7208
        // section 7.4 in small letters.
        // DEFAULT stands for the checker's own text, which this library does not have.
        const told = if (c.explanation) |x| if (std.mem.eql(u8, x, "DEFAULT")) said == null else said != null and std.ascii.eqlIgnoreCase(said.?, x) else true;
        if (fits and told) continue;
        bad += 1;
        std.debug.print("{s}\n  got {s} {?s}, want {s} {?s}\n", .{ c.name, got, said, c.want[0], c.explanation });
    }
    std.debug.print("{d} cases, {d} wrong\n", .{ n, bad });
    if (bad != 0 or n == 0) std.process.exit(1);
}
