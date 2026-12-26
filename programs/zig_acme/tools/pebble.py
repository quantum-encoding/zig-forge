#!/usr/bin/env python3
"""zacme, zacme-serve and zerve against Pebble, Let's Encrypt's test server for ACME clients.

    python3 -I tools/pebble.py <pebble source dir> <dir with pebble and pebble-challtestsrv> \\
        <zig-out/bin of zig_acme> <zerve-bench> <new work dir>

Starts its own Pebbles on loopback ports, which refuse one good nonce in ten. OpenSSL and
Python's ssl judge the results. Exits 1 if any check fails. Takes about a minute and a half,
most of it one certificate's natural life.
"""
import json, os, re, shutil, signal, socket, ssl, stat, subprocess, sys, threading, time, urllib.request

SRC, BIN, ACME, ZERVE, WORK = (os.path.abspath(p) for p in sys.argv[1:6])
os.makedirs(WORK)
MINICA = os.path.join(SRC, "test/certs/pebble.minica.pem")
procs, checks = [], []
tls_lax = ssl.create_default_context()
tls_lax.check_hostname, tls_lax.verify_mode = False, ssl.CERT_NONE


def check(name, ok, detail=""):
    checks.append(ok)
    print("%s  %s%s" % ("ok  " if ok else "FAIL", name, "" if ok else "\n      " + str(detail)[-1500:]), flush=True)


def start(name, cmd, env=None, cwd=None):
    log = open(os.path.join(WORK, name + ".log"), "w")
    p = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, cwd=cwd, env=dict(os.environ, **(env or {})))
    procs.append(p)
    return p


def log_of(name):
    return open(os.path.join(WORK, name + ".log")).read()


def wait_port(port):
    for _ in range(200):
        try:
            return socket.create_connection(("127.0.0.1", port), 1).close()
        except OSError:
            time.sleep(0.05)
    sys.exit("nothing listens on %d" % port)


class Pebble:
    """Ports: base (ACME), +1 (management), +2 (http-01), +3 (tls-alpn-01)."""

    def __init__(self, name, base, validity=7776000, nonce_reject=10, **more):
        self.name, self.base = name, base
        self.acme, self.manage, self.http, self.tls = base, base + 1, base + 2, base + 3
        config = {"listenAddress": "127.0.0.1:%d" % base, "managementListenAddress": "127.0.0.1:%d" % self.manage,
                  "certificate": "test/certs/localhost/cert.pem", "privateKey": "test/certs/localhost/key.pem",
                  "httpPort": self.http, "tlsPort": self.tls, "domainBlocklist": ["blocked.example"],
                  "retryAfter": {"authz": 1, "order": 1}, "profiles": {"default": {"description": "d", "validityPeriod": validity}}}
        config.update(more)
        path = os.path.join(WORK, name + ".json")
        json.dump({"pebble": config}, open(path, "w"))
        start(name, [os.path.join(BIN, "pebble"), "-config", path, "-dnsserver", "127.0.0.1:18053", "-strict"], cwd=SRC,
              env={"PEBBLE_VA_NOSLEEP": "1", "PEBBLE_WFE_NONCEREJECT": str(nonce_reject), "PEBBLE_AUTHZREUSE": "0", "PEBBLE_CHAIN_LENGTH": "2"})
        wait_port(base)
        wait_port(self.manage)
        self.root = os.path.join(WORK, name + "-root.pem")
        open(self.root, "wb").write(self.get("/roots/0"))
        self.url = "https://localhost:%d/dir" % base

    def get(self, path):
        return urllib.request.urlopen("https://127.0.0.1:%d%s" % (self.manage, path), context=tls_lax).read()

    def set_window(self, cert_pem, answer):
        body = json.dumps({"Certificate": cert_pem, "ARIResponse": answer}).encode()
        urllib.request.urlopen(urllib.request.Request("https://127.0.0.1:%d/set-renewal-info/" % self.manage, body, method="POST"), context=tls_lax).read()


def zacme(pebble, directory, *args, command="once", ca=MINICA, agree=True, timeout=60):
    cmd = [os.path.join(ACME, "zacme"), command, "--server", pebble.url, "--dir", os.path.join(WORK, directory)]
    cmd += (["--ca", ca] if ca else []) + (["--agree-terms"] if agree else []) + list(args)
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    return p.returncode, p.stdout.decode()


def openssl(*args, data=None):
    p = subprocess.run(["openssl", *args], input=data, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return p.returncode, p.stdout.decode()


def read(directory, name):
    return open(os.path.join(WORK, directory, name + ".pem")).read()


def leaf(text):
    return re.search(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----\n", text, re.S).group(0)


def serial(text):
    return openssl("x509", "-noout", "-serial", data=leaf(text).encode())[1].strip()


def judge(name, pebble, directory, names):
    """OpenSSL's opinion of a file zacme wrote."""
    path = os.path.join(WORK, directory, names[0] + ".pem")
    text = open(path).read()
    check(name + ": mode 0600", stat.S_IMODE(os.stat(path).st_mode) == 0o600)
    for n in names:
        rc, out = openssl("verify", "-x509_strict", "-CAfile", pebble.root, "-untrusted", path, "-verify_hostname", n, path)
        check("%s: OpenSSL verifies the chain for %s" % (name, n), rc == 0, out)
    of_key = openssl("pkey", "-in", path, "-pubout")[1]
    check(name + ": the key is the certificate's", of_key == openssl("x509", "-in", path, "-noout", "-pubkey")[1])
    check(name + ": key, leaf and issuers, nothing else", len(re.findall("-----BEGIN", text)) == 4 and text.startswith("-----BEGIN PRIVATE KEY-----"), text)


def context(pebble):
    c = ssl.create_default_context(cafile=pebble.root)
    c.set_alpn_protocols(["http/1.1"])
    return c


def connect(c, port, name):
    raw = socket.create_connection(("127.0.0.1", port), 5)
    return c.wrap_socket(raw, server_hostname=name)


def ask(s, path="/"):
    s.sendall(b"GET %s HTTP/1.1\r\nHost: x\r\n\r\n" % path.encode())
    data = b""
    while b"\r\n\r\n" not in data:
        more = s.recv(4096)
        if not more:
            raise EOFError("closed")
        data += more
    head, body = data.split(b"\r\n\r\n", 1)
    want = int(re.search(rb"Content-Length: (\d+)", head).group(1))
    while len(body) < want:
        more = s.recv(4096)
        if not more:
            raise EOFError("cut off")
        body += more
    return int(head.split()[1])


def orders():
    main = Pebble("main", 14000)

    # http-01
    names = ["one.example", "two.example", "xn--bcher-kva.example"]
    http = ["--http", str(main.http)]
    rc, out = zacme(main, "a", *http, "--contact", "a@example.com", ",".join(names))
    check("http-01: issued", rc == 0 and "1 new, 0 failed" in out, out)
    judge("http-01", main, "a", names)
    check("directory mode 0700, account key 0600", [stat.S_IMODE(os.stat(os.path.join(WORK, "a", f)).st_mode) for f in (".", "account.key")] == [0o700, 0o600])
    before = read("a", "one.example")

    rc, out = zacme(main, "a", *http, "--interval", "60", ",".join(names))
    check("a fresh certificate is left alone", rc == 0 and "0 new, 0 failed" in out and read("a", "one.example") == before, out)
    check("renewal information was asked for", "GET /draft-ietf-acme-ari" in log_of("main") or "renewal-info" in log_of("main").lower() or "renewalInfo" in log_of("main"), log_of("main"))

    # RFC 9773: the server moves the window into the past.
    path = os.path.join(WORK, "a", "one.example.pem")
    aged = lambda: os.utime(path, (time.time() - 7200,) * 2)
    main.set_window(leaf(before), json.dumps({"suggestedWindow": {"start": "2020-01-01T00:00:00Z", "end": "2020-01-02T00:00:00Z"}, "explanationURL": "https://example.com/\x1b[31mwhy"}))
    rc, out = zacme(main, "a", *http, "--interval", "60", ",".join(names))
    check("a certificate of the last hour is not renewed at a suggestion", rc == 0 and "0 new, 0 failed" in out and read("a", "one.example") == before, out)
    aged()
    rc, out = zacme(main, "a", *http, "--interval", "60", ",".join(names))
    after = read("a", "one.example")
    check("renewed at the server's suggestion", rc == 0 and "1 new" in out and serial(after) != serial(before), out)
    check("control characters from the server are not printed", "why" in out and "\x1b" not in out, out)
    check("Pebble took it as the replacement", "is a replacement of" in log_of("main"), log_of("main"))
    judge("renewed", main, "a", names)
    check("the key is new", after.split("-----END")[0] != before.split("-----END")[0])
    aged()
    main.set_window(leaf(after), "{\"suggestedWindow\":[[[")
    rc, out = zacme(main, "a", *http, "--interval", "60", ",".join(names))
    check("nonsense as renewal information does no harm", rc == 0 and "0 new, 0 failed" in out and "no renewal information" in out, out)
    rc, out = zacme(main, "a", *http, "one.example,two.example,three.example")
    check("another set of names gets another certificate", rc == 0 and "lacks three.example" in out and "1 new" in out, out)

    # The other solvers.
    rc, out = zacme(main, "b", "--tls", str(main.tls), "alpn.example,alpn2.example")
    check("tls-alpn-01: issued", rc == 0 and "1 new" in out, out)
    judge("tls-alpn-01", main, "b", ["alpn.example", "alpn2.example"])
    root = os.path.join(WORK, "www")
    os.makedirs(root)
    web = start("www", [sys.executable, "-I", "-m", "http.server", "--bind", "127.0.0.1", "--directory", root, str(main.http)])
    wait_port(main.http)
    rc, out = zacme(main, "c", "--webroot", root, "web.example")
    check("webroot: issued", rc == 0 and "1 new" in out, out)
    judge("webroot", main, "c", ["web.example"])
    check("webroot: nothing stays behind", os.listdir(os.path.join(root, ".well-known/acme-challenge")) == [])
    web.kill()
    web.wait()

    # What must fail, and how.
    rc, out = zacme(main, "d", *http, "x.example", agree=False)
    check("terms not agreed to: refused, with their address", rc == 1 and "TermsNotAgreed" in out and "terms of service: " in out, out)
    rc, out = zacme(main, "e", *http, "x.example", ca=None)
    check("a server with an unknown root is not talked to", rc == 1 and "TlsFailed" in out and "CertificateNotTrusted" in out, out)
    rc, out = zacme(main, "f", "--http", str(main.http + 5), "x.example")
    check("a failed check is reported", rc == 1 and "ChallengeFailed" in out and "connection" in out.lower(), out)
    n = log_of("main").count("\n")
    rc, out = zacme(main, "f", *http, "x.example")
    check("no new attempt before its time", rc == 1 and "the last attempt failed" in out and log_of("main").count("\n") == n, out)
    rc, out = zacme(main, "f", *http, "x.example", command="force")
    check("unless told to", rc == 0 and "1 new" in out and not os.path.exists(os.path.join(WORK, "f", ".x.example.retry")), out)
    rc, out = zacme(main, "g", *http, "blocked.example", "fine.example")
    check("one refused name does not stop the next certificate", rc == 1 and "1 new, 1 failed" in out and "rejectedIdentifier" in out, out)
    rc, out = zacme(main, "g", *http, "*.example.com")
    check("wildcards are refused at once", rc == 2 and "WildcardUnsupported" in out, out)


def external():
    keys = {"kid-1": "zWNDZM6eQGHWpSRTPal5eIUYFTu7EajVIoguysqZ9wG44nMEtx3MUAsUDkMTQ12W"}
    p = Pebble("eab", 14100, externalAccountBindingRequired=True, externalAccountMACKeys=keys, keyAlgorithm="rsa")
    http = ["--http", str(p.http)]
    rc, out = zacme(p, "h", *http, "x.example")
    check("external account: needed and missing", rc == 1 and "ExternalAccountRequired" in out, out)
    good, bad = os.path.join(WORK, "eab.key"), os.path.join(WORK, "eab-bad.key")
    open(good, "w").write(keys["kid-1"] + "\n")
    open(bad, "w").write("AAAA" + keys["kid-1"][4:] + "\n")
    rc, out = zacme(p, "h", *http, "--eab-kid", "kid-1", "--eab-key-file", bad, "x.example", command="force")
    check("external account: wrong key refused", rc == 1 and "Refused" in out, out)
    rc, out = zacme(p, "h", *http, "--eab-kid", "kid-1", "--eab-key-file", good, "x.example", command="force")
    check("external account: bound; RSA authority", rc == 0 and "1 new" in out, out)
    judge("external account", p, "h", ["x.example"])


def under_load():
    """zacme-serve renews every second while clients come, stay and go."""
    p = Pebble("load", 14200, nonce_reject=0)
    serve = start("serve", [os.path.join(ACME, "zacme-serve"), "--server", p.url, "--ca", MINICA, "--dir", os.path.join(WORK, "serve"), "--https", str(p.tls),
                    "--tls-alpn", "--agree-terms", "--force-every", "1", "live.example"])
    end = time.time() + 20
    while "serving live.example" not in log_of("serve"):
        if time.time() > end:
            return check("zerve got its first certificate", False, log_of("serve"))
        time.sleep(0.05)
    check("zerve got its first certificate over tls-alpn-01, on its own port", True)
    c, stop, errors, seen, counts = context(p), time.time() + 25, [], set(), [0, 0]

    def stays():
        try:
            s = connect(c, p.tls, "live.example")
            while time.time() < stop:
                if ask(s) != 200:
                    raise ValueError("status")
                counts[0] += 1
                time.sleep(0.002)
        except Exception as e:
            errors.append("a connection that stays: %r" % e)

    def comes():
        while time.time() < stop:
            try:
                s = connect(c, p.tls, "live.example")
                seen.add(s.getpeercert()["serialNumber"])
                if ask(s) != 200:
                    raise ValueError("status")
                s.close()
                counts[1] += 1
            except Exception as e:
                errors.append("a new connection: %r" % e)

    threads = [threading.Thread(target=f) for f in [stays] * 8 + [comes] * 4]
    [t.start() for t in threads]
    [t.join() for t in threads]
    check("under load: no request and no connection failed", not errors, errors[:5])
    check("under load: at least five certificates were served", len(seen) >= 5, seen)
    print("      %d requests on 8 lasting connections, %d new connections, %d certificates" % (counts[0], counts[1], len(seen)))
    try:
        bare = ssl.create_default_context()
        bare.check_hostname, bare.verify_mode = False, ssl.CERT_NONE
        bare.set_alpn_protocols(["acme-tls/1"])
        connect(bare, p.tls, "nobody.example")
        check("acme-tls/1 for a name not being proved is refused", False)
    except ssl.SSLError as e:
        check("acme-tls/1 for a name not being proved is refused", "no application protocol" in str(e).lower() or "NO_APPLICATION_PROTOCOL" in str(e), e)
    serve.send_signal(signal.SIGTERM)
    try:
        check("zacme-serve ends cleanly", serve.wait(10) == 0, log_of("serve"))
    except subprocess.TimeoutExpired:
        check("zacme-serve ends cleanly", False, log_of("serve"))


def files():
    """zacme beside a separate zerve, which notices the new file."""
    p = Pebble("files", 14300)
    http = ["--http", str(p.http)]
    rc, out = zacme(p, "i", *http, "file.example")
    path = os.path.join(WORK, "i", "file.example.pem")
    check("for a separate zerve: issued", rc == 0, out)
    port = 14310
    start("zerve", [ZERVE, str(port), "--cert", path, "--key", path])
    wait_port(port)
    c = context(p)
    old = connect(c, port, "file.example")
    ok = ask(old, "/healthz") == 200
    first = old.getpeercert()["serialNumber"]
    rc, out = zacme(p, "i", *http, "file.example", command="force")
    time.sleep(2.5)
    new = connect(c, port, "file.example")
    second = new.getpeercert()["serialNumber"]
    check("zerve serves the renewed file", ok and rc == 0 and first != second and ask(new, "/healthz") == 200, log_of("zerve"))
    check("the connection from before goes on", ask(old, "/healthz") == 200)
    text = open(path).read()
    os.chmod(path, 0o600)
    open(path, "w").write("garbage")
    time.sleep(2.5)
    check("a broken file changes nothing", connect(c, port, "file.example").getpeercert()["serialNumber"] == second and "the old one stays" in log_of("zerve"), log_of("zerve"))
    open(path, "w").write(text)


def natural():
    """`zacme run` with certificates that live 62 seconds: the last tenth begins at 55.8, and it
    looks after 60."""
    p = Pebble("natural", 14400, validity=62)
    d = start("run", [os.path.join(ACME, "zacme"), "run", "--server", p.url, "--ca", MINICA, "--dir", os.path.join(WORK, "j"), "--http", str(p.http), "--agree-terms", "short.example"])
    end = time.time() + 80
    while log_of("run").count("new certificate") < 2 and time.time() < end:
        time.sleep(0.5)
    check("zacme run renews by itself, in time", log_of("run").count("new certificate") >= 2, log_of("run"))
    d.send_signal(signal.SIGTERM)
    try:
        check("zacme run ends cleanly", d.wait(10) == 0, log_of("run"))
    except subprocess.TimeoutExpired:
        check("zacme run ends cleanly", False)


def main():
    start("dns", [os.path.join(BIN, "pebble-challtestsrv"), "-defaultIPv6", "", "-http01", "", "-https01", "", "-tlsalpn01", "", "-doh", "",
                  "-dns01", "127.0.0.1:18053", "-management", "127.0.0.1:18055"])
    wait_port(18055)

    def guarded(f):
        try:
            f()
        except Exception as e:
            check(f.__name__ + " ran to its end", False, repr(e))

    threads = [threading.Thread(target=guarded, args=(f,)) for f in (orders, external, files, natural, under_load)]
    try:
        [t.start() for t in threads]
        [t.join() for t in threads]
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
    print("\n%d checks, %d failed" % (len(checks), checks.count(False)))
    return 1 if not checks or False in checks else 0


sys.exit(main())
