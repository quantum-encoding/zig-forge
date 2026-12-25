#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [--cache DIR] [--jobs N] [mutation-id ...]

Run from a clean tree. Works on a copy of zig_quic, zig_tls and zig_http2 in a temporary
directory, so the tree itself is never changed. Each mutation replaces one exact snippet (it
must occur exactly once), runs the codec tests or the network tests named beside it, and
records which failed. One that
does not compile is reported as invalid, not as caught. Prints a Markdown table for
MUTATIONS.md; exit 1 if any mutation left the suite green or did not compile.
"""
import argparse, os, re, shutil, signal, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def m(id, tests, what, file, find, replace=""):
    return dict(id=id, tests=tests, what=what, file=os.path.normpath("src/" + file), find=find, replace=replace)


# All of the codec tests, or else the network tests whose name contains the text: whole
# connections are slow without optimisation and slow to build with it.
C = None
MUTATIONS = [
    # packets and protection
    m("fixed-bit", C, "a packet with the fixed bit clear is parsed", "packet.zig", "        if (first & 0x40 == 0) return error.InvalidPacket;\n        const dcid"
      , "        const dcid"),
    m("length-past-end", C, "a Length past the datagram is accepted", "packet.zig", "if (length > r.remaining() or length < min_protected_len)", "if (length < min_protected_len)"),
    m("sample-room", C, "a packet too short to be sampled is accepted", "packet.zig", "if (length > r.remaining() or length < min_protected_len)", "if (length > r.remaining())"),
    m("pn-window", C, "packet numbers are never recovered downwards", "packet.zig", "    if (candidate > expected + half and candidate >= win) return candidate - win;\n"),
    m("pn-len", C, "packet number length leaves no margin", "packet.zig", "if (unacked < 1 << 7) return 1;", "if (unacked < 1 << 8) return 1;"),
    m("hp-bits", C, "long headers are masked like short ones", "protection.zig", "return if (first & 0x80 != 0) 0x0f else 0x1f;", "return if (first & 0x80 != 0) 0x1f else 0x1f;"),
    m("nonce", C, "the packet number is not mixed into the nonce", "protection.zig", "for (n[4..], be) |*a, b| a.* ^= b;", "for (n[4..], be) |*a, b| a.* ^= b & 0;"),
    m("retry-tag", C, "the Retry integrity tag is not compared", "protection.zig", "return crypto.timing_safe.eql([tag_len]u8, want, retry[retry.len - tag_len ..][0..tag_len].*);", "return want.len == tag_len;"),
    m("ku-label", C, "key update uses the wrong label", "protection.zig", '"quic ku"', '"quic kv"'),
    # frames and parameters
    m("frame-type-shortest", C, "overlong frame types are accepted", "frame.zig", "        if (r.pos - start != wire.varintLen(t)) return error.ProtocolViolation;\n", "        _ = wire.varintLen(t);\n"),
    m("ack-underflow", C, "an ACK range may run below zero", "frame.zig", "    if (len > largest) return error.FrameEncodingError;\n    return .{ .smallest = largest - len,", "    return .{ .smallest = largest -| len,"),
    m("frame-space", C, "any frame is allowed in Initial packets", "frame.zig", "        if (!f.allowedIn(it.space)) return error.ProtocolViolation;\n"),
    m("cid-prior", C, "Retire Prior To may exceed the sequence number", "frame.zig", "                if (prior > seq) return error.FrameEncodingError;\n"),
    m("stream-offset", C, "stream data may pass 2^62-1", "frame.zig", "                if (offset + data.len > wire.max_varint) return error.FrameEncodingError;\n                return .{ .stream", "                return .{ .stream"),
    m("tp-duplicate", C, "a transport parameter may be repeated", "transport_params.zig", "            if (std.mem.findScalar(u64, seen[0..seen_len], id) != null) return error.TransportParameterError;\n"),
    m("tp-server-only", C, "a client may send server-only parameters", "transport_params.zig", "if (sender == .client) return error.TransportParameterError,", "if (sender == .client and id > 0x100) return error.TransportParameterError,"),
    # QPACK
    m("qpack-ric", C, "Required Insert Count is not unwrapped", "qpack.zig", "            required -= full;\n", "            required -= 0;\n"),
    m("qpack-capacity", C, "the peer sets any table capacity", "qpack.zig", "            if (capacity > d.max_capacity) return error.Malformed;\n"),
    m("qpack-evicted", C, "an entry above Required Insert Count may be used", "qpack.zig", "        if (index >= required) return error.Malformed;\n", "        _ = required;\n"),
    m("qpack-section-limit", C, "a field section may be any size", "qpack.zig", "            if (total > d.max_section) return error.SectionTooLarge;\n"),
    m("qpack-refs", C, "entries still referred to may be evicted", "qpack.zig", "if (x.refs > 0 or index >= e.known_received) return false;", "if (index >= e.known_received) return false;"),
    m("qpack-early-length", C, "an impossible string length is waited for", "qpack.zig", "        if (least > max) return error.Malformed;\n", "        if (least > max and max > 1 << 40) return error.Malformed;\n"),
    m("qpack-increment", C, "the peer may acknowledge inserts never made", "qpack.zig", "if (more == 0 or more > e.table.inserted - e.known_received) return error.Malformed;", "if (more == 0) return error.Malformed;"),
    # connection
    m("amplification", "at most three times", "an unvalidated client gets five times what it sent", "connection.zig", "return 3 * p.received -| p.sent;", "return 5 * p.received -| p.sent;"),
    m("token-address", "a Retry token from another", "a Retry token works from any address", "endpoint.zig", "        ad[0..16].* = from.ip;\n", "        ad[0..16].* = @splat(from.ip[0] & 0);\n"),
    m("token-age", "a Retry token from another", "a Retry token never expires", "endpoint.zig", "        if (now -| issued > e.o.retry_lifetime_ms * 1000) return null;\n", "        if (now < issued) return null;\n"),
    m("reset-smaller", "stateless resets are smaller", "a stateless reset may be as long as its cause", "endpoint.zig", "@min(received - 1, 43)", "@min(received, 43)"),
    m("reset-rate", "stateless resets are smaller", "stateless resets are not limited", "endpoint.zig", "        if (e.resets_left == 0) return;\n", "        if (e.resets_left == 0) e.resets_left = 1;\n"),
    m("reset-token", "a server that lost its state", "any unreadable packet counts as a stateless reset", "cids.zig", "if (std.crypto.timing_safe.eql(Token, t, tail) and e.used) hit = true;", "hit = hit or !std.crypto.timing_safe.eql(Token, t, tail) or true;"),
    m("vn-echo", "believes Version Negotiation", "Version Negotiation need not echo our IDs", "connection.zig", "        if (!std.mem.eql(u8, vn.scid, c.original_dcid.slice())) return;\n"),
    m("vn-downgrade", "believes Version Negotiation", "Version Negotiation listing version 1 is believed", "connection.zig", "        if (vn.contains(packet.version_1)) return;\n"),
    m("tp-odcid", "transport parameters that do not match", "original_destination_connection_id is not checked", "connection.zig", "            if (!odcid.eql(&c.original_dcid)) return error.TransportParameterError;\n", "            _ = odcid;\n"),
    m("tp-retry", "transport parameters that do not match", "retry_source_connection_id is not checked", "connection.zig", "            if ((p.retry_scid == null) != (c.retry_scid == null)) return error.TransportParameterError;\n"),
    m("duplicate-pn", "a repeated packet number", "a repeated packet is processed again", "connection.zig", "        if (pn < sp.recv_floor or sp.received.contains(pn)) return;\n"),
    m("reserved-bits", "reserved header bits", "reserved header bits are ignored", "connection.zig", "        if (u.first & reserved != 0) return error.ProtocolViolation;\n", "        if (u.first & reserved & 0 != 0) return error.ProtocolViolation;\n"),
    m("empty-payload", "every violation", "a packet without frames is accepted", "connection.zig", "        if (payload.len == 0) return error.ProtocolViolation;\n"),
    m("ack-unsent", "every violation", "ACK of a packet never sent is accepted", "connection.zig", "        if (a.largest >= sp.next_pn) return error.ProtocolViolation;\n"),
    m("ack-skipped", "packet number that was skipped", "ACK of a skipped packet number is accepted", "connection.zig", "if (r.smallest <= s and s <= r.largest) return error.ProtocolViolation;", "if (r.smallest <= s and s <= r.largest) break;"),
    m("double-update", "updating keys twice", "two key updates in a row are accepted", "connection.zig", "            if (c.keys.updates > 0 and c.keys.sealed == 0) return error.KeyUpdateError;\n"),
    m("stream-flow", "every violation", "a stream's flow control limit is not enforced", "connection.zig", "            if (end > r.max) return error.FlowControlError;\n"),
    m("conn-flow", "connection window is enforced", "the connection's flow control limit is not enforced", "connection.zig", "            if (c.data_received + more > c.data_advertised) return error.FlowControlError;\n"),
    m("final-size", "every violation", "data may pass the final size", "connection.zig", "if (end > f or (is_final and end != f)) return error.FinalSizeError;", "if (is_final and end != f) return error.FinalSizeError;"),
    m("stream-limit", "every violation", "the peer may open any number of streams", "connection.zig", "        if (index >= c.peer_may_open[d]) return error.StreamLimitError;\n", "        if (index >= c.peer_may_open[d] + 1000) return error.StreamLimitError;\n"),
    m("cid-limit", "every violation", "the peer may issue any number of connection IDs", "cids.zig", "        if (r.len == limit) return error.ConnectionIdLimitError;\n", "        if (r.len == limit) return;\n"),
    m("crypto-ahead", "every violation", "CRYPTO data is buffered without limit", "connection.zig", "        if (offset + data.len > sp.crypto_recv.base + max_crypto_ahead) return error.CryptoBufferExceeded;\n", "        if (offset + data.len > sp.crypto_recv.base + max_crypto_ahead) return;\n"),
    m("challenge-once", "address changes", "PATH_CHALLENGE is sent once only", "connection.zig", "            c.path.challenge_pending = true;\n            c.path.challenge_again", "            c.path.challenge_again"),
    m("path-response", "PATH_RESPONSE that does not echo", "any PATH_RESPONSE validates a path", "connection.zig", "if (c.path.validate_by != null and std.crypto.timing_safe.eql([8]u8, data, c.path.challenge)) {", "if (c.path.validate_by != null and data.len == 8) {"),
    m("no-probe", "tail loss is probed", "nothing is sent on a probe timeout", "connection.zig", "            c.onPto(p.which) catch |e| return c.fail(now, e);\n", "            c.pto_count += 1;\n"),
    m("cc-no-halve", "window halves", "congestion does not shrink the window", "recovery.zig", "c.ssthresh = c.window / 2;", "c.ssthresh = c.window;"),
    m("rtt-min", "round-trip time", "the peer's delay may push a sample below the minimum", "recovery.zig", "if (sample >= r.min + ack_delay) sample - ack_delay else sample", "sample -| ack_delay"),
    # the client's TLS, which is zig_tls's: that our own tests would notice too
    m("tls-finished", "TLS client: no changed", "the server's Finished is not checked", "../../zig_tls/src/client.zig", "        if (!want.eql(msg[4..])) return error.DecryptError;\n", "        _ = want;\n"),
    m("tls-cert-verify", "impostor with the server's certificate", "CertificateVerify is not checked", "../../zig_tls/src/client.zig", "        try hs.server_key.?.verifySignature(", "        if (scheme == 0) try hs.server_key.?.verifySignature("),
    m("tls-name", "cannot authenticate", "the server's name is not checked", "../../zig_tls/src/trust.zig", "            leaf.verifyHostName(server_name) catch return error.CertificateNameMismatch;\n", "            _ = leaf;\n"),
    m("tls-root", "cannot authenticate", "any chain is trusted", "../../zig_tls/src/trust.zig", "    return error.UnknownCa;\n}", "}"),
    m("tls-path-len", "an issuer that may not sign", "a chain may be deeper than its issuers allow", "../../zig_tls/src/trust.zig", "if (intermediates > max) return error.BadCertificate;", "{\n                _ = max;\n            }"),
    m("tls-alpn", "what EncryptedExtensions", "the server need not pick a protocol", "../../zig_tls/src/client.zig", "(quic or hs.config.require_alpn)) return", "(!quic and hs.config.require_alpn)) return"),
    # HTTP/3
    m("h3-settings-first", "connection errors", "the control stream may start with any frame", "h3.zig", "            if (t != frame_type.settings) return error.MissingSettings;\n"),
    m("h3-critical", "connection errors", "a critical stream may end", "h3.zig", "                        .control, .encoder, .decoder => error.ClosedCriticalStream,", "                        .control, .encoder, .decoder => {},"),
    m("h3-frame-cut", "connection errors", "a frame cut short by the end is ignored", "h3.zig", "                if (r.current != null and r.left > 0 or r.header.len > 0) return error.FrameError;\n"),
    m("h3-data-first", "connection errors", "DATA may come before HEADERS", "h3.zig", "                if (r.stage != .body) return error.FrameUnexpected;\n"),
    m("h3-body-event", "many datagrams", "a body is announced when no bytes are there", "h3.zig", "                        if (a.bytes > 0) {\n", "                        if (a.bytes >= 0) {\n"),
    m("h3-ghost", "not opened again", "a given-up stream still reports news", "connection.zig", "                if (s.recv.?.finished) continue;\n"),
    m("h3-goaway", "connection errors", "GOAWAY may go up", "h3.zig", "                if (h.peer_goaway) |old| if (id > old) return error.IdError;\n"),
    m("h3-upper", "malformed requests", "upper case field names are accepted", "h3_message.zig", "    for (f.name) |b| if (!isNameByte(b)) return error.Malformed;\n", "    for (f.name) |b| if (!isNameByte(std.ascii.toLower(b))) return error.Malformed;\n"),
    m("h3-value", "malformed requests", "CR, LF and NUL are accepted in values", "h3_message.zig", "    for (v) |b| if ((b < 0x20 and b != '\\t') or b == 0x7f) return error.Malformed;\n"),
    m("h3-connection", "malformed requests", "connection-specific fields are accepted", "h3_message.zig", "        if (std.mem.eql(u8, f.name, n)) return error.Malformed;\n", "        if (std.mem.eql(u8, f.name, n)) break;\n"),
    m("h3-length", "malformed requests", "content-length need not match the body", "h3_message.zig", "        if (c.content_length) |n| if (c.got != n) return error.Malformed;\n", "        if (c.content_length) |n| if (c.got > n) return error.Malformed;\n"),
    m("h3-host", "malformed requests", "host may differ from :authority", "h3_message.zig", "        if (authority != null and p.host != null and !std.mem.eql(u8, authority.?, p.host.?)) return error.Malformed;\n"),
]


def errors(out):
    """The lines worth reading: not the compiler's command line."""
    return "\n".join(l[:300] for l in out.split("\n") if "error:" in l and "failed command" not in l) or out[-500:]


def limited(cmd, cwd, seconds):
    """Run `cmd`; when it takes too long, stop it and the tests it started."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    try:
        return p.communicate(timeout=seconds)[0], p.returncode, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return p.communicate()[0], -1, True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("zig")
    ap.add_argument("--cache", default=None)
    ap.add_argument("--jobs", default="2")
    ap.add_argument("--check", action="store_true", help="only check that every snippet occurs once")
    ap.add_argument("only", nargs="*")
    a = ap.parse_args()
    for x in MUTATIONS:
        n = open(os.path.join(HERE, x["file"]), encoding="utf-8").read().count(x["find"])
        if n != 1:
            sys.exit("%s: snippet occurs %d times in %s" % (x["id"], n, x["file"]))
    if a.check:
        print("%d mutations, every snippet found once" % len(MUTATIONS))
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        for name in ("zig_quic", "zig_tls", "zig_http2"):
            shutil.copytree(os.path.join(HERE, "..", name), os.path.join(tmp, name), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        root = os.path.join(tmp, "zig_quic")
        cache = a.cache or os.path.join(tmp, "cache")

        def suite(tests):
            cmd = [a.zig, "build", "-j" + a.jobs, "--cache-dir", cache]
            cmd += ["test-codec"] if tests is None else ["test-network", "-Dplain-build", "-Dtest-filter=" + tests]
            out, rc, hung = limited(cmd, root, 600)
            tests = sorted(set(re.findall(r"error: '(.+?)' (?:failed|terminated|leaked)", out)))
            return out, rc, ["(never ends)"] if hung else tests

        # Every test named above must exist and pass before anything is broken.
        for t in sorted({x["tests"] or "" for x in MUTATIONS if not a.only or x["id"] in a.only}):
            out, rc, tests = suite(t or None)
            if rc != 0:
                sys.exit("not green before mutating (%s):\n%s" % (t or "codec", errors(out)))
        rows, bad = [], 0
        for x in MUTATIONS:
            if a.only and x["id"] not in a.only:
                continue
            path = os.path.join(root, x["file"])
            original = open(path, encoding="utf-8").read()
            with open(path, "w", encoding="utf-8") as f:
                f.write(original.replace(x["find"], x["replace"]))
            out, rc, tests = suite(x["tests"])
            with open(path, "w", encoding="utf-8") as f:
                f.write(original)
            verdict = "red" if rc != 0 and tests else "**does not compile**" if rc != 0 else "**survived**"
            bad += verdict != "red"
            names = [t.split(".test.")[-1] for t in tests]
            print("%s: %s; %d tests" % (x["id"], verdict, len(names)), file=sys.stderr, flush=True)
            if verdict != "red":
                print(errors(out), file=sys.stderr)
            shown = "; ".join(names[:3]) + ("; and %d more" % (len(names) - 3) if len(names) > 3 else "")
            rows.append("| `%s`: %s | `%s` | %s | %d: %s |" % (x["id"], x["what"], x["file"], verdict, len(names), shown))
        print("| mutation | file | result | tests red |\n|---|---|---|---|")
        print("\n".join(rows))
    sys.exit(1 if bad else 0)


main()
