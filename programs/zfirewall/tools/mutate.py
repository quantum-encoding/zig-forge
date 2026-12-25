#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> [mutation-id ...]

Works on four copies of this directory in a temporary place, never on the tree itself. Each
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
WORKERS = 4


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
    m("tcp-stale-data", "a stale answer may carry data", "tcp.zig", "if (me.phase != .silent or seg.len != 0 or seg.flags.fin)", "if (me.phase != .silent)"),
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
    m("frag-share", "inbound datagrams may take every slot", "fragments.zig", "self.slots.len - self.slots.len / 4", "self.slots.len"),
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
