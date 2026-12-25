#!/usr/bin/env python3
"""The auditor's mutations: each breaks one rule in the source and runs all tests.

    python3 -I tools/mutate_rules.py ~/.local/zig-0.17.0-p2/zig [--jobs N] [id...]

Works on copies in a temporary directory. Prints one line per mutation, with the number of red
tests and the first of them. Exit 1 if any mutation survived or did not compile.
"""
import argparse, concurrent.futures as cf, os, re, shutil, signal, subprocess, sys, tempfile, threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
C,E,I,H3,Q,F,T,P,M,R="connection endpoint cids h3 qpack frame transport_params packet h3_message recovery".split()
# id, file, what is there, what is put in its place
L=[
("keys-timer",C,"        k.prev_until = null;\n","        k.prev_until = 0;\n"),
("ack-timer",C,"                s.ack_at = null;\n",""),
("initial-token",C,"                if (c.role == .client and l.token.len > 0) return;\n",""),
("short-reset",C,"datagram.len >= 5 + 16 and","datagram.len >= 5 + 160 and"),
("cid-cancel",C,"if (x == .added and x.added.eql(&cid)) {","if (x == .added and x.added.eql(&cid) and x == .removed) {"),
("records-ack",C,"(!in_flight or d.unrecorded) and","d.unrecorded and"),
("records-path",C,"(!in_flight or d.unrecorded) and","!in_flight and"),
("idle-buffer",C,"        r.buf.releaseIdle(c.gpa, max_idle_buffer);\n",""),
("small-initial",C,"                if (which == .initial and c.role == .server and datagram_len < packet.min_initial_datagram) return;\n",""),
("scid-change",C,"                if (settled and !c.remote_cids.list[0].cid.eql(&l.scid) and c.remote_cids.list[0].seq == 0) return;\n","                _ = settled;\n"),
("early-1rtt",C,"        if (which == .application and !c.complete) return;\n",""),
("tp-initial-scid",C,"        if (!scid.eql(&c.remote_cids.list[0].cid)) return error.TransportParameterError;\n","        _ = scid;\n"),
("integrity-limit",C,"            if (c.failed_opens >= c.keys.suite.integrityLimit()) return error.AeadLimitReached;\n",""),
("confidentiality-limit",C,"        if (c.keys.sealed >= limit) return error.AeadLimitReached;\n",""),
("forced-update",C,"@min(limit / 2, c.config.key_update_after)","c.config.key_update_after"),
("migrate-old",C,"and newest and !probing)","and (newest or eliciting) and !probing)"),
("migrate-probe",C,"and newest and !probing)","and newest)"),
("client-follows",C,"(c.role == .client or !c.confirmed)","(!c.confirmed)"),
("early-migrate",C,"(c.role == .client or !c.confirmed)","(c.role == .client)"),
("path-budget",C,"else 3 * datagram_len,","else 300 * datagram_len,"),
("recv-floor",C,"if (pn < sp.recv_floor or sp.received.contains(pn)) return;","if (sp.received.contains(pn)) return;"),
("path-return",C,"            c.path = c.old_path orelse return c.finish(.{ .reason = .no_viable_path });","            if (c.old_path == null) return c.finish(.{ .reason = .no_viable_path });"),
("migrate-cid",C,"        try c.remote_cids.rotate();\n",""),
("closing-rate",C,"if (std.math.isPowerOfTwo(c.closing_packets)) c.close_pending","if (c.closing_packets > 0) c.close_pending"),
("peer-idle",C,"@min(ms, c.peer.max_idle_timeout)","ms"),
("close-leak",C,"            } else if (f.frame_type == null) {","            } else if (f.frame_type == null and f.code == 0xffff_ffff) {"),
("expand-client",C,"d.which == .initial and (d.eliciting or c.role == .client)","d.which == .initial and d.eliciting and c.role == .server"),
("expand-server",C,"d.which == .initial and (d.eliciting or c.role == .client)","d.which == .initial and c.role == .client"),
("drop-initial-client",C,"if (d.which == .handshake) c.discardSpace(.initial);","if (d.which == .handshake and c.failed_opens > 1 << 60) c.discardSpace(.initial);"),
("retry-twice",C,"if (c.role != .client or c.got_packet or c.retry_scid != null) return;\n        if (r.scid","if (c.role != .client or c.got_packet) return;\n        if (r.scid"),
("retry-late",C,"if (c.role != .client or c.got_packet or c.retry_scid != null) return;\n        if (r.scid","if (c.role != .client or c.retry_scid != null) return;\n        if (r.scid"),
("vn-late",C,"if (c.role != .client or c.got_packet or c.retry_scid != null) return;\n        if (vn","if (c.role != .client or c.retry_scid != null) return;\n        if (vn"),
("backoff",R,"return base << @intCast(@min(count, max_pto_shift));","return base << @intCast(@min(count, max_pto_shift) & 0);"),
("reset-credit",C,"        c.giveCredit(final_size - r.buf.base);\n",""),
("stop-credit",C,"            c.giveCredit(r.highest - r.buf.base);\n",""),
("unwanted-credit",C,"            c.giveCredit(r.highest - before);\n            return c.maybeRemove(s);\n        }\n        const had","            _ = before;\n            return c.maybeRemove(s);\n        }\n        const had"),
("coalesced-cid",C,"                if (!d.eql(&dcid)) continue;\n","                _ = d;\n"),
("path-expand",C,"            c.path.challenge_pending = false;\n            d.expand = true;","            c.path.challenge_pending = false;"),
("ack-delay-cap",C,"if (c.confirmed) delay = @min(delay, max);","if (c.confirmed) delay = @min(delay, max *| 1000);"),
("pto-app-early",C,"            if (which == .application and !c.confirmed) continue;\n",""),
("dcid-short",E,"or l.dcid.len < 8) return;","or l.dcid.len < 1) return;"),
("accept-small",E,"if (datagram.len < packet.min_initial_datagram or l.dcid","if (l.dcid"),
("accept-unauth",E,"        if (!authentic(&l, datagram)) return;\n",""),
("vn-small",E,"if (datagram.len >= packet.min_initial_datagram) e.sendV","if (datagram.len > 0) e.sendV"),
("token-port",E,"        std.mem.writeInt(u16, ad[16..18], from.port, .big);","        std.mem.writeInt(u16, ad[16..18], from.port & 0, .big);"),
("token-scid",E,"        ad[19..].* = retry_scid.buf;","        ad[19..].* = @splat(0);"),
("max-conns",E,"e.list.items.len >= e.o.max_connections","e.list.items.len > e.o.max_connections"),
("reset-used",I," and e.used) hit"," and (e.used or true)) hit"),
("retire-unsent",I,"            if (!e.sent) return error.ProtocolViolation;\n",""),
("retire-future",I,"        if (seq >= l.next_seq) return error.ProtocolViolation;\n",""),
("retire-prior",I,"if (f.retire_prior_to > r.floor) {","if (f.retire_prior_to > r.floor and f.seq > 1 << 40) {"),
("below-floor",I,"        if (f.seq < r.floor) return r.queueRetire(f.seq);\n",""),
("cid-token",I,"if (!same_cid or !same_token)","if (!same_cid and !same_token)"),
("zero-cid",I,"        if (r.current().len == 0) return error.ProtocolViolation;\n",""),
("owed-retire",I,"        if (r.retiring_len == max_retiring) return error.ConnectionIdLimitError;\n","        if (r.retiring_len == max_retiring) return;\n"),
("h3-cancel",H3,"        if (!r.recv_over) try h.cancelSections(r.id);\n",""),
("h3-tunnel",H3," or r.checker.tunnel) return",") return"),
("h3-goaway-new",H3,"if (h.our_goaway) |limit| if (id >= limit) {","if (h.our_goaway) |limit| if (id >= limit and limit > 1 << 40) {"),
("h3-goaway-id",H3,"                if (h.isClient() and id % 4 != 0) return error.IdError;\n",""),
("h3-blocked",H3,"                if (h.blocked >= h.config.qpack_blocked_streams) return error.QpackDecompressionFailed;\n",""),
("h3-push-client",H3,"return if (h.isClient()) error.IdError else error.StreamCreation","return error.StreamCreation"),
("h3-server-bidi",H3,"                        if (h.isClient()) return error.StreamCreation;\n",""),
("h3-peer-max",H3,"        if (total > h.peer_max_section) return error.FieldsTooLarge;\n","        if (total == h.peer_max_section) return error.FieldsTooLarge;\n"),
("h3-gone2",H3,"if (more and r.unsent.items.len == 0) {","if (r.unsent.items.len == 0 and !r.fin) {_ = more;"),
("h3-second-control",H3,"                    if (h.have_peer.contains(p.kind)) return error.StreamCreation;\n",""),
("h3-oom",H3,"        if (e == error.OutOfMemory) h.fail(error.OutOfMemory);\n","        if (e == error.OutOfMemory and h.failed) h.fail(error.OutOfMemory);\n"),
("h3-stopped-critical",H3,"                    if (s.id == x.id) return error.ClosedCriticalStream;\n","                    if (s.id == x.id) return;\n"),
("tunnel-length",M,"if (c.tunnel) null else p.content_length","p.content_length"),
("target",M,"if (b <= ' ' or b == 0x7f) return error.Malformed;\n}\n\nfn requestHead","if (b < ' ' or b == 0x7f) return error.Malformed;\n}\n\nfn requestHead"),
("userhost2",M,"            if (p.host != null) return error.Malformed;\n",""),
("q-ric-zero",Q,"        if (required == 0) return error.Malformed;\n",""),
("q-full",Q,"        if (encoded > full) return error.Malformed;\n",""),
("q-base",Q,"        if (negative and required <= delta) return error.Malformed;\n        const base = if (negative) required - delta - 1 else","        const base = if (negative) required -| delta -| 1 else"),
("q-wrap",Q,"            if (required <= full) return error.Malformed;\n",""),
("q-static",Q,"                    if (index >= static_table.len) return error.Malformed;\n",""),
("q-outstanding",Q,"and e.outstanding.items.len < max_outstanding;","and e.outstanding.items.len < max_outstanding * 1000;"),
("q-inc-zero",Q,"if (more == 0 or more >","if (more >"),
("q-int-long",Q,"            if (v >= 1 << 62) return error.Malformed;\n",""),
("f-crypto-end",F,"                if (offset + data.len > wire.max_varint) return error.FrameEncodingError;\n                return .{ .crypto","                return .{ .crypto"),
("f-token-empty",F,"                if (token.len == 0) return error.FrameEncodingError;\n",""),
("f-cid-len",F,"if (len < 1 or len > packet.max_cid_len)","if (len > packet.max_cid_len)"),
("f-count",F,"    if (n > max_streams_limit) return error.FrameEncodingError;\n",""),
("tp-ackdelay",T,"if (p.max_ack_delay >= 1 << 14)","if (p.max_ack_delay > 1 << 14)"),
("tp-cidlimit",T,"                    if (p.active_connection_id_limit < 2) return error.TransportParameterError;\n",""),
("tp-udp",T,"if (p.max_udp_payload_size < 1200)","if (p.max_udp_payload_size < 1199)"),
("tp-token",T,"    if (body.len != 16) return error.TransportParameterError;\n","    if (body.len < 16) return error.TransportParameterError;\n"),
("tp-trailing",T,"    const v = try r.varint();\n    if (!r.atEnd()) return error.TransportParameterError;\n","    const v = try r.varint();\n"),
("p-retry-empty",P,"if (body.len <= retry_tag_len)","if (body.len < retry_tag_len)"),
("persist-first",R,"    if (oldest <= first) return false;\n","    _ = first;\n"),
("app-limited",R,"if (app_limited or c.inRecovery(sent_at)) return;","_ = app_limited;\n        if (c.inRecovery(sent_at)) return;"),
("lost-threshold",R,"pub const packet_threshold = 3;","pub const packet_threshold = 1;"),
("goaway-oom",H3,"            h.fail(e);\n            return if (e == error.OutOfMemory) error.OutOfMemory else error.Closed;","            return if (e == error.OutOfMemory) error.OutOfMemory else error.Closed;"),
("request-oom",H3,"catch return h.sendFailed(error.OutOfMemory);","catch return error.OutOfMemory;"),
("ack-range",F,"if (len > largest) return error.FrameEncodingError;","if (len > largest + 1) return error.FrameEncodingError;"),
("reset-size",E,"const len = @min(received - 1, 43);","const len = @min(received, 43);"),
("read-after-fail",H3,"        if (h.failed) return 0;\n",""),
("leave-path",C,"            r.budget = @min(r.budget, c.path.allowance());","            r.budget = r.budget;"),
]


lock, free = threading.Lock(), []


def run(zig, m):
    name, file, old, new = m
    with lock:
        slot = free.pop()
    path = os.path.join(slot, "zig_quic", "src", file + ".zig")
    original = open(path, encoding="utf-8").read()
    try:
        if original.count(old) != 1:
            return name, "INVALID: found %d times" % original.count(old)
        with open(path, "w", encoding="utf-8") as f:
            f.write(original.replace(old, new))
        for step in ("test-codec", "test-network"):
            p = subprocess.Popen([zig, "build", step, "-j1", "--cache-dir", os.path.join(slot, "cache")], cwd=os.path.join(slot, "zig_quic"),
                                 stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, start_new_session=True)
            try:
                out = p.communicate(timeout=400)[1]
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL)
                p.wait()
                return name, "red (never ends)"
            if p.returncode != 0:
                tests = re.findall(r"error: '([^\n]*?)' (?:failed|terminated|leaked|timed|crashed)", out)
                if tests:
                    return name, "red %d: %s" % (len(tests), tests[0].split(".test.")[-1])
                errors = re.findall(r"src/\S+: error: .*", out)
                return name, "INVALID: " + (errors[0] if errors else out[-300:])
        return name, "SURVIVED"
    finally:
        with open(path, "w", encoding="utf-8") as f:
            f.write(original)
        with lock:
            free.append(slot)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("zig")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("only", nargs="*")
    a = ap.parse_args()
    chosen = [m for m in L if not a.only or m[0] in a.only]
    bad = 0
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        for i in range(a.jobs):
            for lib in ("zig_quic", "zig_tls", "zig_http2"):
                shutil.copytree(os.path.join(HERE, "..", lib), os.path.join(tmp, str(i), lib), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
            free.append(os.path.join(tmp, str(i)))
        with cf.ThreadPoolExecutor(a.jobs) as ex:
            for f in cf.as_completed([ex.submit(run, a.zig, m) for m in chosen]):
                name, result = f.result()
                bad += not result.startswith("red")
                print("%-22s %s" % (name, result), flush=True)
    print("%d mutations, %d red" % (len(chosen), len(chosen) - bad))
    sys.exit(1 if bad else 0)


main()
