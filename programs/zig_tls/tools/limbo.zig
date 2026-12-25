//! Runs `trust` over x509-limbo (https://github.com/C2SP/x509-limbo), a collection of
//! certificate chains with the verdict each should get. See tools/limbo.sh.
//!
//!     zig-tls-limbo <limbo.json> <now, Unix seconds> [<exceptions file>]
//!
//! A case the library is meant to judge otherwise is listed in the exceptions file, one per line:
//! the id, or a prefix of it with a "*", then a tab and the reason. Exit code 1 if any other case
//! differs, or if an exception does not.

const std = @import("std");
const tls = @import("zig_tls");

const Case = struct {
    id: []const u8,
    features: []const []const u8,
    validation_kind: []const u8,
    trusted_certs: []const []const u8,
    untrusted_intermediates: []const []const u8,
    peer_certificate: []const u8,
    validation_time: ?[]const u8,
    expected_result: []const u8,
    expected_peer_name: ?struct { kind: []const u8, value: []const u8 },
    max_chain_depth: ?u32,
};

const Exception = struct { id: []const u8, used: usize = 0 };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(init.io, args[1], arena, .limited(256 << 20));
    const now = try std.fmt.parseInt(i64, args[2], 10);
    var exceptions: std.ArrayListUnmanaged(Exception) = .empty;
    if (args.len > 3) {
        var lines = std.mem.tokenizeScalar(u8, try cwd.readFileAlloc(init.io, args[3], arena, .limited(1 << 20)), '\n');
        while (lines.next()) |line| if (line[0] != '#') {
            try exceptions.append(arena, .{ .id = line[0 .. std.mem.indexOfScalar(u8, line, '\t') orelse return error.NoReason] });
        };
    }
    const all = try std.json.parseFromSliceLeaky(struct { testcases: []const Case }, arena, text, .{ .ignore_unknown_fields = true });

    var agreed: [2]usize = .{ 0, 0 };
    var skipped: usize = 0;
    var differ: usize = 0;
    var excepted: usize = 0;
    cases: for (all.testcases) |case| {
        // Not this library's business: clients' certificates, revocation, a caller's depth limit.
        if (!std.mem.eql(u8, case.validation_kind, "SERVER") or case.max_chain_depth != null) {
            skipped += 1;
            continue;
        }
        for (case.features) |f| if (std.mem.eql(u8, f, "has-crl")) {
            skipped += 1;
            continue :cases;
        };
        var scratch: std.heap.ArenaAllocator = .init(init.gpa);
        defer scratch.deinit();
        const good = std.mem.eql(u8, case.expected_result, "SUCCESS");
        const verdict = judge(scratch.allocator(), case, if (case.validation_time) |t| try unixTime(t) else now);
        const accepted = if (verdict) |_| true else |_| false;
        if (accepted == good) {
            agreed[@intFromBool(good)] += 1;
            continue;
        }
        for (exceptions.items) |*e| {
            const hit = if (std.mem.endsWith(u8, e.id, "*")) std.mem.startsWith(u8, case.id, e.id[0 .. e.id.len - 1]) else std.mem.eql(u8, case.id, e.id);
            if (!hit) continue;
            e.used += 1;
            excepted += 1;
            continue :cases;
        }
        differ += 1;
        if (verdict) |_| std.debug.print("WRONGLY ACCEPTED {s}\n", .{case.id}) else |e| std.debug.print("refused ({t}) {s}\n", .{ e, case.id });
    }
    var stale = false;
    for (exceptions.items) |e| if (e.used == 0) {
        stale = true;
        std.debug.print("exception without a case: {s}\n", .{e.id});
    };
    std.debug.print("accepted as expected {d}, refused as expected {d}, listed exceptions {d}, other differences {d}, skipped {d}\n", .{ agreed[1], agreed[0], excepted, differ, skipped });
    return @intFromBool(differ != 0 or stale);
}

/// What a client would say to a server that sends this.
fn judge(a: std.mem.Allocator, case: Case, now: i64) !void {
    var roots: tls.trust.Bundle = .empty;
    for (case.trusted_certs) |pem| tls.trust.addRootsFromPem(a, &roots, pem, now) catch {};
    const chain = try a.alloc([]const u8, 1 + case.untrusted_intermediates.len);
    chain[0] = try decode(a, case.peer_certificate);
    for (chain[1..], case.untrusted_intermediates) |*der, pem| der.* = try decode(a, pem);
    if (case.expected_peer_name) |name| {
        try tls.trust.verify(.{ .roots = &roots }, chain, name.value, now);
    } else try tls.trust.verifyChain(&roots, chain, now);
    _ = try tls.trust.PublicKey.fromCertificate(chain[0], 2048);
}

fn decode(a: std.mem.Allocator, pem: []const u8) ![]const u8 {
    var blocks = try tls.credentials.PemIterator.init(pem);
    return ((try blocks.next()) orelse return error.NoPem).decode(a);
}

/// "2024-01-01T00:00:00Z", or with a fraction, which is dropped, or "+00:00".
fn unixTime(t: []const u8) !i64 {
    if (t.len < 20) return error.BadTime;
    const zone = std.mem.trimStart(u8, t[19..], ".0123456789");
    if (!std.mem.eql(u8, zone, "Z") and !std.mem.eql(u8, zone, "+00:00")) return error.BadTime;
    const y = try std.fmt.parseInt(i64, t[0..4], 10);
    const m = try std.fmt.parseInt(i64, t[5..7], 10);
    const d = try std.fmt.parseInt(i64, t[8..10], 10);
    // Days from the civil calendar, years starting in March.
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const doy = @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 1;
    const days = era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
    const h = try std.fmt.parseInt(i64, t[11..13], 10);
    const min = try std.fmt.parseInt(i64, t[14..16], 10);
    return days * 86400 + h * 3600 + min * 60 + try std.fmt.parseInt(i64, t[17..19], 10);
}
