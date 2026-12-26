#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <new work dir> [jobs [mutation-id ...]]

Each mutation replaces one snippet (it must occur exactly once) in a private copy of the
programs this one is built from, and runs `zig build test -Dtest-optimize=debug` there, or
zerve's suite for a file of zerve's. Only a named failing test counts as caught; a mutation that
does not compile is reported as invalid. Prints a Markdown table for MUTATIONS.md; exits 1 if any
mutation survived or was invalid.
"""
import os, queue, re, shutil, subprocess, sys, threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROGRAMS = os.path.dirname(HERE)
CL, X, J, K, N, D, T, R = ("zig_acme/src/%s.zig" % n for n in ("client", "x509", "jws", "keys", "names", "der", "time", "renewal"))
ST, SO = "zig_acme/src/os/store.zig", "zig_acme/src/os/solvers.zig"
LV, SV = "zerve/src/live_tls.zig", "zerve/src/server.zig"

M = [
    # requests and nonces
    ("url-scheme", "plain HTTP addresses are used", CL, '!std.mem.startsWith(u8, url, "https://")) return', '!std.mem.startsWith(u8, url, "http")) return'),
    ("url-user", "an address may hold a user name", CL, "host.len == 0 or std.mem.indexOfScalar(u8, host, '@') != null", "host.len == 0"),
    ("url-bytes", "an address may hold any byte", CL, "if (c <= ' ' or c >= 0x7f or c == '\"' or c == '\\\\' or c == '#') return error.BadUrl;", "if (c == 0) return error.BadUrl;"),
    ("body-bound", "a response may be of any length", CL, "r.body.len > request.max_body or ", ""),
    ("total-bound", "the responses together may be of any length", CL, " or c.received > limits.max_received", ""),
    ("total-time", "slow answers can take any time", CL, "if (now -| c.started.? > c.options.max_total_s) return error.TimedOut;", ""),
    ("nonce-form", "any text is taken as a nonce", CL, "n.len <= limits.max_nonce and jws.isBase64url(n)", "n.len <= limits.max_nonce"),
    ("nonce-reuse", "a nonce is used twice", CL, "defer c.nonce_len = 0;", ""),
    ("nonce-retry", "a refused nonce ends it all", CL, "error.ConnectionFailed, error.BadNonce => {", "error.ConnectionFailed => {"),
    ("resend-bound", "a request is sent again without end", CL, "if (tries == limits.max_resends) return e;", "if (tries == 40) return e;"),
    ("status", "an error status passes for success", CL, "if (r.status >= 200 and r.status < 300) return r;", "if (r.status != 0) return r;"),
    ("rate-limit", "rateLimited is an error like any other", CL, 'if (p.is("rateLimited")) return error.RateLimited;', ""),
    ("rate-limit-bare", "429 and 503 without a problem document are not limits", CL, "if (r.status == 429 or r.status == 503) return error.RateLimited;", ""),
    ("retry-after", "how long to stay away is forgotten", CL, "c.retry_after = r.retry_after;\n        c.problem = null;", "c.retry_after = null;\n        c.problem = null;"),
    # account and order
    ("terms", "terms are agreed to unasked", CL, "if (d.meta.termsOfService != null and !c.options.terms_agreed) return error.TermsNotAgreed;", ""),
    ("account-status", "a revoked account is used", CL, "if (account.status != .valid) {", "if (account.status == .ready) {"),
    ("names-checked", "names are not checked", CL, "for (names) |n| try names_mod.check(n);", ""),
    ("names-bound", "any number of names", CL, "if (names.len > limits.max_names) return error.TooManyNames;", ""),
    ("authorization-count", "more authorizations than names are worked on", CL, "if (order.authorizations.len > names.len) return error.BadResponse;", ""),
    ("foreign-name", "an authorization for another name is proved", CL, "} else return error.BadResponse;\n        if (auth.status != .pending)", "} else names[0];\n        if (auth.status != .pending)"),
    ("token-alphabet", "a token may hold slashes and dots", CL, "token.len > limits.max_token or !jws.isBase64url(token)", "token.len > limits.max_token"),
    ("token-bound", "a token may have any length", CL, "token.len > limits.max_token or !jws.isBase64url(token)", "!jws.isBase64url(token)"),
    ("answer-stays", "the answer to a challenge is not taken away", CL, "defer solver.removeFn(solver.ctx, challenge);", ""),
    ("challenge-verdict", "a failed challenge is not noticed", CL, "if (auth.status != .valid) return c.challengeFailed(&auth, name);", ""),
    ("order-invalid", "an invalid order is not noticed", CL, "if (order.status == .invalid) {", "if (order.status == .deactivated) {"),
    ("finalize-lost", "a finalize whose answer was lost fails the order", CL, '!c.problem.?.is("orderNotReady")', '!c.problem.?.is("nothing")'),
    ("replaces-refused", "a refused predecessor stops the renewal", CL, "if (e != error.Refused or old == null) return e;", "if (e != error.Refused or old != null) return e;"),
    ("wait-bound", "waiting never ends", CL, "if (w.spent_ms +| ms > w.c.options.max_wait_ms) return error.TimedOut;", "if (w.spent_ms +| ms > 1 << 24) return error.TimedOut;"),
    ("wait-clamp", "Retry-After is followed whatever it says", CL, "1000 * std.math.clamp(s, 1, limits.max_retry_after_s)", "1000 *| s"),
    ("certificate-type", "a certificate of any media type", CL, 'if (!isType(r.content_type, "application/pem-certificate-chain")) return error.BadResponse;', ""),
    ("printable", "control characters are printed", CL, "if (ch.* < ' ' or ch.* > '~')", "if (ch.* == 0)"),
    # signatures and keys
    ("thumbprint", "the thumbprint's members are in another order", J, '"{\\"crv\\":\\"P-256\\",\\"kty\\":\\"EC\\",\\"x\\":\\""', '"{\\"kty\\":\\"EC\\",\\"crv\\":\\"P-256\\",\\"x\\":\\""'),
    ("jws-input", "the protected header is not signed", J, 'key.sign(try std.mem.concat(a, u8, &.{ protected, ".", body }), noise)', "key.sign(body, noise)"),
    ("jws-url", "the address is left out of the header", J, ".kid = kid, .nonce = nonce, .url = url })", ".kid = kid, .nonce = nonce, .url = \"\" })"),
    ("key-file", "the key file lacks the public key's tag", K, '"\\xa1\\x44\\x03\\x42\\x00"', '"\\xa0\\x44\\x03\\x42\\x00"'),
    # requests and certificates
    ("csr-version", "the request's version is 1", X, "&.{ t.integer, 1, 0 },", "&.{ t.integer, 1, 1 },"),
    ("csr-extension", "the names are in another attribute", X, r'\xf7\x0d\x01\x09\x0e"', r'\xf7\x0d\x01\x09\x0f"'),
    ("alpn-critical", "the tls-alpn-01 extension is not critical", X, "oid.acme_identifier, &.{ t.boolean, 1, 0xff }, try", "oid.acme_identifier, try"),
    ("alpn-hash", "the hash is not of the key authorization", X, "Sha256.hash(key_authorization, hash[2..], .{});", "Sha256.hash(key_authorization[1..], hash[2..], .{});"),
    ("chain-key", "a certificate for another key is taken", X, "if (!std.mem.eql(u8, cert.pubKey(), &public_key.toUncompressedSec1())) return error.KeyMismatch;", "_ = &public_key;"),
    ("chain-names", "a certificate without our names is taken", X, "for (names) |n| cert.verifyHostName(n) catch return error.NameMissing;", "_ = names;"),
    ("chain-links", "the chain's links are not checked", X, "b.verify(cert, now) catch |e| return switch (e) {", "if (b.version == .v1) b.verify(cert, now) catch |e| return switch (e) {"),
    ("chain-only-certificates", "other PEM blocks are skipped", X, '!std.mem.eql(u8, b.label, "CERTIFICATE") or list', "list"),
    ("chain-bound", "a chain of any length", X, " or list.items.len == limits.max_chain_len) return", ") return"),
    ("chain-current", "an expired certificate is taken", X, "if (now < leaf.not_before or now > leaf.not_after) return error.CertificateNotCurrent;", ""),
    ("serial-zero", "the serial's leading zero is lost", X, "try jws.base64url(a, leaf.serial)", "try jws.base64url(a, std.mem.trimStart(u8, leaf.serial, &.{0}))"),
    ("serial-bound", "a serial of any length", X, "serial.len == 0 or serial.len > 21", "serial.len == 0"),
    ("der-minimal", "lengths need not be minimal", D, "if (b[2] == 0 or len < 0x80) return error.BadDer;", ""),
    ("der-bound", "an element may claim more than there is", D, "if (len > b.len - head) return error.BadDer;", "if (len > b.len - head) len = b.len - head;"),
    ("name-case", "capitals are let through", N, "'a'...'z', '0'...'9', '-' => {},", "'A'...'Z', 'a'...'z', '0'...'9', '-' => {},"),
    ("name-address", "IPv4 addresses are let through", N, "return error.AddressUnsupported;\n}", "}"),
    # times
    ("rfc3339-offset", "the offset has the wrong sign", T, "if (rest[0] == '-') -1 else 1", "if (rest[0] == '-') 1 else -1"),
    ("rfc3339-day", "every month has 31 days", T, "day > lengths[month - 1]", "day > lengths[month % 1]"),
    ("due", "renewal when a tenth is left", R, "return byAge(leaf, 3, now, next_look);", "return byAge(leaf, 10, now, next_look);"),
    ("last-tenth", "the server's window may end after the certificate", R, "if (last == .renew) return .renew;", ""),
    ("next-look", "a window that closes before the next look is missed", R, "if (next_look) |next| if (picked <= next) return .renew;", "_ = next_look;"),
    ("check-floor", "Retry-After may make the client ask all the time", R, "std.math.clamp(s, min_check_s, max_check_s)", "@min(s, max_check_s)"),
    ("suggested-again", "a server that always suggests renewal gets an order every minute", R, "if (last == .wait and info != null and age < min_age_s)", "if (false)"),
    ("retry-life", "Retry-After may outlast the certificate", R, "@min(@max(base, retry_after orelse 0), most)", "@min(@max(base, retry_after orelse 0), @max(most, 7 * max_check_s))"),
    ("webroot-leftover", "an answer left over from a crash stops every later attempt", SO, "dir.deleteFile(w.io, ch.token) catch |e| if (e != error.FileNotFound) return e;\n", "\n"),
    ("age", "a certificate's age is not known", ST, "now -| st.mtime.toSeconds()", "st.mtime.toSeconds() -| now"),
    ("backoff", "failures do not slow it down", R, "@intCast(@min(failures -| 1, 5))", "@intCast(@min(failures -| failures, 5))"),
    # files
    ("file-mode", "keys are readable by all", ST, ".exclusive = true, .permissions = .fromMode(0o600)", ".exclusive = true, .permissions = .fromMode(0o644)"),
    ("file-mode-kept", "a mode for all is kept", ST, "st.permissions.toMode() & 0o040 else", "st.permissions.toMode() & 0o044 else"),
    ("file-in-place", "files are written in place", ST, 'const tmp = try std.fmt.bufPrint(&buf, ".{s}.new", .{path});', 'const tmp = try std.fmt.bufPrint(&buf, "{s}", .{path});'),
    ("file-leftover", "what a crash left stops everything", ST, "s.dir.deleteFile(s.io, tmp) catch |e| if (e != error.FileNotFound) return e;\n        {", "{"),
    ("directory-mode", "a directory others can write is used", ST, "if (st.permissions.toMode() & 0o022 != 0) return", "if (st.permissions.toMode() & 0o022 == 0o777) return"),
    ("directory-owner", "another user's directory is used", ST, "if (try ownerOf(dir) != std.c.geteuid()) return error.DirectoryOwnedByAnother;", "_ = &ownerOf;"),
    ("directory-lock", "two processes work in one directory", ST, ".lock = .exclusive, .lock_nonblocking", ".lock = .shared, .lock_nonblocking"),
    ("token-prefix", "part of a token is enough", SO, "std.mem.eql(u8, s.buf[0..s.token_len], token)) {", "std.mem.startsWith(u8, s.buf[0..s.token_len], token)) {"),
    ("front-keeps", "a file that cannot be used pushes out the good one", SO, "            f.texts = old;\n", "            if (old.items.len == 0) f.texts = old;\n"),
    ("front-reserved", "the challenge's certificate is shown to everybody", SO, '            .alpn = "acme-tls/1",\n', ""),
    # zerve
    ("set-early", "a set is freed while connections use it", LV, "_ = l.current.refs.fetchAdd(1, .monotonic);", "if (l.current.credentials.len == 77) _ = l.current.refs.fetchAdd(1, .monotonic);"),
    ("set-leak", "old sets are never freed", LV, "old.release();", "_ = old;"),
    ("set-stale", "connections keep getting the first set", LV, "        l.current = next;\n", "        if (old.credentials.len == 0) l.current = next else next.release();\n"),
    ("challenge-requests", "requests are answered on a tls-alpn-01 check", SV, "if (isChallengeCheck(conn)) {", "if (isChallengeCheck(conn) and conn.fd < 0) {"),
]


def run(zig, box, mutation):
    mid, what, path, find, replace = mutation
    for p in ("zig_acme", "zig_tls", "zerve", "http_sentinel", "zig_inflate"):
        shutil.copytree(os.path.join(PROGRAMS, p), os.path.join(box, p), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
    target = os.path.join(box, path)
    text = open(target).read()
    if text.count(find) != 1:
        return "INVALID", "snippet occurs %d times" % text.count(find)
    open(target, "w").write(text.replace(find, replace))
    program = path.split("/")[0]
    step = [zig, "build", "test", "-j2", "--cache-dir", os.path.join(box, "cache")] + (["-Dtest-optimize=debug"] if program == "zig_acme" else [])
    try:
        p = subprocess.run(["timeout", "-k", "5", "240"] + step, cwd=os.path.join(box, program), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    finally:
        open(target, "w").write(text)
    out = p.stdout.decode("utf-8", "replace")
    if p.returncode == 124:
        return "red", "the suite hung"
    if "compilation errors" in out:
        m = re.search(r"^.*error: .*$", out, re.M)
        return "INVALID", m.group(0) if m else "does not compile"
    if p.returncode == 0:
        return "SURVIVED", ""
    names = sorted(set(re.findall(r"^error: '(.+?)' (?:failed|leaked|crashed|terminated|logged)", out, re.M)))
    return ("red", "; ".join(n.replace("|", "\\|") for n in names)) if names else ("INVALID", out.strip()[-200:].replace("\n", " "))


def main():
    zig, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    jobs, only = int(sys.argv[3]) if len(sys.argv) > 3 else 2, set(sys.argv[4:])
    os.makedirs(work)
    todo, bad, lock = queue.Queue(), [], threading.Lock()
    chosen = [m for m in M if not only or m[0] in only]
    [todo.put(m) for m in chosen]
    print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)

    def worker(i):
        while True:
            try:
                m = todo.get_nowait()
            except queue.Empty:
                return
            result, detail = run(zig, os.path.join(work, str(i)), m)
            with lock:
                if result != "red":
                    bad.append(m[0])
                print("| `%s`: %s | `%s` | %s | %s |" % (m[0], m[1], m[2], result, detail), flush=True)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(jobs)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    print("\n%d mutations, %d not caught: %s" % (len(chosen), len(bad), " ".join(bad)), file=sys.stderr)
    return 1 if bad else 0


sys.exit(main())
