#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <work-dir> [mutation-id | guards[:file] ...]

`guards` stands for one mutation per `if (...) return error.X;` line in the source, each taking
the check away; $JOBS (default 1) mutations run at a time, in a tree and cache each.

Each mutation replaces one snippet (it must occur exactly once) in a private copy of this
program under <work-dir>, so the tree is never touched, and runs
`zig build test -Dtest-optimize=debug` there. Only a named failing test counts as caught: a mutation that does not compile,
or a run that fails for any other reason (a full disk, say), is reported as invalid. Prints a Markdown table for MUTATIONS.md; exits
1 if any mutation survived or was invalid.
"""
import os
import re
import resource
import shutil
import signal
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from queue import Queue

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HS, CONN, MSG, REC, KS, TIX, CRED, KX, CL, TR = ("src/%s.zig" % n for n in (
    "handshake", "connection", "messages", "record", "key_schedule", "tickets", "credentials", "key_exchange", "client", "trust"))

M = [
    # id, what breaks, file, find, replace
    ("finished-unchecked", "any client Finished is accepted", HS,
     "if (!want.eql(msg[4..])) return error.DecryptError;", "_ = &want;"),
    ("finished-length", "the Finished length is not checked", HS,
     "if (msg.len != 4 + h.len()) return error.DecodeError;\n        var th", "var th"),
    ("binder-unchecked", "a wrong PSK binder is accepted", HS,
     "if (!hs.binderMatches(ch, offer.truncated_len, &state.psk, binder)) return error.DecryptError;", "_ = binder;"),
    ("binder-label", "the binder key uses the external-PSK label", HS, '"res binder"', '"ext binder"'),
    ("psk-hash", "a PSK is used with a suite of another hash", HS,
     "if (state.suite.hash() != hs.suite.hash()) continue;", ""),
    ("psk-name", "a session resumes under another server name", HS,
     'if (!std.ascii.eqlIgnoreCase(state.server_name, hs.serverName() orelse "")) continue;', ""),
    ("psk-mode", "a PSK is accepted without psk_dhe_ke", HS, "if (!ch.offersPskDhe()) return null;", ""),
    ("version", "TLS 1.3 need not be offered", HS, "if (!versions.contains(0x0304)) return error.ProtocolVersion;", "_ = versions.contains(1);"),
    ("compression", "other compression methods are let through", HS,
     "if (ch.compression_methods.len != 1 or ch.compression_methods[0] != 0) return error.IllegalParameter;", ""),
    ("quic-session-id", "QUIC accepts a legacy session id", HS,
     "if (quic and ch.session_id.len != 0) return error.IllegalParameter;", ""),
    ("quic-params-over-tls", "QUIC parameters are ignored over TLS", HS,
     "if (!quic and ch.extension(m.ext.quic_transport_parameters) != null) return error.UnsupportedExtension;", ""),
    ("quic-params-missing", "QUIC works without transport parameters", HS,
     'orelse return error.MissingExtension;\n            if (hs.peer_params == null)', 'orelse "";\n            if (hs.peer_params == null)'),
    ("quic-alpn", "QUIC works without ALPN", HS, "(cfg.require_alpn or quic) and", "(cfg.require_alpn) and"),
    ("alpn-mismatch", "no common protocol is not an error", HS,
     "} else if (cfg.alpn.len != 0) return error.NoApplicationProtocol;", "}"),
    ("retry-identity", "the second ClientHello may differ", HS,
     "suite != hs.suite or !std.mem.eql(u8, &identity, &hs.first_hello)", "suite != hs.suite"),
    ("retry-shares", "extra shares after a retry are let through", HS, "ch.keyShareCount() != 1 or ch.early_data", "ch.early_data"),
    ("retry-early-data", "early data may be offered after a retry", HS, "ch.keyShareCount() != 1 or ch.early_data", "ch.keyShareCount() != 1"),
    ("retry-cookie", "the retry cookie is not compared", HS,
     'if (!std.mem.eql(u8, cookie, hs.options.retry_cookie orelse "")) return error.IllegalParameter;', "_ = cookie;"),
    ("retry-loop", "a second retry is sent instead of failing", HS,
     "if (hs.state == .retry_hello) return error.IllegalParameter;\n", ""),
    ("share-unoffered", "a share for a group not offered is used", HS, "if (!offered) return error.IllegalParameter;", ""),
    ("key-boundary", "bytes may follow a key change in one record", HS,
     "if (keys_changed and rest.len != 0) return error.UnexpectedMessage;", "_ = keys_changed;"),
    ("level", "handshake bytes are taken at any level", HS, "hs.state == .transport_parameters or level != hs.readLevel()", "hs.state == .transport_parameters or (level != hs.readLevel() and false)"),
    ("message-bound", "no bound on a handshake message", HS, "if (len > max) return error.DecodeError;", "_ = max;"),
    ("key-update-quic", "QUIC mode takes a TLS KeyUpdate", HS, "hs.state == .connected and hs.options.transport == .tls) 1", "hs.state == .connected) 1"),
    ("key-update-value", "an undefined KeyUpdate value is accepted", HS, "if (msg[4] > 1) return error.IllegalParameter;", ""),
    ("key-update-coalesce", "every KeyUpdate request queues an answer", HS, "msg[4] == 1 and !hs.key_update_unsent", "msg[4] == 1"),
    ("unoffered-extension", "EncryptedExtensions answers what was not offered", HS, "if (ch.extension(e.type) == null) continue;", ""),
    ("no-wipe", "secrets stay in memory after a failure", HS, "hs.resetEvents();\n        hs.wipeSecrets();", "hs.resetEvents();"),
    ("events-after-failure", "events of a failed call are still delivered", HS, "hs.resetEvents();\n        hs.wipeSecrets();", "hs.wipeSecrets();"),
    ("cv-context", "CertificateVerify signs the client's context string", HS, '"TLS 1.3, server CertificateVerify"', '"TLS 1.3, client CertificateVerify"'),
    ("ticket-expiry", "tickets never expire", TIX, "now_ms < issued or now_ms - issued > @as(u64, @min(lifetime_s, max_lifetime_s)) * 1000", "now_ms < issued and lifetime_s != 0"),
    ("ticket-future", "a ticket from the future is accepted", TIX, "now_ms < issued or now_ms - issued", "now_ms -| issued"),
    ("ticket-previous", "the previous ticket key is forgotten at once", TIX,
     "if (r.previous) |*p| if (std.mem.eql(u8, name, &p.name)) return p;", ""),
    ("duplicate-extension", "an extension may appear twice", MSG, "if (seen.isSet(e.type)) return error.DecodeError;", ""),
    ("psk-last", "pre_shared_key need not be last", MSG, "if (ch.psk != null) return error.IllegalParameter;", ""),
    ("psk-count", "binders and identities may differ in number", MSG, "if (n_ids != n_binders) return error.IllegalParameter;", ""),
    ("duplicate-share", "two shares for one group are let through", MSG, "if (found != null) return error.IllegalParameter;", ""),
    ("sni-bytes", "a server name may hold any byte", MSG, "for (name) |c| if (c <= ' ' or c >= 0x7f) return error.IllegalParameter;", ""),
    ("sni-length", "no bound on the server name", MSG, "name.len == 0 or name.len > max_server_name_len", "name.len == 0"),
    ("trailing-extension-bytes", "bytes after a list are ignored", MSG, "const l = try d.vector(Len);\n        try d.finish();", "const l = try d.vector(Len);"),
    ("share-off-curve", "a P-256 share of the wrong form is used", KX, "if (peer.len != kp.group.publicLen()) return error.IllegalParameter;", "if (peer.len < 32) return error.IllegalParameter;"),
    ("hkdf-label", "the HKDF label prefix is wrong", KS, 'const prefix = "tls13 ";', 'const prefix = "tls12 ";'),
    ("retry-transcript", "the first hello is not replaced by its hash", KS, "t.update(&.{ 254, 0, 0, d.len });", "t.update(&.{ 1, 0, 0, d.len });"),
    ("nonce-sequence", "the record number is left out of the nonce", REC, "for (n[4..], s) |*a, b| a.* ^= b;", "for (n[4..], s) |*a, b| a.* ^= b & 0;"),
    ("inner-type", "an all-zero record is taken as data", REC, "if (end == 0) return error.UnexpectedMessage;", "if (end == 0) return .{ .kind = .application_data, .data = ct[0..0] };"),
    ("record-bound", "no bound on the record length", CONN, "if (len > max) return error.RecordOverflow;", "_ = max;\n    _ = len;"),
    ("plaintext-after-keys", "plaintext records are taken once keys exist", CONN,
     "return c.onAlert(body);\n                return error.UnexpectedMessage;", "return c.onAlert(body);\n                return c.onContent(kind, body);"),
    ("ccs-any-time", "ChangeCipherSpec is dropped at any time", CONN, "c.hs.isComplete() or !c.sawHello() or body.len", "body.len"),
    ("interleave", "data may split a handshake message", CONN, "if (kind != .handshake and c.hs.midMessage()) return error.UnexpectedMessage;", ""),
    ("idle-flood", "no bound on records that carry nothing", CONN, "if (c.idle_records > max_idle_records) return error.UnexpectedMessage;", "if (c.idle_records > max_idle_records) c.idle_records = 0;"),
    ("early-data-bound", "early data is skipped without a bound", CONN, "c.skip_budget -= cost;", ""),
    ("early-data-grace", "undecryptable records are skipped after the first good one", CONN, "c.skip_budget = 0; // the first record", "// the first record"),
    ("early-data-uninvited", "undecryptable records are skipped without early_data", CONN, "s.level == .handshake and c.hs.early_data_offered and !c.hs.retried", "s.level == .handshake"),
    ("rekey", "the sending key is never replaced", CONN, "if (c.writer.?.seq >= c.options.rekey_after_records) try c.updateKeys(false);", ""),
    ("output-bound", "write takes any amount", CONN, "taken < data.len and c.pendingOutput().len < c.options.max_pending_output", "taken < data.len"),
    ("truncation", "end of stream without close_notify is fine", CONN, "if (!c.peer_closed) return error.Truncated;", "_ = c;"),
    ("alert-answered", "a fatal alert is ignored", CONN, "c.peer_alert = description;\n                    return error.PeerAlert;", "c.peer_alert = description;"),
    ("close-early", "close_notify may end a handshake quietly", CONN, "c.peer_alert = description;\n                return error.PeerAlert;", "c.peer_alert = description;"),
    ("key-mismatch", "a key that does not fit the certificate loads", CRED, "if (!matches) return error.KeyMismatch;", "_ = &matches;"),
    ("sni-strict", "strict SNI serves the first certificate anyway", CRED, "if (strict and !name_known) return error.UnrecognizedName;", "_ = strict;"),
    ("sni-wrong-cert", "a known name falls back to another host's certificate", CRED, "if (name_known) return error.HandshakeFailure;", ""),
    ("scheme-ignored", "a certificate the client cannot verify is served", CRED,
     "if (schemes.contains(@backingInt(c.key.scheme()))) return c;\n    }\n    return error", "return c;\n    }\n    return error"),
]
M += [
    # credentials reserved for one protocol
    ("reserved-select-name", "a reserved credential answers for its name to anyone", CRED, "if (c.alpn != null or !c.answersFor(h)) continue;", "if (!c.answersFor(h)) continue;"),
    ("reserved-select-fallback", "a reserved credential is a fallback", CRED, "if (c.alpn != null) continue;", ""),
    ("reserved-host", "a reserved credential serves any name", CRED, "std.mem.eql(u8, own, protocol) and c.answersFor(host)", "std.mem.eql(u8, own, protocol) and host.len != 0"),
    ("reserved-protocol", "a reserved credential serves any protocol", CRED, "std.mem.eql(u8, own, protocol) and c.answersFor(host)", "own.len != protocol.len + 99 and c.answersFor(host)"),
    ("reserved-alone", "the protocol need not be offered alone", MSG, "return if (r.remaining() == 0) name else null;", "return name;"),
    ("reserved-quic", "QUIC uses a reserved credential", HS, "if (!quic) if (ch.onlyAlpn())", "if (ch.onlyAlpn())"),
    ("reserved-session", "a session stands in for a reserved credential", HS, "if (hs.reserved == null) try hs.acceptPsk(ch) else null", "try hs.acceptPsk(ch)"),
    ("reserved-ticket", "tickets are issued under a reserved credential", HS, "ch.offersPskDhe() and hs.reserved == null", "ch.offersPskDhe()"),
    ("reserved-scheme", "a reserved credential is used whatever the client can check", HS, "if (!schemes.contains(@backingInt(c.key.scheme()))) return error.HandshakeFailure;", ""),
]
M += [
    # the record layer, either side
    ("record-bound-padding", "padding may take a record past the limit", REC, "if (ct.len > max_plaintext + 1) return error.RecordOverflow;", ""),
    # the client
    ("c-finished", "any server Finished is accepted", CL, "if (!want.eql(msg[4..])) return error.DecryptError;", "_ = &want;"),
    ("c-signature", "CertificateVerify is not checked", CL, 'try hs.server_key.?.verifySignature(scheme, sig, &.{ &spaces, "TLS 1.3, server CertificateVerify\\x00", th.slice() });', "_ = .{ sig, spaces, th };"),
    ("c-signature-context", "a signature made for the other role is accepted", CL, "TLS 1.3, server CertificateVerify", "TLS 1.3, client CertificateVerify"),
    ("c-trust", "no chain is checked", CL, "try trust.verify(hs.config.trust, chain[0..n], hs.config.server_name, hs.config.now);", ""),
    ("c-order", "messages may come in any order", CL, "if (!expected) return error.UnexpectedMessage;", "if (!expected and hs.state == .start) return error.UnexpectedMessage;"),
    ("c-key-boundary", "bytes may follow a key change in one record", CL, "if (keys_changed and rest.len != 0) return error.UnexpectedMessage;", "if (keys_changed and rest.len > 1 << 20) return error.UnexpectedMessage;"),
    ("c-version", "an older server is not noticed", CL, "if (version == null) return error.ProtocolVersion;", ""),
    ("c-version-other", "the server may pick another version", CL, "if (version != 0x0304 or legacy_version != 0x0303) return error.IllegalParameter;", "_ = legacy_version;"),
    ("c-session-id", "the session id echo is not compared", CL, "if (compression != 0 or !std.mem.eql(u8, session_id, hs.session_id[0..hs.session_id_len])) return error.IllegalParameter;", "_ = .{ compression, session_id };"),
    ("c-suite-change", "the suite may change after a retry", CL, "else if (suite != hs.suite) return error.IllegalParameter;", "else if (suite != hs.suite) {}"),
    ("c-second-retry", "retries may go on", CL, "if (hs.retried) return error.UnexpectedMessage;", ""),
    ("c-empty-retry", "a retry may ask for nothing", CL, "if (share == null and cookie == null) return error.IllegalParameter;", ""),
    ("c-same-group-retry", "a retry may ask for the share it has", CL, "if (group == hs.group) return error.IllegalParameter; // it has", "// it has"),
    ("c-cookie", "the retry cookie is not sent back", CL, "if (hs.cookie.len != 0) {", "if (hs.cookie.len == 1) {"),
    ("c-share-group", "a share of another group is used", CL, "if (s.group != @backingInt(hs.group)) return error.IllegalParameter;", ""),
    ("c-unknown-extension", "extensions that were not offered are let through", CL, "if (unknown) return error.UnsupportedExtension;", ""),
    ("c-ee-extension", "the same in EncryptedExtensions", CL, "} else return error.UnsupportedExtension,", "} else {},"),
    ("c-alpn-required", "no ALPN answer is fine", CL, "if (hs.chosen_alpn == null and hs.config.alpn.len != 0 and (quic or hs.config.require_alpn)) return error.NoApplicationProtocol;", ""),
    ("c-alpn-offered", "the server may pick a protocol nobody offered", CL, "} else return error.IllegalParameter;\n            },\n            m.ext.quic", "} else hs.config.alpn[0];\n            },\n            m.ext.quic"),
    ("c-alpn-one", "the server may pick several protocols", CL, "try list.finish(); // exactly one", ""),
    ("c-quic-params", "QUIC works without the server's parameters", CL, "if (hs.peer_params == null) return error.MissingExtension;", "if (hs.peer_params == null) return;"),
    ("c-request-schemes", "a malformed certificate request is answered", CL, "if (!has_schemes) return error.MissingExtension;", "_ = &has_schemes;"),
    ("c-no-wipe", "secrets stay in memory after a failure", CL, "hs.flight.reset();\n        hs.wipeSecrets();", "hs.flight.reset();"),
    ("c-address-sni", "an IP address is sent as a host name", CL, "if (trust.Address.parse(cfg.server_name) == null) {", "if (cfg.server_name.len != 0) {"),
    ("c-exporter", "the exporter uses another secret", CL, '"exp master"', '"res master"'),
    ("t-name", "the certificate's name is not checked", TR, "            try verifyName(chain[0], server_name);\n", ""),
    ("t-root", "a chain that ends nowhere is trusted", TR, "if (!s.extend(1, 0)) return s.failure orelse error.UnknownCa;", "_ = s.extend(1, 0);"),
    ("t-path", "links between certificates are not checked", TR, "subject.parsed.verify(c.parsed, now) catch |e| return pathError(e);", "_ = .{ now, &pathError };"),
    ("t-path-len", "the path length limit is ignored", TR, "if (c.parsed.basic_constraints.path_len) |max| if (intermediates > max) return error.BadCertificate;", "_ = intermediates;"),
    ("t-purpose", "a client's certificate serves a server", TR, "if (!s.path[0].parsed.server_auth) return error.UnsupportedCertificate;", ""),
    ("t-purpose-ca", "a CA for clients issues a server's certificate", TR, "if (!issuer.parsed.server_auth) return error.UnsupportedCertificate;", ""),
    ("t-algorithms", "chains signed with SHA-1 or SHA-224 are taken", TR, "            else => return error.UnsupportedCertificate,\n        }\n        if (c.parsed", "            else => {},\n        }\n        if (c.parsed"),
    ("t-dns-address", "a dNSName may hold the address asked for", TR, ".dns => if (address == null and dnsMatches(name.value, host)) return,", ".dns => if (address == null or host.len != 0) if (dnsMatches(name.value, host)) return,"),
    ("t-address", "any address of that length matches", TR, "std.mem.eql(u8, a.slice(), name.value)", "a.len == name.value.len"),
    ("t-wildcard-empty", "a wildcard matches an empty label", TR, "return dot != 0 and std.ascii.eqlIgnoreCase(base, host[dot..]);", "return std.ascii.eqlIgnoreCase(base, host[dot..]);"),
    ("t-constraints", "name constraints are ignored", TR, "        try checkNameConstraints(s.path[0 .. n + 1]);\n", ""),
    ("t-constraints-root", "a root's name constraints are ignored", TR, "        try checkNameConstraints(s.path[0 .. n + 1]);\n", "        try checkNameConstraints(s.path[0..n]);\n"),
    ("t-constraints-self", "a leaf that names itself as issuer escapes constraints", TR, "if (i != 0 and cert.parsed.isSelfIssued()) continue;", "if (i < 99 and cert.parsed.isSelfIssued()) continue;"),
    ("t-constraints-rollover", "a CA's own new certificate is held to its constraints", TR, "if (i != 0 and cert.parsed.isSelfIssued()) continue;", "_ = i;"),
    ("t-constraints-excluded", "excluded subtrees count for nothing", TR, "if (limited and inside == excluded) return", "if (limited and !inside and !excluded) return"),
    ("t-constraints-wildcard", "a wildcard over an excluded name is fine", TR, "if (any and std.mem.startsWith(u8, name, \"*.\"))", "if (any and std.mem.startsWith(u8, name, \"*.*.\"))"),
    ("t-constraints-label", "a constraint matches the end of a label", TR, "name.len > base.len and name[name.len - base.len - 1] == '.' and", "name.len > base.len and"),
    ("t-constraints-other", "a constraint on another kind of name is passed over", TR, "                else => return error.UnsupportedCertificate,\n            } or inside", "                else => !excluded,\n            } or inside"),
    ("t-critical", "an unknown critical extension is passed over", TR, "if (critical and !known) c.parsed", "if (critical and known and false) c.parsed"),
    ("t-order", "a certificate too many in the chain is fatal", TR, "used.* or !std.mem.eql(u8, cert.parsed.subject(), issuer)", "used.*"),
    ("legacy-version", "a ClientHello may say SSL 3.0", HS, "if (ch.legacy_version <= 0x0300) return error.ProtocolVersion;", ""),
    ("empty-alert", "an alert without content is only malformed", CONN, "            if (data.len == 0) return error.UnexpectedMessage;\n            if (data.len != 2)", "            if (data.len != 2)"),
    ("after-close", "a KeyUpdate is answered after close_notify", CONN, "                    if (c.closed) continue;\n", ""),
    ("answer-when-empty", "a KeyUpdate request is answered again only once all output has gone", CONN, "if (c.key_update_left == 0) c.hs.keyUpdateSent();", "if (c.out_sent == c.out.items.len) c.hs.keyUpdateSent();"),
    ("name-dot", "the server name is sent with the root's dot", CL, "trust.withoutRootDot(cfg.server_name)", "cfg.server_name"),
    ("t-key-usage", "a key that may not sign does", TR, "if (!whole.may_sign) return error.UnsupportedCertificate;", ""),
    ("t-scheme", "the scheme need not fit the key", TR, "if (scheme != 0x0403) return error.IllegalParameter;", ""),
    ("t-rsa-size", "RSA keys of any size are accepted", TR, "if (parts.modulus.len * 8 < min_rsa_bits) return error.UnsupportedCertificate;", "_ = min_rsa_bits;"),
    ("c-compat-ccs", "no ChangeCipherSpec before the second flight", CONN, "if (is_client and (w.level == .handshake or c.hs.retried)) try c.sendCompatCcs();", ""),
]


MEMORY_LIMIT = 8 << 30  # per process: a mutant that drops a bound must not take the machine


GUARDED = (HS, CONN, MSG, REC, KS, TIX, CRED, KX, CL, TR)


def guards(path):
    """`if (check) return error.X;` becomes `if ((check) and never) return error.X;`."""
    with open(os.path.join(HERE, path)) as f:
        lines = f.read().split("\n")
    for n, line in enumerate(lines):
        for end in re.finditer(r"\) return error\.(\w+);", line):
            depth, i = 1, end.start()
            while depth and i:
                i -= 1
                depth += {")": 1, "(": -1}.get(line[i], 0)
            if depth or line[max(0, i - 3):i] != "if ":
                continue
            check = line[i + 1:end.start()]
            broken = line[:i + 1] + "(" + check + ") and @as(*const volatile bool, &false).*" + line[end.start():]
            text = "\n".join(lines[:n] + [broken] + lines[n + 1:])
            yield "guard:%s:%d" % (os.path.basename(path), n + 1), "no `%s`" % line.strip(), path, None, text


def limit():
    resource.setrlimit(resource.RLIMIT_AS, (MEMORY_LIMIT, MEMORY_LIMIT))


def run(zig, work, mutation, count=1):
    mid, what, path, find, replace = mutation
    box = os.path.join(work, "tree")
    shutil.copytree(HERE, box, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
    target = os.path.join(box, path)
    if find is not None:
        with open(target) as f:
            text = f.read()
        if count is not None and text.count(find) != count:
            return mid, what, path, "INVALID", "snippet occurs %d times" % text.count(find)
        replace = text.replace(find, replace)
    with open(target, "w") as f:
        f.write(replace)
    cmd = [zig, "build", "test", "-j2", "-Dtest-optimize=debug", "--cache-dir", os.path.join(work, "cache")]
    p = subprocess.Popen(cmd, cwd=box, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True, preexec_fn=limit)
    try:
        out, code = p.communicate(timeout=300)[0].decode("utf-8", "replace"), p.returncode
    except BaseException as e:
        os.killpg(p.pid, signal.SIGKILL)  # the build runner's children too
        p.wait()
        if isinstance(e, subprocess.TimeoutExpired):
            return mid, what, path, "red", "0: the suite hung"
        raise
    if "compilation errors" in out:
        line = re.search(r"^src/.*error: .*$", out, re.M)
        return mid, what, path, "INVALID", line.group(0) if line else "does not compile"
    if code == 0:
        return mid, what, path, "SURVIVED", ""
    names = sorted(set(re.findall(r"^error: '\w+?\.test\.(.+?)' (?:failed|leaked|crashed|terminated|logged)", out, re.M)))
    if not names:
        return mid, what, path, "INVALID", "no test failed, but the run did: " + out.strip()[-200:].replace("\n", " ")
    return mid, what, path, "red", "%d: %s" % (len(names), "; ".join(names))


def main():
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    chosen = [m for m in M if not only or m[0] in only]
    for path in GUARDED:
        if "guards" in only or "guards:" + os.path.basename(path) in only:
            chosen += guards(path)
    jobs = int(os.environ.get("JOBS", "1"))
    boxes = Queue()
    for j in range(jobs):
        box = os.path.join(work, str(j))
        os.makedirs(box, exist_ok=True)
        boxes.put(box)

    def one(m):
        box = boxes.get()
        try:
            return run(zig, box, m)
        finally:
            boxes.put(box)

    green = run(zig, os.path.join(work, "0"), ("none", "nothing", TR, "const std", "const std"), count=None)
    if green[3] != "SURVIVED":
        sys.exit("the suite is red without any mutation: " + green[4])
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    with ThreadPoolExecutor(jobs) as pool:
        for mid, what, path, result, detail in pool.map(one, chosen):
            bad += result != "red"
            print("| `%s`: %s | `%s` | %s | %s |" % (mid, what.replace("|", "\\|"), path, result, detail.replace("|", "\\|")), flush=True)
    print("\n%d mutations, %d not caught" % (len(chosen), bad), file=sys.stderr)
    return 1 if bad else 0


sys.exit(main())
