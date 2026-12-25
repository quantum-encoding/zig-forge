"""zbt and libtorrent exchange torrents, each peer in a network namespace of its own. The
namespaces are joined by a bridge that leads nowhere else, so nothing can reach a stranger.

    sudo python3 -I tools/interop.py ZBT PYTHON WORKDIR [CASE ...]

PYTHON has libtorrent (2.1.3 was used). Needs root and iproute2, on a machine that is yours."""
import hashlib, os, random, shutil, subprocess, sys, time

ZBT, PYTHON, WORK = os.path.abspath(sys.argv[1]), sys.argv[2], os.path.abspath(sys.argv[3])
ONLY = sys.argv[4:]
HERE = os.path.dirname(os.path.abspath(__file__))
COUNT = 5
running = []


def sh(*a):
    return subprocess.run(a, check=True, capture_output=True, text=True).stdout


def network(up):
    for i in range(COUNT):
        subprocess.run(["ip", "netns", "del", f"zbt{i}"], capture_output=True)
    subprocess.run(["ip", "netns", "del", "zbthub"], capture_output=True)
    if not up:
        return
    sh("ip", "netns", "add", "zbthub")
    sh("ip", "-n", "zbthub", "link", "add", "br0", "type", "bridge")
    sh("ip", "-n", "zbthub", "link", "set", "br0", "up")
    for i in range(COUNT):
        ns = f"zbt{i}"
        sh("ip", "netns", "add", ns)
        sh("ip", "-n", ns, "link", "add", "eth0", "type", "veth", "peer", "name", f"p{i}", "netns", "zbthub")
        sh("ip", "-n", "zbthub", "link", "set", f"p{i}", "master", "br0", "up")
        sh("ip", "-n", ns, "addr", "add", f"10.77.0.{i + 1}/24", "dev", "eth0")
        sh("ip", "-n", ns, "link", "set", "eth0", "up")
        sh("ip", "-n", ns, "link", "set", "lo", "up")
        assert "default" not in sh("ip", "-n", ns, "route")


def start(i, *command, name=None):
    log = open(f"{case_dir}/{name or i}.log", "w")
    p = subprocess.Popen(["ip", "netns", "exec", f"zbt{i}", *command], stdout=log, stderr=subprocess.STDOUT)
    running.append(p)
    return p


def stop(p):
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


def zbt(i, *a, **k):
    return start(i, ZBT, *a, **k)


def lt(i, role, what, where, *a, **k):
    return start(i, PYTHON, "-W", "ignore", "-I", f"{HERE}/lt_peer.py", role, what, where, f"10.77.0.{i + 1}", *a, **k)


def at(i):
    return f"10.77.0.{i + 1}:6881"


def tree(root):
    out = {}
    for d, _, names in os.walk(root):
        for n in names:
            with open(f"{d}/{n}", "rb") as f:
                out[os.path.relpath(f"{d}/{n}", root)] = hashlib.sha256(f.read()).hexdigest()
    return out


def fresh(name):
    path = f"{case_dir}/{name}"
    os.makedirs(path)
    return path


def finish(p, seconds=40):
    try:
        return p.wait(seconds)
    except subprocess.TimeoutExpired:
        raise AssertionError(f"not finished after {seconds} s: {p.args[4:]}")


def same(where):
    got, want = tree(where), tree(f"{WORK}/src")
    if "single" in str(what_name):
        want = {k: v for k, v in want.items() if k == "single"}
    else:
        want = {k: v for k, v in want.items() if k.startswith("data/")}
    # libtorrent before 2.1 keeps padding files in some modes; they are not data.
    got = {k: v for k, v in got.items() if "/.pad/" not in k}
    assert got == want, f"files differ: {sorted(set(got.items()) ^ set(want.items()))[:6]}"


def make():
    r = random.Random(4)
    os.makedirs(f"{WORK}/src/data/sub/deep")
    for path, n in [("data/big", 30_000_001), ("data/sub/a", 5), ("data/sub/empty", 0), ("data/sub/deep/b", 400_000), ("data/twin1", 200_000), ("data/twin2", 200_000), ("single", 9_000_000)]:
        with open(f"{WORK}/src/{path}", "wb") as f:
            f.write(random.Random(n).randbytes(n))
    for v, flag in [("v1", ["--v1"]), ("v2", []), ("hybrid", ["--hybrid"])]:
        for name in ("data", "single"):
            sh(ZBT, "create", *flag, "--piece-length", "65536", "-o", f"{WORK}/{name}-{v}.torrent", f"{WORK}/src/{name}")


def torrent(name, v):
    global what_name
    what_name = name
    return f"{WORK}/{name}-{v}.torrent"


def magnet(path, keep=None):
    link = sh(ZBT, "magnet", path).strip()
    if keep:
        head, _, rest = link.partition("?")
        link = head + "?" + "&".join(x for x in rest.split("&") if not x.startswith("xt=") or keep in x)
    return link


def cases():
    for v in ("v1", "v2", "hybrid"):
        for name in ("data", "single"):
            t = torrent(name, v)
            yield f"lt-to-zbt-{name}-{v}", lambda t=t: one_way(t, t, False)
            yield f"zbt-to-lt-{name}-{v}", lambda t=t: one_way(t, t, True)
        t = torrent("data", v)
        yield f"lt-to-zbt-magnet-{v}", lambda t=t: one_way(t, magnet(t), False)
        yield f"zbt-to-lt-magnet-{v}", lambda t=t: one_way(t, magnet(t), True)
    t = torrent("data", "hybrid")
    for half in ("btih", "btmh"):
        yield f"lt-to-zbt-magnet-hybrid-{half}", lambda half=half: one_way(t, magnet(t, half), False)
        yield f"zbt-to-lt-magnet-hybrid-{half}", lambda half=half: one_way(t, magnet(t, half), True)
    yield "lt-connects-to-zbt-get", incoming
    for v in ("v1", "v2", "hybrid"):
        yield f"five-in-a-chain-{v}", lambda v=v: five(torrent("data", v))
    for v in ("v1", "v2"):
        yield f"a-seed-with-damage-{v}", lambda v=v: damaged(torrent("data", v))
    for v in ("v1", "v2"):
        yield f"utp-from-lt-{v}", lambda v=v: over_utp(False, v)
        yield f"utp-to-lt-{v}", lambda v=v: over_utp(True, v)
    yield "utp-between-zbt", lambda: over_utp(True, "v2", both=True)
    bad = ("delay", "5ms", "1ms", "loss", "0.5%")
    yield "utp-from-lt-bad-link", lambda: over_utp(False, "v2", bad)
    yield "utp-to-lt-bad-link", lambda: over_utp(True, "v2", bad)
    yield "utp-between-zbt-bad-link", lambda: over_utp(True, "v2", bad, both=True)
    yield "utp-encrypted", lambda: encrypted("--utp")
    yield "peer-exchange", exchange
    yield "interrupted-and-resumed", resumed
    yield "encrypted", encrypted
    yield "closed", closed
    yield "closed-utp", lambda: closed("--utp")
    for seed in ("zbt", "lt"):
        for get in ("zbt", "lt"):
            yield f"dht-{seed}-to-{get}", lambda seed=seed, get=get: over_dht(seed, get)
    yield "dht-magnet", lambda: over_dht("lt", "zbt", link=True)
    yield "dht-magnet-announced", dht_announced
    yield "dht-through-zbt", lambda: over_dht("lt", "lt", node="zbt")
    yield "dht-private", dht_private
    for signed in (False, True):
        kind = "signed" if signed else "plain"
        yield f"item-{kind}-to-lt", lambda signed=signed: item_to_lt(signed)
        yield f"item-{kind}-from-lt", lambda signed=signed: item_from_lt(signed)
    yield "item-replaced", item_replaced
    for v in ("v1", "v2", "hybrid"):
        yield f"tracker-{v}", lambda v=v: tracker(v)
    yield "tracker-early", early
    yield "tracker-addresses", tracker_addresses
    yield "tracker-private-and-gone", private
    yield "hostile", hostile


def one_way(t, what, serve):
    src, dst = f"{WORK}/src", fresh("dst")
    s = zbt(0, "seed", "-d", src, "--listen", at(0), t) if serve else lt(0, "seed", t, src)
    g = lt(1, "get", what, dst, at(0)) if serve else zbt(1, "get", "-d", dst, "--peer", at(0), "--timeout", "30", what)
    assert finish(g) == 0, "get failed"
    same(dst)
    assert s.poll() is None, "seed ended"


def over_utp(serve, v, link=(), both=False):
    """libtorrent has TCP switched off."""
    t, dst = torrent("data", v), fresh("dst")
    for i in (0, 1):
        if link:
            sh("ip", "netns", "exec", f"zbt{i}", "tc", "qdisc", "add", "dev", "eth0", "root", "netem", *link)
    src = f"{WORK}/src"
    s = zbt(0, "seed", "--utp", "-d", src, "--listen", at(0), t) if serve or both else lt(0, "seed", t, src, "--utp")
    g = lt(1, "get", t, dst, at(0), "--utp") if serve and not both else zbt(1, "get", "--utp", "-d", dst, "--peer", at(0), "--timeout", "30", t)
    time.sleep(1)
    tcp = established(1, 0)
    try:
        assert finish(g, 60) == 0, "get failed"
    finally:
        for i in (0, 1):
            if link:
                sh("ip", "netns", "exec", f"zbt{i}", "tc", "qdisc", "del", "dev", "eth0", "root")
    same(dst)
    assert not tcp, "it went over TCP"
    assert s.poll() is None


def incoming():
    t, dst = torrent("data", "v2"), fresh("dst")
    g = zbt(0, "get", "-d", dst, "--listen", at(0), "--timeout", "30", t)
    lt(1, "seed", t, f"{WORK}/src", at(0))
    assert finish(g) == 0
    same(dst)


def five(t):
    zbt(0, "seed", "-d", f"{WORK}/src", "--listen", at(0), t)
    dirs = [fresh(f"dst{i}") for i in range(1, 5)]
    # A chain: each knows only the one before it.
    ps = [
        lt(1, "get", t, dirs[0], at(0), "--stay"),
        zbt(2, "get", "-d", dirs[1], "--listen", at(2), "--peer", at(1), "--timeout", "30", "--stay", t),
        lt(3, "get", t, dirs[2], at(2), "--stay"),
        zbt(4, "get", "-d", dirs[3], "--listen", at(4), "--peer", at(3), "--timeout", "30", "--stay", t),
    ]
    limit = time.time() + 40
    while not all("complete" in open(f"{case_dir}/{i}.log").read() for i in (1, 2, 3, 4)):
        assert time.time() < limit, "not complete"
        time.sleep(0.2)
    time.sleep(0.5)
    for d in dirs:
        same(d)


def established(i, j):
    return f"10.77.0.{j + 1}:" in sh("ip", "netns", "exec", f"zbt{i}", "ss", "-Htn", "state", "established")


def exchange():
    """Two that know only the hub find each other, once with each program as the hub."""
    slow = lambda i, *a: sh("tc", "-n", f"zbt{i}", "qdisc", *a)
    for i in (0, 3):
        slow(i, "add", "dev", "eth0", "root", "tbf", "rate", "2mbit", "burst", "64kb", "latency", "200ms")
    try:
        t, u = torrent("data", "v1"), torrent("data", "v2")
        zbt(0, "seed", "-d", f"{WORK}/src", "--listen", at(0), t)
        lt(1, "get", t, fresh("a"), at(0), "--stay")
        zbt(2, "get", "-d", fresh("b"), "--listen", at(2), "--peer", at(0), "--stay", t)
        lt(3, "seed", u, f"{WORK}/src")
        zbt(2, "get", "-d", fresh("c"), "--listen", "10.77.0.3:6882", "--peer", at(3), "--stay", u, name="2b")
        zbt(4, "get", "-d", fresh("d"), "--listen", at(4), "--peer", at(3), "--stay", u)
        limit = time.time() + 100
        want = {(1, 2), (2, 4)}
        while want:
            assert time.time() < limit, f"never met: {want}"
            time.sleep(1)
            want = {x for x in want if not established(*x)}
        assert not established(1, 4)
    finally:
        for i in (0, 3):
            slow(i, "del", "dev", "eth0", "root")


def damaged(t):
    bad = f"{case_dir}/bad"
    shutil.copytree(f"{WORK}/src", bad)
    with open(f"{bad}/data/big", "r+b") as f:
        for k in range(0, 30_000_000, 1_000_000):
            f.seek(k)
            f.write(b"damage")
    dst = fresh("dst")
    # It believes what is on its disk.
    lt(0, "seed", t, bad, "--believe")
    zbt(1, "seed", "-d", f"{WORK}/src", "--listen", at(1), t)
    limit = time.time() + 10
    while ":6881" not in sh("ip", "netns", "exec", "zbt0", "ss", "-Hltn"):
        assert time.time() < limit
        time.sleep(0.1)
    time.sleep(0.5)
    # The honest one is slow, or it would deliver everything alone.
    sh("tc", "-n", "zbt1", "qdisc", "add", "dev", "eth0", "root", "tbf", "rate", "40mbit", "burst", "64kb", "latency", "50ms")
    try:
        g = zbt(2, "get", "-d", dst, "--peer", at(0), "--peer", at(1), "--timeout", "30", t)
        assert finish(g) == 0
    finally:
        sh("tc", "-n", "zbt1", "qdisc", "del", "dev", "eth0", "root")
    same(dst)
    log = open(f"{case_dir}/2.log").read()
    assert "10.77.0.1:6881: sent wrong data" in log and "10.77.0.2:6881: sent" not in log, "nobody or the wrong one was found out"
    r = subprocess.run([ZBT, "seed", "-d", bad, t], capture_output=True, text=True)
    assert r.returncode == 1 and "DataDamaged" in r.stderr, "damaged data was offered"


def resumed():
    t, dst = torrent("data", "v2"), fresh("dst")
    sh("tc", "-n", "zbt0", "qdisc", "replace", "dev", "eth0", "root", "tbf", "rate", "80mbit", "burst", "64kb", "latency", "50ms")
    try:
        lt(0, "seed", t, f"{WORK}/src")
        g = zbt(1, "get", "-d", dst, "--peer", at(0), t, name="first")
        # Until something is there to go on with.
        began, big = time.time(), f"{dst}/data.zbt-part/big"
        while time.time() < began + 20 and not (os.path.exists(big) and os.stat(big).st_blocks > 6000):
            time.sleep(0.05)
        print(f"      3 MB after {time.time() - began:.1f} s")
        assert g.poll() is None, "too fast to be interrupted"
        g.kill()
        g.wait()
        assert os.listdir(dst) == ["data.zbt-part"], os.listdir(dst)
        # And someone damages what is there.
        with open(f"{dst}/data.zbt-part/big", "r+b") as f:
            f.write(b"xxxx")
        g = zbt(1, "get", "-d", dst, "--peer", at(0), "--timeout", "30", t, name="second")
        assert finish(g) == 0
        same(dst)
        log = open(f"{case_dir}/second.log").read()
        had = int(log.split(" of ")[0].rsplit(" ", 1)[1])
        assert had > 5, log
        # Again: everything is there. With something else there: hands off.
        assert finish(zbt(1, "get", "-d", dst, t, name="third")) == 0
        with open(f"{dst}/data/sub/a", "w") as f:
            f.write("mine!")
        assert finish(zbt(1, "get", "-d", dst, t, name="fourth")) == 1
        assert open(f"{dst}/data/sub/a").read() == "mine!"
    finally:
        sh("tc", "-n", "zbt0", "qdisc", "del", "dev", "eth0", "root")


def encrypted(*more):
    t = torrent("data", "v2")
    public = [sh(ZBT, "key", f"{case_dir}/key{i}").strip() for i in range(3)]
    with open(f"{case_dir}/trust", "w") as f:
        f.write(f"# the fleet\n{public[0]}\n{public[1]}  # two\n")
    secure = lambda i: ["--key", f"{case_dir}/key{i}", "--trust", f"{case_dir}/trust", *more]
    s = zbt(0, "seed", "-d", f"{WORK}/src", "--listen", at(0), *secure(0), t)
    wire = start(0, "tcpdump", "-i", "eth0", "-w", f"{case_dir}/wire.pcap", name="tcpdump") if shutil.which("tcpdump") else None
    time.sleep(0.5)
    a, b, c = fresh("a"), fresh("b"), fresh("c")
    good = zbt(1, "get", "-d", a, "--peer", at(0), "--timeout", "30", *secure(1), t)
    assert finish(good) == 0
    same(a)
    stranger = zbt(2, "get", "-d", b, "--peer", at(0), "--timeout", "4", *secure(2), t)
    plain = zbt(3, "get", "-d", c, "--peer", at(0), "--timeout", "4", t)
    assert finish(stranger) == 1 and finish(plain) == 1, "someone without a key got in"
    assert s.poll() is None
    if wire:
        stop(wire)
        with open(f"{case_dir}/wire.pcap", "rb") as f:
            seen = f.read()
        assert len(seen) > 30_000_000
        with open(f"{WORK}/src/data/big", "rb") as f:
            f.seek(10_000_000)
            assert f.read(64) not in seen
        # The plain one's handshake is there; the answer to it is not.
        assert seen.count(b"BitTorrent protocol") > 0


def closed(*more):
    t = torrent("data", "v1")
    zbt(0, "seed", "-d", f"{WORK}/src", "--listen", at(0), "--closed", "--peer", at(1), *more, t)
    a, b = fresh("a"), fresh("b")
    out = zbt(2, "get", "-d", b, "--peer", at(0), "--timeout", "4", *more, t)
    assert finish(zbt(1, "get", "-d", a, "--peer", at(0), "--timeout", "30", *more, t)) == 0
    same(a)
    assert finish(out) == 1, "a stranger got in"


def tracked(v, *more):
    """The same tree as torrent(), with a tracker at the hub's address."""
    global what_name
    what_name = "data"
    t = f"{case_dir}/{v}.torrent"
    sh(ZBT, "create", *{"v1": ["--v1"], "v2": [], "hybrid": ["--hybrid"]}[v], "--piece-length", "65536", *more, "-o", t, f"{WORK}/src/data")
    return t


def opentracker(t):
    # Debian's serves only what is on its list.
    os.makedirs(f"{case_dir}/tracker")
    shown = sh(ZBT, "show", t)
    with open(f"{case_dir}/tracker/list", "w") as f:
        for h in (l.split()[-1] for l in shown.splitlines() if " info hash" in l):
            f.write(h[:40] + "\n")
    os.chmod(case_dir, 0o755)
    p = start(0, "opentracker", "-i", "10.77.0.1", "-p", "6969", "-P", "6969", "-d", f"{case_dir}/tracker", "-w", "list", name="tracker")
    limit = time.time() + 5
    while ":6969" not in sh("ip", "netns", "exec", "zbt0", "ss", "-Hltn"):
        assert time.time() < limit and p.poll() is None, "opentracker does not run"
        time.sleep(0.1)
    return p


URL = "http://10.77.0.1:6969/announce"


def counted(t, what):
    """complete, incomplete and downloaded, from the tracker's scrape."""
    script = ("import sys,urllib.request as u; "
              "print(u.urlopen('http://10.77.0.1:6969/scrape?info_hash='+''.join('%%%02x'%b for b in bytes.fromhex(sys.argv[1])[:20]),timeout=5).read())")
    h = sh(ZBT, "show", t).split(what + " info hash")[1].split()[0]
    text = sh("ip", "netns", "exec", "zbt0", "python3", "-I", "-c", script, h)
    import re
    n = lambda k: int((re.search(rf"\d:?{k}i(\d+)e", text) or [0, 0])[1])
    return n("complete"), n("incomplete"), n("downloaded")


def listed(t, what):
    script = ("import sys,urllib.request as u; h=''.join('%%%02x'%b for b in bytes.fromhex(sys.argv[1])[:20]); "
              "r=u.urlopen('http://10.77.0.1:6969/announce?info_hash='+h+'&peer_id='+'q'*20+'&port=9&uploaded=0&downloaded=0&left=1&compact=1',timeout=5).read(); "
              "p=r.split(b'5:peers')[1].split(b':',1); p=p[1][:int(p[0])]; print([('.'.join(map(str,p[i:i+4])), p[i+4]*256+p[i+5]) for i in range(0,len(p),6)])")
    h = sh(ZBT, "show", t).split(what + " info hash")[1].split()[0]
    return sh("ip", "netns", "exec", "zbt0", "python3", "-I", "-c", script, h).strip()


def early():
    """The one that downloads asks before anyone has the torrent."""
    t = tracked("v2", "--tracker", URL)
    opentracker(t)
    a, b = fresh("a"), fresh("b")
    g = zbt(2, "get", "--local-trackers", "-d", a, "--listen", at(2), "--timeout", "50", t)
    h = zbt(3, "get", "--local-trackers", "-d", b, "--timeout", "50", t)
    time.sleep(2)
    zbt(1, "seed", "--local-trackers", "-d", f"{WORK}/src", "--listen", at(1), t)
    assert finish(g, 12) == 0, "the seed does not call"
    assert finish(h, 45) == 0, "it does not ask again"
    same(a)
    same(b)


def tracker(v):
    """Nobody is given an address: all of them ask opentracker."""
    t = tracked(v, "--tracker", "http://10.77.0.1:1/announce", "--tracker", URL)
    opentracker(t)
    zbt(1, "seed", "--local-trackers", "-d", f"{WORK}/src", "--listen", at(1), t)
    time.sleep(2.5)
    a, b, c = fresh("a"), fresh("b"), fresh("c")
    l = lt(2, "get", t, a)
    g = zbt(3, "get", "--local-trackers", "-d", b, "--timeout", "30", "--listen", at(3), t)
    m = zbt(4, "get", "--local-trackers", "-d", c, "--timeout", "30", magnet(t))
    assert finish(g) == 0 and finish(m) == 0 and finish(l) == 0
    for d in (a, b, c):
        same(d)
    for half in ("v1", "v2") if v == "hybrid" else (v,):
        complete, incomplete, downloaded = counted(t, half)
        # Those that left have said so, and that they were complete. libtorrent is not given the time to.
        there = listed(t, half)
        assert "'10.77.0.2'" in there and "'10.77.0.4'" not in there and "'10.77.0.5'" not in there, there
        assert 1 <= complete <= 2 and incomplete == 0, (half, complete, incomplete)
        assert downloaded >= 2, downloaded


def private():
    """The first tracker goes away; the second takes over. Peers are not passed on."""
    t = tracked("v2", "--private", "--tracker", URL)
    p = opentracker(t)
    s = zbt(1, "seed", "--local-trackers", "-d", f"{WORK}/src", "--listen", at(1), t)
    time.sleep(2.5)
    d = fresh("d")
    assert finish(zbt(2, "get", "--local-trackers", "-d", d, "--timeout", "30", t)) == 0
    same(d)
    stop(p)
    time.sleep(0.5)
    # Without a tracker nobody is found, and nothing breaks.
    assert finish(zbt(3, "get", "--local-trackers", "-d", fresh("e"), "--timeout", "4", t)) == 1
    s.terminate()
    assert s.wait(6) == 0, "the seed did not end in order"


COUNTER = r"""
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        print(s.server.server_port, s.path[:40], flush=True)
        if s.path.startswith("/to/"):
            s.send_response(302)
            s.send_header("Location", "http://" + s.path[4:].split("?")[0] + "/admin?x=1")
            s.send_header("Content-Length", "0")
            return s.end_headers()
        b = b"d8:intervali60e5:peers0:e"
        s.send_response(200)
        s.send_header("Content-Length", str(len(b)))
        s.end_headers()
        s.wfile.write(b)
    def log_message(*a): pass
http.server.ThreadingHTTPServer((sys.argv[1], int(sys.argv[2])), H).serve_forever()
"""


def tracker_addresses():
    """A tracker with a public address, as far as the namespace knows, sends to private ones; and
    names lead there. It is an address of the namespace itself, which has no route to the real one.
    The one who seeds has the services."""
    sh("ip", "-n", "zbt1", "addr", "add", "9.9.9.9/32", "dev", "lo")
    os.makedirs("/etc/netns/zbt1", exist_ok=True)
    with open("/etc/netns/zbt1/hosts", "w") as f:
        f.write("127.0.0.1 loop.example.com\n10.77.0.2 lan.example.com\n9.9.9.9 good.example.com\n")
    try:
        start(1, "python3", "-I", "-c", COUNTER, "9.9.9.9", "8000", name="public")
        start(1, "python3", "-I", "-c", COUNTER, "127.0.0.1", "8001", name="own")
        start(1, "python3", "-I", "-c", COUNTER, "10.77.0.2", "8001", name="lan")
        time.sleep(1)
        urls = ["http://good.example.com:8000/announce", "http://loop.example.com:8001/announce", "http://lan.example.com:8001/announce"]
        urls += [f"http://9.9.9.9:8000/to/{x}" for x in ("127.0.0.1:8001", "loop.example.com:8001", "10.77.0.2:8001", "2130706433:8001", "localhost.:8001", "[::ffff:127.0.0.1]:8001")]
        for i, url in enumerate(urls):
            t = tracked("v2", "--tracker", url)
            p = zbt(1, "seed", "-d", f"{WORK}/src", "--listen", at(1), t, name=f"seed{i}")
            time.sleep(1.5)
            stop(p)
            log = open(f"{case_dir}/seed{i}.log").read()
            assert ("not a public address" in log) == (i != 0), (url, log)
            os.remove(t)
        read = lambda n: open(f"{case_dir}/{n}.log").read()
        assert "/announce?" in read("public") and read("public").count("/to/") >= 6, read("public")
        assert read("own") == "" and read("lan") == "", read("own") + read("lan")
    finally:
        sh("ip", "-n", "zbt1", "addr", "del", "9.9.9.9/32", "dev", "lo")
        shutil.rmtree("/etc/netns/zbt1")


HOSTILE = r"""
import os, random, socket, sys, time
kind, peer, info = sys.argv[1], (sys.argv[2], 6881), bytes.fromhex(sys.argv[3])
r = random.Random(1)
hello = b"\x13BitTorrent protocol" + bytes([0, 0, 0, 0, 0, 0x10, 0, 0x04]) + info[:20]
held = []
end = time.time() + 25
while time.time() < end:
    try:
        s = socket.create_connection(peer, 2)
        if kind == "silent":
            held.append(s)
            held = held[-400:]
            time.sleep(0.01)
        elif kind == "noise":
            s.sendall(r.choice([os.urandom(1000), hello[:r.randrange(48)], hello + os.urandom(20 + r.randrange(3000))]))
            s.close()
        else:
            # Interested, asks for a lot and reads nothing.
            s.sendall(hello + os.urandom(20) + bytes([0, 0, 0, 1, 2]))
            # Every other one goes over the limit; the rest stay below it and hold on.
            many = len(held) % 2
            held.append(s)
            for i in range(20000 if many else 400):
                s.sendall((13).to_bytes(4, "big") + b"\6" + r.randrange(400).to_bytes(4, "big") + bytes(4) + (16384).to_bytes(4, "big"))
    except OSError:
        pass
"""


def hostile():
    t = torrent("data", "v2")
    info = sh(ZBT, "show", t).split("v2 info hash")[1].split()[0]
    s = zbt(0, "seed", "-d", f"{WORK}/src", "--listen", at(0), t)
    time.sleep(1)
    with open(f"{case_dir}/hostile.py", "w") as f:
        f.write(HOSTILE)
    for i, kind in ((2, "silent"), (3, "noise"), (4, "greedy")):
        start(i, "python3", "-I", f"{case_dir}/hostile.py", kind, "10.77.0.1", info)
    time.sleep(3)
    assert established(0, 2) and established(0, 4), "the hostile ones are not connected"
    for k in range(3):
        d = fresh(f"d{k}")
        assert finish(zbt(1, "get", "-d", d, "--peer", at(0), "--timeout", "15", t, name=f"get{k}")) == 0, "kept out by strangers"
        same(d)
        time.sleep(1)
    assert s.poll() is None, "seed ended"
    memory = int(next(l for l in open(f"/proc/{s.pid}/status") if l.startswith("VmHWM")).split()[1])
    print(f"      seed's memory at most {memory >> 10} MiB")
    assert memory < 300 << 10


def dht_node(i, *a):
    return start(i, PYTHON, "-W", "ignore", "-I", f"{HERE}/lt_dht.py", f"10.77.0.{i + 1}", *a, name=f"node{i}")


def said(name, text, seconds=60):
    """The first line of a log with this text."""
    end = time.time() + seconds
    while time.time() < end:
        for l in open(f"{case_dir}/{name}.log", errors="replace"):
            if text in l:
                return l.strip()
        time.sleep(0.2)
    raise AssertionError(f"{name} did not say {text!r} in {seconds} s")


def over_dht(seed, get, link=False, node="lt"):
    """Nobody is told about anybody: they only know the same DHT node."""
    t = torrent("data", "hybrid")
    if node == "lt":
        dht_node(0)
    else:
        # Some other torrent, and its DHT node.
        zbt(0, "seed", "--dht", "--local-dht", "--no-trackers", "--listen", at(0), "-d", f"{WORK}/src", torrent("single", "v2"))
        torrent("data", "hybrid")
    time.sleep(1)
    if seed == "zbt":
        zbt(1, "seed", "--local-dht", "--dht-node", at(0), "--no-trackers", "--listen", at(1), "-d", f"{WORK}/src", t)
    else:
        lt(1, "seed", t, f"{WORK}/src", f"--dht={at(0)}")
    time.sleep(3)
    out = fresh("out")
    w = magnet(t) if link else t
    if get == "zbt":
        p = zbt(2, "get", "--local-dht", "--dht-node", at(0), "--no-trackers", "--listen", at(2), "-d", out, w)
    else:
        p = lt(2, "get", w, out, f"--dht={at(0)}")
    assert finish(p, 90) == 0, "get failed"
    same(out)


def dht_announced():
    """Who began with a magnet link is found by others as soon as it has the metadata."""
    t = torrent("data", "v2")
    dht_node(0)
    time.sleep(1)
    lt(1, "seed", t, f"{WORK}/src")
    zbt(2, "get", "--stay", "--local-dht", "--dht-node", at(0), "--no-trackers", "--listen", at(2), "--peer", at(1), "-d", fresh("out"), magnet(t))
    said("node0", "10.77.0.3", 15)


def dht_private():
    t = f"{case_dir}/private.torrent"
    sh(ZBT, "create", "--private", "--piece-length", "65536", "-o", t, f"{WORK}/src/data")
    dht_node(0)
    time.sleep(1)
    zbt(1, "seed", "--local-dht", "--dht-node", at(0), "--no-trackers", "--listen", at(1), "-d", f"{WORK}/src", t)
    time.sleep(3)
    # Not without a word about the private address either.
    assert finish(zbt(2, "get", "--dht-node", at(0), "-d", fresh("none"), t, name="refused")) != 0
    said("refused", "--local-dht allows it", 1)
    p = zbt(2, "get", "--local-dht", "--dht-node", at(0), "--no-trackers", "--listen", at(2), "--timeout", "15", "-d", fresh("out"), t)
    assert finish(p, 40) != 0, "a private torrent was found"
    log = open(f"{case_dir}/node0.log").read()
    assert "nodes" in log and "announce" not in log, "a private torrent was announced"


def item_get(i, *a):
    p = zbt(i, "item", "get", "--local-dht", "--dht-node", at(0), *a, name="get")
    assert finish(p, 40) == 0, "item get failed"
    return open(f"{case_dir}/get.log").read()


def item_put(i, *a, name="put"):
    p = zbt(i, "item", "put", "--local-dht", "--dht-node", at(0), *a, name=name)
    return finish(p, 40), open(f"{case_dir}/{name}.log").read()


def item_to_lt(signed):
    dht_node(0)
    time.sleep(1)
    more = []
    if signed:
        sh(ZBT, "key", f"{case_dir}/key")
        more = ["--key", f"{case_dir}/key", "--seq", "7", "--salt", "channel"]
    code, log = item_put(1, *more, "Hello World!")
    assert code == 0, "item put failed"
    name = log.split()[0]
    if not signed:
        assert name == "e5f96f6f38320f0f33959cb4d3d656452117aadb", "not the target in BEP 44"
        dht_node(2, at(0), "--get", name)
    else:
        dht_node(2, at(0), "--get-signed", name, "--salt", "channel")
    said("node2", "Hello World!")


def item_from_lt(signed):
    dht_node(0)
    time.sleep(1)
    if signed:
        dht_node(2, at(0), "--put-signed", "Hello World!", "--salt", "foobar")
        said("node2", "dht_put_alert")
        out = item_get(1, "--salt", "foobar", "77ff84905a91936367c01360803104f92432fcd904a43511876df5cdf3e7e548")
    else:
        dht_node(2, at(0), "--put", "Hello World!")
        said("node2", "dht_put_alert")
        out = item_get(1, "e5f96f6f38320f0f33959cb4d3d656452117aadb")
    assert "Hello World!" in out, out


def item_replaced():
    dht_node(0)
    time.sleep(1)
    sh(ZBT, "key", f"{case_dir}/key")
    key = ["--key", f"{case_dir}/key"]
    code, log = item_put(1, *key, "--seq", "1", "one")
    assert code == 0, log
    code, log = item_put(1, *key, "--seq", "2", "two", name="put2")
    assert code == 0, log
    code, more = item_put(1, *key, "--seq", "1", "one", name="put3")
    assert code != 0 and "number 2 is stored already" in more, more
    out = item_get(3, log.split()[0])
    assert "two" in out and "number 2" in out, out


if os.geteuid() != 0:
    sys.exit("root is needed for the network namespaces")
shutil.rmtree(WORK, ignore_errors=True)
os.makedirs(WORK)
make()
network(True)
failed = 0
total = 0
try:
    for name, run in cases():
        if ONLY and not any(o in name for o in ONLY):
            continue
        what_name = "single" if "single" in name else "data"
        case_dir = f"{WORK}/case-{name}"
        os.makedirs(case_dir)
        began = time.time()
        total += 1
        try:
            run()
            print(f"ok    {name}  {time.time() - began:.1f} s", flush=True)
        except Exception as e:
            failed += 1
            print(f"FAIL  {name}: {type(e).__name__} {e}", flush=True)
            for f in sorted(os.listdir(case_dir)):
                if f.endswith(".log"):
                    print(f"--- {f}\n" + "".join(open(f"{case_dir}/{f}", errors="replace").readlines()[-8:]), flush=True)
        for p in running:
            stop(p)
        running.clear()
        shutil.rmtree(case_dir, ignore_errors=True) if not failed else None
finally:
    network(False)
print(f"{total} cases, {failed} failed")
sys.exit(1 if failed else 0)
