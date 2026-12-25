#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> [mutation-id ...]

Works on two copies of this directory in a temporary place, never on the tree itself. Each
mutation replaces one exact snippet (it must occur exactly once), runs `zig build test`, and
collects the names of the tests that failed. A mutation that does not compile is reported as
such, not as caught. Prints a Markdown table for MUTATIONS.md; exit 1 if any was not caught.
"""
import concurrent.futures
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = int(os.environ.get("WORKERS", "2"))


def m(id, what, file, find, replace):
    return {"id": id, "what": what, "file": "src/" + file, "find": find, "replace": replace}


MUTATIONS = [
    # packets
    m("ip-checksum", "a wrong IPv4 header checksum is accepted", "packet.zig", "if (sum(data[0..header_len], 0) != 0xFFFF)", "if (false)"),
    m("ip-total-below-header", "a total length shorter than the header is accepted", "packet.zig", "if (header_len < 20 or total_len < header_len)", "if (header_len < 20)"),
    m("ip-source-route", "source routing is accepted", "packet.zig", "if (kind == 131 or kind == 137) return .source_route;", ""),
    m("l4-checksum-tcp", "a wrong TCP checksum is accepted", "packet.zig", "if (verify and transportSum(&p, body) != 0xFFFF) return .{ .bad = .bad_l4_checksum };\n            const flags", "const flags"),
    m("l4-checksum-pseudo", "the pseudo header leaves out the protocol", "packet.zig", "sum(p.dst.bytes[0..n], 0) + p.protocol +", "sum(p.dst.bytes[0..n], 0) +"),
    m("udp6-zero-checksum", "UDP over IPv6 may omit its checksum", "packet.zig", "if (p.family == .v6) return .{ .bad = .bad_l4_checksum };", ""),
    m("udp-length", "a UDP length past the packet's end is accepted", "packet.zig", "if (len < 8 or (whole and len > body.len))", "if (len < 8 or (whole and len > body.len + 8))"),
    m("tcp-flags", "any flag combination is accepted", "packet.zig", "if (!flags.sane()) return .{ .bad = .bad_tcp_flags };", ""),
    m("hbh-first", "hop-by-hop options may come later", "packet.zig", "if (count != 0) return .{ .bad = .bad_extension_header };", ""),
    m("routing-segments", "a routing header with segments left is accepted", "packet.zig", "if (body[at + 3] != 0) return .{ .bad = .source_route };", ""),
    m("ah-length", "the AH length is counted like the others", "packet.zig", "len = (@as(usize, body[at + 1]) + 2) * 4;", "len = (@as(usize, body[at + 1]) + 1) * 8;"),
    m("fragment-offset-units", "IPv4 fragment offsets are in bytes", "packet.zig", "@as(u32, field & 0x1FFF) * 8", "@as(u32, field & 0x1FFF)"),
    m("quoted-short", "seven quoted bytes are enough", "packet.zig", "if (rest.len < 8) return null;\n    switch", "if (rest.len < 7) return null;\n    switch"),
    # the tracker
    m("tcp-begin-any", "any segment starts a connection", "tcp.zig", "if (!seg.flags.syn or seg.flags.ack) return null;", ""),
    m("tcp-window-upper", "nothing is too far ahead", "tcp.zig", "if (before(me.limit, seg.seq) or before(me.limit +% 1, end)) return .{ .drop = .tcp_window };", ""),
    m("tcp-window-lower", "nothing is too old", "tcp.zig", "if (before(end, me.end -% peer.window -% 1)) return .{ .drop = .tcp_window };", ""),
    m("tcp-ack-unsent", "acknowledging unsent data is fine", "tcp.zig", "if (before(peer.end, seg.ack) or before(seg.ack,", "if (before(seg.ack,"),
    m("tcp-ack-old", "acknowledgements may be any age", "tcp.zig", " or before(seg.ack, peer.acked -% me.window)) return", ") return"),
    m("tcp-rst-inexact", "a RST anywhere in the window ends the connection", "tcp.zig", "if (seg.seq == me.acked or seg.seq == me.end) {", "if (!before(seg.seq, me.acked) and !before(me.limit, seg.seq)) {"),
    m("tcp-rst-window", "a RST outside the window passes", "tcp.zig", "if (before(seg.seq, me.acked) or before(me.limit, seg.seq)) return .{ .drop = .tcp_window };", ""),
    m("tcp-rst-syn-sent", "a RST need not acknowledge the SYN", "tcp.zig", "if (!seg.flags.ack or !answers(peer, seg)) return .{ .drop = .tcp_window };", ""),
    m("tcp-synack-ack", "a SYN,ACK may acknowledge anything", "tcp.zig", "    if (!answers(peer, seg)) return stale(c, me, seg);\n    if (me.phase == .silent or", "    if (me.phase == .silent or"),
    m("tcp-stale-data", "a stale answer may carry data", "tcp.zig", "if (c.reset or me.phase != .silent or seg.len != 0 or seg.flags.fin)", "if (me.phase != .silent)"),
    m("tcp-scale-one-side", "one side's window scale is enough", "tcp.zig", "if (!me.offers_scale or !peer.offers_scale) {", "if (!me.offers_scale and !peer.offers_scale) {"),
    m("tcp-responder-syn", "the answering side may send a new SYN", "tcp.zig", "if (me != &c.sides[0]) return .{ .drop = .tcp_state };", ""),
    m("tcp-simultaneous-open", "the second SYN,ACK of a simultaneous open is a repeat", "tcp.zig", "if (settled and peer.phase != .syn_sent)", "if (settled)"),
    m("tcp-fin", "a FIN is not noticed", "tcp.zig", "if (seg.flags.fin and !me.fin) {", "if (false) {"),
    m("tcp-wrap", "sequence numbers compare without wrapping", "tcp.zig", "return @as(i32, @bitCast(a -% b)) < 0;", "return a < b;"),
    m("tcp-extend", "a fragmented segment ends at its first fragment", "tcp.zig", "    me.end = later(me.end, end);\n    if (me.fin and", "    if (me.fin and"),
    # the connection table
    m("ct-inbound-share", "inbound connections may fill the table", "conntrack.zig", "return d == .in and self.count", "return false and d == .in and self.count"),
    m("ct-evict-out", "inbound floods evict outbound connections", "conntrack.zig", "        if (d == .in) return null;\n", "        _ = d;\n"),
    m("ct-evict-established", "established TCP can be evicted", "conntrack.zig", ".established, .closing => false,", ".closing => false,\n            .established => true,"),
    m("ct-keep-place", "a repeated SYN goes to the back of the queue", "conntrack.zig", "if (keep_place) return;", "_ = keep_place;"),
    m("ct-expiry", "expired entries are still found", "conntrack.zig", "return if (e.expires > now) i else null;", "return if (e.expires > 0 *| now) i else null;"),
    m("ct-udp-replied", "an answered UDP exchange times out like an unanswered one", "conntrack.zig", "if (e.replied) tm.udp_replied else tm.udp_new", "tm.udp_new"),
    m("ct-explain-room", "explain forgets what insertion sweeps away", "conntrack.zig", "for (0..@min(insert_sweep, self.entries.len)) |i| {", "for (0..0) |i| {"),
    # fragments
    m("frag-overlap", "overlapping fragments pass", "fragments.zig", "if (!s.add(.{ .start = f.offset, .end = end })) return .overlap;", "_ = s.add(.{ .start = f.offset, .end = end });"),
    m("frag-duplicate", "a repeated fragment passes", "fragments.zig", "if (r.start <= f.offset and end <= r.end) return .duplicate;", "if (r.start <= f.offset and end <= r.end) return .pass;"),
    m("frag-condemned", "an overlap condemns only itself", "fragments.zig", "if (v == .overlap) s.condemned = true;", ""),
    m("frag-first", "later fragments pass before the first", "firewall.zig", "if (f.offset != 0) return .drop(.fragment_without_first);", "if (f.offset != 0) return .{ .verdict = .accept, .reason = .fragment_of_accepted };"),
    # the engine
    m("default-in", "the default is to let everything in", "table.zig", "        self.default_in = .drop;", "        self.default_in = .accept;"),
    m("commit-valid", "a damaged table is put in force", "firewall.zig", "if (!next.valid()) return error.Invalid;", ""),
    m("recheck", "new rules never apply to old connections", "firewall.zig", "if (e.generation >= self.floor) return null;", "if (e.generation >= 0) return null;"),
    m("direction", "a tracked packet may come from either side", "firewall.zig", "            if (meta.direction != if (from == 0) e.subject.direction else e.subject.direction.other())\n                return .{ .decision = .invalid(.wrong_direction) };\n", ""),
    m("icmp-error-target", "an ICMP error may go to someone else", "firewall.zig", "if (!q.src.eql(p.dst)) return none;", ""),
    m("icmp-reply-unasked", "echo replies nobody asked for reach the rules", "firewall.zig", ".icmp, .icmpv6 => if (from_b) return .{ .decision = .invalid(.icmp_unexpected) },", ""),
    m("limit-refill", "buckets refill twice as fast", "limit.zig", "b.level +| (now -| b.updated)", "b.level +| 2 *| (now -| b.updated)"),
    m("limit-source", "every IPv6 address is its own source", "limit.zig", "t.Prefix.init(a, 64).addr", "a"),
    m("limit-idle", "a refused source ages out", "limit.zig", "if (commit) slot.bucket = slot.bucket.refilled(l, now);", ""),
    m("explain-writes", "explain takes a token", "firewall.zig", "if (write) .take else .peek", "if (write or true) .take else .peek"),
    # the language
    m("lang-host-bits", "10.0.0.1/8 is taken for 10.0.0.0/8", "lang.zig", "if (!p.addr.eql(addr)) return c.failAt(.host_bits_set, at);", "_ = at;"),
    m("lang-negation", "! is read and forgotten", "lang.zig", "            try c.addPrefix(try c.prefix());\n        }\n        span.negated = negated;", "            try c.addPrefix(try c.prefix());\n        }\n        span.negated = negated and false;"),
    m("lang-leading-zero", "010.0.0.1 is an address", "lang.zig", " or (part.len > 1 and part[0] == '0')", ""),
    m("table-prefix", "a /17 matches like a /16", "types.zig", "(a.int() & mask(p.len)) == p.addr.int()", "((a.int() ^ p.addr.int()) & mask(p.len -| 1)) == 0"),
    # added by the audit of 25 Dec 2026
    m("addr-source", "any source address is accepted", "packet.zig", "    if (!p.src.mayBeSource() or !p.dst.mayBeDestination()) return .{ .bad = .bad_address };\n    const field", "    const field"),
    m("addr6-source", "any IPv6 source or destination is accepted", "packet.zig", "    if (!p.src.mayBeSource() or !p.dst.mayBeDestination()) return .{ .bad = .bad_address };\n    const chain", "    const chain"),
    m("addr-loopback", "127/8 may be on a link", "types.zig", ".v4 => a.bytes[0] == 127,", ".v4 => false,"),
    m("addr6-loopback", "::1 may be on a link", "types.zig", "a.int() == 1 or a.int() >> 32 == 0xFFFF", "a.int() >> 32 == 0xFFFF"),
    m("addr6-mapped", "::ffff:10.0.0.1 may be on a link", "types.zig", "a.int() == 1 or a.int() >> 32 == 0xFFFF", "a.int() == 1"),
    m("addr-broadcast", "255.255.255.255 may be a source", "types.zig", " or a.int() >> 96 == 0xFFFFFFFF", ""),
    m("addr6-scope", "multicast to scope 1 may be on a link", "types.zig", "a.bytes[1] & 0x0F > 1", "a.bytes[1] & 0x0F > 0"),
    m("addr-unspecified", "0.0.0.0 may be a destination", "types.zig", "return a.int() != 0 and !a.internal();", "return !a.internal();"),
    m("ip-options-length", "an option may reach past the header", "packet.zig", "        if (len < 2 or len > opts.len - i) return .bad_ip_option;", "        if (len < 2) return .bad_ip_option;"),
    m("ip-truncated", "an IPv4 packet may be shorter than it says", "packet.zig", "    if (data.len < total_len) return .{ .bad = .truncated };\n    if (sum(", "    if (data.len < header_len) return .{ .bad = .truncated };\n    if (sum("),
    m("frag-units", "a fragment before the last may have any length", "packet.zig", "    if (more and len % 8 != 0) return null;\n", ""),
    m("frag-ping-of-death", "a datagram may grow past 65535 octets", "packet.zig", "if (overhead + offset + len > 65535)", "if (overhead + offset + len > 65536)"),
    m("frag-empty", "a fragment may be empty", "packet.zig", "    if (len == 0) return null;\n", ""),
    m("ext-count", "nine extension headers are followed", "packet.zig", "count == max_extension_headers", "count == max_extension_headers + 1"),
    m("ext-two-fragments", "two fragment headers are accepted", "packet.zig", "if (seen_fragment) return .{ .bad = .bad_extension_header };", ""),
    m("ext-ah-align", "an AH of any length is accepted over IPv6", "packet.zig", "if (len % 8 != 0) return .{ .bad = .bad_extension_header };", ""),
    m("frag-split-tcp", "a first fragment may end inside the TCP options", "packet.zig", "            if (header_len > body.len) return short;", "            if (header_len > body.len) return .{ .ok = p };"),
    m("scale-cap", "a window scale above 14 is used as it is", "packet.zig", "return @min(opts[i + 2], 14);", "return @min(opts[i + 2], 15);"),
    m("icmp-cross", "ICMPv4 over IPv6 is read as ICMP", "packet.zig", "            if (p.family == .v6) return .{ .bad = .bad_l4_header };\n            if (body.len < 8)", "            if (body.len < 8)"),
    m("quoted-code", "a quoted query may have any code", "packet.zig", "            if (rest[1] != 0) return null;", ""),
    m("quoted-later-fragment", "a quoted later IPv4 fragment is read for ports", "packet.zig", "if (be16(body, 6) & 0x1FFF != 0) return null;", ""),
    m("quoted6-later-fragment", "a quoted later IPv6 fragment is read for ports", "packet.zig", "if (c.fragment) |f| if (f.offset != 0) return null;", ""),
    m("nd-hop-limit", "neighbour discovery may come from far away", "firewall.zig", "p.hop_limit != 255 or ", ""),
    m("nd-code", "neighbour discovery may have any code", "firewall.zig", "p.hop_limit != 255 or m.code != 0 or", "p.hop_limit != 255 or"),
    m("nd-fragment", "neighbour discovery may come in a fragment", "firewall.zig", " or p.fragment_header)", ")"),
    m("icmp-code", "a query may have any code", "firewall.zig", "if (m.code != 0) return .{ .decision = .invalid(.icmp_unexpected) };", ""),
    m("frag-syn", "a SYN may come in fragments", "firewall.zig", "(p.l4.tcp.flags.syn or p.l4.tcp.flags.rst)", "p.l4.tcp.flags.rst"),
    m("frag-rst", "a RST may come in fragments", "firewall.zig", "(p.l4.tcp.flags.syn or p.l4.tcp.flags.rst)", "p.l4.tcp.flags.syn"),
    m("related-direction", "an ICMP error may come from the side that is quoted", "firewall.zig", "        if (quoted_direction != meta.direction.other()) return .invalid(.wrong_direction);\n", "        _ = &quoted_direction;\n"),
    m("related-recheck", "an ICMP error about a connection the new rules refuse passes", "firewall.zig", "        if (self.refusedNow(i, meta.now, write, trace)) |d| return d;\n", "        if (i == 1 << 31) if (self.refusedNow(i, meta.now, write, trace)) |d| return d;\n"),
    m("same-endpoints", "a packet may come from its own destination", "firewall.zig", "        if (p.src.eql(p.dst) and p.sport == p.dport) return .{ .decision = .invalid(.same_endpoints) };\n", ""),
    m("not-configured", "without rules the empty table decides", "firewall.zig", "        if (self.generation == 0) return .drop(.not_configured);\n", ""),
    m("frag-serial", "the end of a fragmented segment is told to whoever has the slot", "firewall.zig", "if (e.used and e.serial == tl.serial)", "if (e.used)"),
    m("frag-evict", "a full fragment table refuses", "fragments.zig", "        if (oldest[@intFromEnum(t.Direction.in)]) |s| return s;\n        return if (d == .out) oldest[@intFromEnum(t.Direction.out)] else null;", "        _ = d;\n        return null;"),
    m("frag-evict-order", "the newest datagram gives way", "fragments.zig", "s.expires < o.*.?.expires", "s.expires > o.*.?.expires"),
    m("frag-evict-out", "an inbound datagram takes the place of an outbound one", "fragments.zig", "return if (d == .out) oldest[@intFromEnum(t.Direction.out)] else null;", "_ = d;\n        return oldest[@intFromEnum(t.Direction.out)];"),
    m("frag-two-ends", "a datagram may end twice", "fragments.zig", "if (s.total != null or last_end > end) return .overlap;", "if (last_end > end) return .overlap;"),
    m("frag-end-before", "a datagram may end before octets already seen", "fragments.zig", "if (s.total != null or last_end > end) return .overlap;", "if (s.total != null or last_end > end + 65536) return .overlap;"),
    m("frag-past-end", "fragments may lie past the end", "fragments.zig", " else if (s.total) |total| if (end >= total) return .overlap;", ""),
    m("frag-direction", "a fragment of an inbound datagram may go out", "fragments.zig", " and s.direction == d", " and (s.direction == d or now > 0 or s.used)"),
    m("frag-protocol", "IPv4 datagrams of two protocols share an identifier", "fragments.zig", "(p.family == .v6 or s.protocol == p.protocol) and", ""),
    m("limit-clock", "a clock that steps back wraps", "limit.zig", "b.level +| (now -| b.updated)", "b.level +| (now -% b.updated)"),
    m("commit-complete", "an unfinished table can be put in force", "table.zig", "        if (!self.complete) return false;\n", ""),
    m("lint-budget", "the search for unreachable rules has no end", "table.zig", "        work.* -|= 1;\n        return work.* != 0;", "        return work.* != 0;"),
    m("lint-negated", "a negated list covers what the list covers", "table.zig", "        if (b.len == 0 or a.negated or b.negated) return false;\n        for (self.portsOf(b))", "        if (b.len == 0) return false;\n        for (self.portsOf(b))"),
    m("lint-limit", "a rate limited rule hides later ones", "table.zig", "if (a.limit != null or a.direction != b.direction)", "if (a.direction != b.direction)"),
    m("match-interface", "a rule for one interface matches all", "table.zig", "        if (!r.iface.isAny() and !r.iface.eql(s.iface)) return .interface;\n", ""),
    m("match-direction", "a rule matches both ways", "table.zig", "        if (r.direction != s.direction) return .direction;\n", ""),
    m("port-range-end", "the last port of a range is left out", "types.zig", "p <= r.last", "p < r.last"),
    m("ct-key-protocol", "a UDP packet finds a connection of another protocol", "conntrack.zig", "return x.protocol == y.protocol and ", "return "),
    m("ct-timeout-udp", "an unanswered UDP packet is remembered as long as an answered one", "conntrack.zig", "else tm.udp_new", "else tm.udp_replied"),
    m("tcp-simultaneous-limit", "a SYN from both sides widens nothing", "tcp.zig", "        peer.limit = peer.end +% me.window;\n        return", "        return"),
    m("tcp-fin-sequence", "a FIN takes no sequence number", "tcp.zig", "seg.len +% @intFromBool(seg.flags.fin);\n    // Not", "seg.len;\n    // Not"),
    m("tcp-synack-repeat", "a second SYN,ACK may have another number", "tcp.zig", "if (settled and seg.seq != me.isn) return .{ .drop = .tcp_window };", ""),
    m("tcp-extend-window", "a fragmented segment may reach past the window", "tcp.zig", "    if (before(me.limit +% 1, end)) return null;\n    me.end", "    me.end"),
    m("tcp-stale-closed", "a stale answer passes after the attempt was refused", "tcp.zig", "c.reset or ", ""),
    m("frag-start-write", "explain takes a fragment slot", "firewall.zig", "if (write and r.decision.accepted()) {", "if (r.decision.accepted()) {"),
]


def suite(tree, zig):
    p = subprocess.Popen([zig, "build", "test", "-j1", "--cache-dir", tree + "-cache"], cwd=tree, start_new_session=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace")
    try:
        out = p.communicate(timeout=900)[0]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "timed out", [], ""
    tests = sorted({t.split(".test.")[-1] for t in re.findall(r"error: '(.+?)' (?:failed|terminated)", out)})
    if p.returncode == 0:
        return "survived", [], out
    if "compilation errors" in out:
        return "does not compile", [], out
    return ("red" if tests else "build failed"), tests, out


def main():
    zig = os.path.abspath(sys.argv[1])
    todo = [x for x in MUTATIONS if not sys.argv[2:] or x["id"] in sys.argv[2:]]
    for x in todo:
        n = open(os.path.join(HERE, x["file"]), encoding="utf-8").read().count(x["find"])
        if n != 1:
            sys.exit("%s: snippet occurs %d times in %s" % (x["id"], n, x["file"]))
    top = tempfile.mkdtemp(prefix="zfw-mutate-")
    trees = queue.Queue()
    for i in range(WORKERS):
        tree = os.path.join(top, str(i))
        shutil.copytree(HERE, tree, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        trees.put(tree)
    first = trees.get()
    verdict, _, out = suite(first, zig)
    trees.put(first)
    if verdict != "survived":
        sys.exit("the suite is not green before mutating\n" + out[-2000:])

    def one(x):
        tree = trees.get()
        path = os.path.join(tree, x["file"])
        with open(path, encoding="utf-8") as f:
            original = f.read()
        with open(path, "w", encoding="utf-8") as f:
            f.write(original.replace(x["find"], x["replace"]))
        try:
            r = suite(tree, zig)
        finally:
            with open(path, "w", encoding="utf-8") as f:
                f.write(original)
            trees.put(tree)
        if r[0] != "red":
            sys.stderr.write("%s: %s\n%s\n" % (x["id"], r[0], "\n".join(l for l in r[2].splitlines() if "error" in l)[:800]))
        return r

    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        results = list(pool.map(one, todo))
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    for x, (verdict, tests, _) in zip(todo, results):
        shown = "; ".join(tests[:3]) + ("; and %d more" % (len(tests) - 3) if len(tests) > 3 else "")
        print("| `%s`: %s | `%s` | %s | %d: %s |" % (
            x["id"], x["what"], x["file"], verdict if verdict == "red" else "**%s**" % verdict, len(tests), shown))
    caught = sum(r[0] == "red" for r in results)
    print("\n%d mutations, %d red" % (len(todo), caught))
    sys.exit(caught != len(todo))


main()
