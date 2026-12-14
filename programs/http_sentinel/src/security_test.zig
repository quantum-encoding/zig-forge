// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Externally-anchored security regression tests for the SSRF guard.
//
// The manifest engine (engine/core.zig) now offers an opt-in
// `block_private_urls` guard that rejects the INITIAL request URL when it
// targets a private / link-local / loopback / cloud-metadata host. That
// guard delegates to `http_client.isPrivateRedirect`, so these tests pin
// that function against the address blocks defined by published specs — the
// inputs AND expected verdicts come from the IANA registries / RFCs below,
// not from this codebase, so they are external anchors, not roundtrips.
//
// External anchors:
//   * RFC 1918 §3        — private IPv4 ranges 10/8, 172.16/12, 192.168/16
//   * RFC 3927 §2.1      — link-local 169.254.0.0/16 (used by AWS/GCP/Azure
//                          metadata service at 169.254.169.254)
//   * RFC 1122 §3.2.1.3  — loopback 127.0.0.0/8 and "this host" 0.0.0.0/8
//   * RFC 4291 §2.5.3    — IPv6 loopback ::1
//   * IANA IPv4 Special-Purpose Address Registry — these blocks are all
//     flagged "Forwardable: False" / not globally reachable.
// Public control addresses:
//   * 8.8.8.8            — Google Public DNS, globally routable (must pass).
//   * documentation host — must pass (public scheme + name).

const std = @import("std");
const http_client = @import("http_client.zig");
const isPrivateRedirect = http_client.isPrivateRedirect;

test "SSRF guard blocks IANA/RFC special-purpose (non-forwardable) addresses" {
    // Each entry is a canonical member of a published special-purpose block.
    // isPrivateRedirect MUST classify every one as private (return true).
    const must_block = [_][]const u8{
        // RFC 3927 link-local — the cloud metadata endpoint.
        "http://169.254.169.254/latest/meta-data/",
        "http://169.254.0.1/",
        // RFC 1918 private ranges.
        "http://10.0.0.1/internal",
        "http://10.255.255.254/",
        "http://172.16.0.1/admin",
        "http://172.31.255.254/",
        "http://192.168.1.1/config",
        // RFC 1122 loopback + "this host".
        "http://127.0.0.1:8080/secret",
        "http://0.0.0.0/",
        // Reserved / metadata hostnames.
        "http://localhost/admin",
        "http://metadata.google.internal/computeMetadata/v1/",
        // RFC 4291 IPv6 loopback.
        "http://[::1]/admin",
        // Non-HTTP(S) scheme — SSRF via file/ftp/gopher etc.
        "ftp://example.com/file",
        "gopher://127.0.0.1:70/",
    };
    for (must_block) |url| {
        std.testing.expect(isPrivateRedirect(url)) catch |err| {
            std.debug.print("FAIL: expected BLOCK for {s}\n", .{url});
            return err;
        };
    }
}

test "SSRF guard permits globally-routable public addresses" {
    // Globally-reachable per the IANA registry — must NOT be blocked.
    const must_allow = [_][]const u8{
        "https://api.example.com/data",
        "http://8.8.8.8/dns", // Google Public DNS — globally routable.
        "https://cdn.provider.com/file.bin",
    };
    for (must_allow) |url| {
        std.testing.expect(!isPrivateRedirect(url)) catch |err| {
            std.debug.print("FAIL: expected ALLOW for {s}\n", .{url});
            return err;
        };
    }
}

// ---------------------------------------------------------------------------
// IANA special-purpose registries (RFC 6890), fetched 2026-12-14:
//   https://www.iana.org/assignments/iana-ipv4-special-registry/ (updated 2026-12-08)
//   https://www.iana.org/assignments/iana-ipv6-special-registry/ (updated 2025-10-09)
// For every row whose "Globally Reachable" column is False, the first and the
// last address of the block must be refused; for every True row outside a
// False parent block, both must be allowed.
// ---------------------------------------------------------------------------

const net_policy = @import("net_policy.zig");

fn parseAddr(text: []const u8) !std.Io.net.IpAddress {
    return std.Io.net.IpAddress.parse(text, 0);
}

fn expectSpecial(text: []const u8, want: bool, source: []const u8) !void {
    const addr = try parseAddr(text);
    const got = net_policy.isSpecialPurpose(addr);
    if (got != want) {
        std.debug.print("FAIL [{s}] {s}: expected {s}, got {s}\n", .{
            source, text,
            if (want) "refused" else "allowed",
            if (got) "refused" else "allowed",
        });
        return error.TestUnexpectedResult;
    }
}

test "IANA IPv4 special-purpose registry: Globally Reachable=False blocks are refused" {
    const rows = [_][2][]const u8{
        .{ "0.0.0.0", "0.255.255.255" }, // 0.0.0.0/8 "This network", RFC 791
        .{ "10.0.0.0", "10.255.255.255" }, // 10.0.0.0/8 Private-Use, RFC 1918
        .{ "100.64.0.0", "100.127.255.255" }, // 100.64.0.0/10 Shared Address Space, RFC 6598
        .{ "127.0.0.0", "127.255.255.255" }, // 127.0.0.0/8 Loopback, RFC 1122
        .{ "169.254.0.0", "169.254.255.255" }, // 169.254.0.0/16 Link Local, RFC 3927
        .{ "172.16.0.0", "172.31.255.255" }, // 172.16.0.0/12 Private-Use, RFC 1918
        .{ "192.0.0.0", "192.0.0.255" }, // 192.0.0.0/24 IETF Protocol Assignments, RFC 6890
        .{ "192.0.0.0", "192.0.0.7" }, // 192.0.0.0/29 IPv4 Service Continuity, RFC 7335
        .{ "192.0.0.8", "192.0.0.8" }, // 192.0.0.8/32 IPv4 dummy address, RFC 7600
        .{ "192.0.0.170", "192.0.0.171" }, // NAT64/DNS64 Discovery, RFC 8880
        .{ "192.0.2.0", "192.0.2.255" }, // TEST-NET-1, RFC 5737
        .{ "192.88.99.2", "192.88.99.2" }, // 6a44-relay anycast, RFC 6751
        .{ "192.168.0.0", "192.168.255.255" }, // Private-Use, RFC 1918
        .{ "198.18.0.0", "198.19.255.255" }, // Benchmarking, RFC 2544
        .{ "198.51.100.0", "198.51.100.255" }, // TEST-NET-2, RFC 5737
        .{ "203.0.113.0", "203.0.113.255" }, // TEST-NET-3, RFC 5737
        .{ "240.0.0.0", "255.255.255.255" }, // 240.0.0.0/4 Reserved, RFC 1112
        .{ "255.255.255.255", "255.255.255.255" }, // Limited Broadcast, RFC 8190
    };
    for (rows) |r| {
        try expectSpecial(r[0], true, "IANA IPv4 False");
        try expectSpecial(r[1], true, "IANA IPv4 False");
    }
}

test "IANA IPv4 special-purpose registry: Globally Reachable=True blocks are allowed" {
    const rows = [_][2][]const u8{
        .{ "192.31.196.0", "192.31.196.255" }, // AS112-v4, RFC 7535
        .{ "192.52.193.0", "192.52.193.255" }, // AMT, RFC 7450
        .{ "192.175.48.0", "192.175.48.255" }, // Direct Delegation AS112, RFC 7534
    };
    for (rows) |r| {
        try expectSpecial(r[0], false, "IANA IPv4 True");
        try expectSpecial(r[1], false, "IANA IPv4 True");
    }
}

test "IANA IPv6 special-purpose registry: Globally Reachable=False blocks are refused" {
    const rows = [_][2][]const u8{
        .{ "::1", "::1" }, // Loopback, RFC 4291
        .{ "::", "::" }, // Unspecified, RFC 4291
        .{ "::ffff:0.0.0.0", "::ffff:0.255.255.255" }, // IPv4-mapped (of a False IPv4 block), RFC 4291
        .{ "64:ff9b:1::", "64:ff9b:1:ffff:ffff:ffff:ffff:ffff" }, // Local-use NAT64, RFC 8215
        .{ "100::", "100::ffff:ffff:ffff:ffff" }, // Discard-Only, RFC 6666
        .{ "100:0:0:1::", "100:0:0:1:ffff:ffff:ffff:ffff" }, // Dummy IPv6 Prefix, RFC 9780
        .{ "2001::", "2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff" }, // IETF Protocol Assignments, RFC 2928
        .{ "2001:2::", "2001:2:0:ffff:ffff:ffff:ffff:ffff" }, // Benchmarking, RFC 5180
        .{ "2001:db8::", "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff" }, // Documentation, RFC 3849
        .{ "3fff::", "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff" }, // Documentation, RFC 9637
        .{ "5f00::", "5f00:ffff:ffff:ffff:ffff:ffff:ffff:ffff" }, // SRv6 SIDs, RFC 9602
        .{ "fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" }, // Unique-Local, RFC 4193
        .{ "fe80::", "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff" }, // Link-Local Unicast, RFC 4291
    };
    for (rows) |r| {
        try expectSpecial(r[0], true, "IANA IPv6 False");
        try expectSpecial(r[1], true, "IANA IPv6 False");
    }
}

test "IANA IPv6 special-purpose registry: Globally Reachable=True blocks outside a False parent are allowed" {
    const rows = [_][2][]const u8{
        .{ "2620:4f:8000::", "2620:4f:8000:ffff:ffff:ffff:ffff:ffff" }, // Direct Delegation AS112, RFC 7534
        .{ "64:ff9b::808:808", "64:ff9b::808:808" }, // IPv4-IPv6 Translat. RFC 6052, embedding public 8.8.8.8
    };
    for (rows) |r| {
        try expectSpecial(r[0], false, "IANA IPv6 True");
        try expectSpecial(r[1], false, "IANA IPv6 True");
    }
}

test "stricter than IANA by design: True rows inside a False parent block stay refused" {
    // IANA marks 192.0.0.0/24 and 2001::/23 False "unless allowed by a more
    // specific allocation". These anycast/service allocations are never HTTP
    // API peers, so the parent block's verdict holds. 64:ff9b::/96 embedding
    // a private address is judged by that address.
    const strict = [_][]const u8{
        "192.0.0.9", // PCP Anycast, RFC 7723
        "192.0.0.10", // TURN Anycast, RFC 8155
        "2001:1::1", // PCP Anycast
        "2001:1::2", // TURN Anycast
        "2001:1::3", // DNS-SD SRP Anycast, RFC 9665
        "2001:3::", // AMT, RFC 7450
        "2001:4:112::", // AS112-v6, RFC 7535
        "2001:20::", // ORCHIDv2, RFC 7343
        "2001:30::", // DETs, RFC 9374
        "64:ff9b::a00:1", // NAT64 of 10.0.0.1
    };
    for (strict) |a| try expectSpecial(a, true, "strict");
}

test "block edges: the addresses just outside each IPv4 block are allowed" {
    // Derived from the registry CIDRs; an off-by-one prefix length flips these.
    const outside = [_][]const u8{
        "1.0.0.0",        "9.255.255.255",  "11.0.0.0",        "100.63.255.255",
        "100.128.0.0",    "126.255.255.255", "128.0.0.0",      "169.253.255.255",
        "169.255.0.0",    "172.15.255.255", "172.32.0.0",      "191.255.255.255",
        "192.0.1.0",      "192.0.3.0",      "192.167.255.255", "192.169.0.0",
        "198.17.255.255", "198.20.0.0",     "198.51.99.255",   "198.51.101.0",
        "203.0.112.255",  "203.0.114.0",    "223.255.255.255",
    };
    for (outside) |a| try expectSpecial(a, false, "edge");
}

// ---------------------------------------------------------------------------
// Cross-implementation golden: CPython `ipaddress` `is_global`.
// Generated 2026-12-14 with Python 3.15.0 (`python3 -I ipglobal.py <addr>…`,
// printing `ipaddress.ip_address(a).is_global`). Every address CPython calls
// not global must be refused. Every address it calls global must be allowed,
// except the ones listed in `stricter_than_cpython` with the reason.
// ---------------------------------------------------------------------------

const cpython_special = [_][]const u8{
    "0.0.0.0",         "0.255.255.255",   "10.0.0.0",         "10.255.255.255",
    "100.64.0.0",      "100.127.255.255", "127.0.0.0",        "127.255.255.255",
    "169.254.0.0",     "169.254.169.254", "169.254.255.255",  "172.16.0.0",
    "172.31.255.255",  "192.0.0.0",       "192.0.0.8",        "192.0.0.170",
    "192.0.0.255",     "192.0.2.0",       "192.0.2.255",      "192.168.0.0",
    "192.168.255.255", "198.18.0.0",      "198.19.255.255",   "198.51.100.0",
    "198.51.100.255",  "203.0.113.0",     "203.0.113.255",    "240.0.0.0",
    "255.255.255.255", "::",              "::1",              "::ffff:127.0.0.1",
    "::ffff:10.0.0.1", "64:ff9b:1::",     "64:ff9b:1:ffff:ffff:ffff:ffff:ffff",
    "100::",           "100::ffff:ffff:ffff:ffff",           "2001::",
    "2001:1::3",       "2001:2::",        "2001:10::",        "2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff",
    "2001:db8::",      "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff",
    "2002:808:808::",  "2002:a00:1::",    "2002:7f00:1::",    "3fff::",
    "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff",                "fc00::",
    "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",               "fe80::",
    "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
};

const cpython_global = [_][]const u8{
    "1.0.0.0",         "9.255.255.255",   "11.0.0.0",         "100.63.255.255",
    "100.128.0.0",     "126.255.255.255", "128.0.0.0",        "169.253.255.255",
    "169.255.0.0",     "172.15.255.255",  "172.32.0.0",       "191.255.255.255",
    "192.0.1.0",       "192.0.3.0",       "192.31.196.1",     "192.52.193.1",
    "192.167.255.255", "192.169.0.0",     "192.175.48.1",     "198.17.255.255",
    "198.20.0.0",      "198.51.99.255",   "198.51.101.0",     "203.0.112.255",
    "203.0.114.0",     "223.255.255.255", "8.8.8.8",          "1.1.1.1",
    "9.9.9.9",         "::ffff:8.8.8.8",  "64:ff9b::808:808", "2001:200::",
    "2620:4f:8000::",  "4000::",          "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
    "2001:4860:4860::8888",               "2606:4700:4700::1111",
    "2620:fe::fe",
};

/// CPython calls these global; this library refuses them, for the reason given.
const stricter_than_cpython = [_][2][]const u8{
    .{ "192.0.0.9", "inside 192.0.0.0/24, IANA False parent" },
    .{ "192.0.0.10", "inside 192.0.0.0/24, IANA False parent" },
    .{ "192.88.99.0", "deprecated 6to4 relay anycast, RFC 7526" },
    .{ "192.88.99.255", "deprecated 6to4 relay anycast, RFC 7526" },
    .{ "224.0.0.0", "multicast, RFC 5771: never a unicast HTTP peer" },
    .{ "239.255.255.255", "multicast, RFC 5771" },
    .{ "::2", "deprecated IPv4-compatible ::/96, RFC 4291 §2.5.5.1" },
    .{ "64:ff9b::a00:1", "NAT64 of private 10.0.0.1" },
    .{ "100:0:0:1::", "Dummy IPv6 Prefix, IANA False, RFC 9780" },
    .{ "2001:1::1", "inside 2001::/23, IANA False parent" },
    .{ "2001:1::2", "inside 2001::/23, IANA False parent" },
    .{ "2001:3::", "inside 2001::/23, IANA False parent" },
    .{ "2001:4:112::", "inside 2001::/23, IANA False parent" },
    .{ "2001:20::", "inside 2001::/23, IANA False parent" },
    .{ "2001:30::", "inside 2001::/23, IANA False parent" },
    .{ "5f00::", "SRv6 SIDs, IANA False, RFC 9602" },
    .{ "4000::", "outside 2000::/3 global unicast, unassigned" },
    .{ "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "outside 2000::/3 global unicast, unassigned" },
    .{ "fe00::", "outside 2000::/3 global unicast, unassigned" },
    .{ "fec0::", "site-local, deprecated, RFC 3879" },
    .{ "ff00::", "multicast, RFC 4291" },
    .{ "ff02::1", "multicast, RFC 4291" },
};

test "CPython ipaddress golden: every non-global address is refused" {
    for (cpython_special) |a| try expectSpecial(a, true, "CPython is_global=False");
}

test "CPython ipaddress golden: global addresses are allowed, deviations are the listed stricter ones" {
    outer: for (cpython_global) |a| {
        for (stricter_than_cpython) |row| {
            if (std.mem.eql(u8, row[0], a)) {
                try expectSpecial(a, true, row[1]);
                continue :outer;
            }
        }
        try expectSpecial(a, false, "CPython is_global=True");
    }
    for (stricter_than_cpython) |row| try expectSpecial(row[0], true, row[1]);
}

// ---------------------------------------------------------------------------
// WHATWG URL Standard §3.5 IPv4 parser (https://url.spec.whatwg.org/,
// fetched 2026-12-14): the examples the standard itself gives for numeric
// hosts, with its stated results.
// ---------------------------------------------------------------------------

test "WHATWG URL IPv4 parser: the standard's own numeric-host examples" {
    const Case = struct { host: []const u8, want: ?[4]u8 };
    const cases = [_]Case{
        .{ .host = "0", .want = .{ 0, 0, 0, 0 } }, // host-parser table: 0 → 0.0.0.0
        .{ .host = "0xffffffff", .want = .{ 255, 255, 255, 255 } }, // → 255.255.255.255
        .{ .host = "09", .want = null }, // → failure
        .{ .host = "127.0.0.1.", .want = .{ 127, 0, 0, 1 } }, // IPv4-empty-part, not a failure
        .{ .host = "1.2.3", .want = .{ 1, 2, 0, 3 } }, // IPv4-too-few-parts, not a failure
        .{ .host = "1.2.3.4.5", .want = null }, // IPv4-too-many-parts, failure
        .{ .host = "127.0.0x0.1", .want = .{ 127, 0, 0, 1 } }, // IPv4-non-decimal-part, not a failure
        .{ .host = "255.255.4000.1", .want = null }, // IPv4-out-of-range-part, failure
        .{ .host = "test.42", .want = null }, // IPv4-non-numeric-part
    };
    for (cases) |c| {
        const got = net_policy.parseIp4Whatwg(c.host);
        if (c.want) |w| {
            const g = got orelse {
                std.debug.print("FAIL WHATWG IPv4 {s}: expected {any}, got failure\n", .{ c.host, w });
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqual(w, g);
        } else if (got) |g| {
            std.debug.print("FAIL WHATWG IPv4 {s}: expected failure, got {any}\n", .{ c.host, g });
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------
// findings.md H4: the bypass table the red-team audit listed against the old
// prefix matcher. Every row must now be refused at URL level.
// ---------------------------------------------------------------------------

test "H4 bypass table: every listed SSRF bypass is refused" {
    const bypasses = [_][]const u8{
        "http://localhost./",
        "http://LOCALHOST/",
        "http://127.1/",
        "http://127.0.1/",
        "http://0x7f.1/",
        "http://0x7f.0.0.1/",
        "http://2130706433/", // 127.0.0.1 as one number
        "http://017700000001/", // 127.0.0.1 in octal
        "http://0177.0.0.1/",
        "http://%31%32%37.0.0.1/", // percent-encoded 127.0.0.1
        "http://[::ffff:127.0.0.1]/",
        "http://[::ffff:7f00:1]/",
        "http://[fe80::1%25eth0]/",
        "http://[fc00::1]/",
        "http://[fd12:3456::1]/",
        "http://100.64.0.1/",
        "http://metadata.google.internal./",
        "http://foo.localhost/",
        "http://printer.local/",
        "http://router.home.arpa/",
        "http://intranet/",
        "http://[::]/",
        "http://[2002:7f00:1::]/", // 6to4 of 127.0.0.1
        "http://[64:ff9b::a9fe:a9fe]/", // NAT64 of 169.254.169.254
        "file:///etc/passwd",
        "http:///no-host",
    };
    for (bypasses) |url| {
        std.testing.expect(isPrivateRedirect(url)) catch |err| {
            std.debug.print("FAIL: H4 bypass not refused: {s}\n", .{url});
            return err;
        };
    }
}

test "H4: public names and global literals stay allowed" {
    const public = [_][]const u8{
        "https://api.anthropic.com/v1/messages",
        "https://generativelanguage.googleapis.com/v1beta/models",
        "https://8.8.8.8/",
        "https://[2606:4700:4700::1111]/",
        "HTTPS://Example.COM./path",
    };
    for (public) |url| {
        std.testing.expect(!isPrivateRedirect(url)) catch |err| {
            std.debug.print("FAIL: public URL refused: {s}\n", .{url});
            return err;
        };
    }
}

test "resolveGlobal refuses names that resolve to special-purpose addresses" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    // RFC 6761 §6.3: localhost resolves to loopback; refused by resolution
    // even when called below the string-level check.
    try std.testing.expectError(error.SsrfBlocked, net_policy.resolveGlobal(io, "localhost", 80));
    try std.testing.expectError(error.SsrfBlocked, net_policy.resolveGlobal(io, "127.0.0.1", 80));
    try std.testing.expectError(error.SsrfBlocked, net_policy.resolveGlobal(io, "0x7f.1", 80));
    const ok = try net_policy.resolveGlobal(io, "8.8.8.8", 443);
    try std.testing.expectEqual([4]u8{ 8, 8, 8, 8 }, ok.ip4.bytes);
}
