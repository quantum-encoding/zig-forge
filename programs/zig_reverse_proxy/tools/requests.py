"""Requests, whole and damaged where servers are known to differ, for smuggle.py and h11_partner.py."""
import random

SMUGGLED = b"GET /smuggled HTTP/1.1\r\nHost: evil\r\n\r\n"
TARGETS = [b"/x", b"/x?a=b", b"/x/%2e/y", b"/x/../y", b"//x", b"/x;p=1", b"http://b/x", b"*", b"/%zz", b"/x#y", b"/x y", b"/x\ty", b"/\xc3\xa4", b"x", b"/x%0d%0aA:b", b"/x\\y"]
CODINGS = [b"chunked", b"Chunked", b" chunked", b"chunked ", b"\tchunked", b"xchunked", b"chunked, chunked", b"gzip, chunked", b"chunked, identity", b"identity", b"\"chunked\"", b"chunked\x0b", b"chunked\x00", b"chunked;q=1", b"", b"\r\n chunked", b"chun\r\n ked"]
LENGTHS = [b"%d", b"+%d", b"-%d", b"0%d", b"%d ", b"%d, %d", b"0x%x", b"%d.0", b"%d\x00", b"\x0b%d", b"%d_0", b"\r\n %d", b""]
NAMES = [b"%s", b"%s ", b" %s", b"\t%s", b"%s\t", b"X-%s", b"%s\x00", b"\x0b%s", b"%s\x0b", b"X\r%s", b"X: 1\n%s", b"X: 1\r%s", b"%s:x"]
ENDS = [b"\r\n"] * 12 + [b"\n", b"\r", b"\r\r\n", b"\r\n\r\n", b"\x0b\r\n"]


def chunks(r, body):
    out = b""
    while body:
        n = r.randint(1, len(body)); part, body = body[:n], body[n:]
        size = b"%x" % n
        if r.random() < .12: size = r.choice([b"0%x", b"+%x", b" %x", b"%x ", b"0x%x", b"%x;a=b", b"%x;a\nb", b"%x;\r", b"1%016x", b"%X", b"%x_0", b"\n%x"]) % n
        out += size + (r.choice([b"\n", b"\r", b"\r\r\n"]) if r.random() < .04 else b"\r\n") + part + (r.choice([b"\n", b"", b"X\r\n", b"\r"]) if r.random() < .04 else b"\r\n")
    end = b"0\r\n\r\n"
    if r.random() < .12: end = r.choice([b"0\r\nA: b\r\n\r\n", b"00\r\n\r\n", b"0;x\r\n\r\n", b"0\n\n", b"0\r\n", b"-0\r\n\r\n", b"0\r\nContent-Length: 5\r\n\r\n", b"\r\n\r\n", b"0\r\r\n\r\n"])
    return out + end


def make(r, n, clean=.25):
    """The bytes for one connection. `X-N` carries `n`."""
    odd = (lambda p: False) if r.random() < clean else (lambda p: r.random() < p)
    end = lambda: r.choice(ENDS) if odd(.1) else b"\r\n"
    method = r.choice([b"GET", b"POST", b"POST", b"PUT", b"HEAD", b"DELETE", b"OPTIONS"] + ([b"FOO", b"get", b"G ET", b"CONNECT", b"TRACE", b""] if odd(.2) else []))
    target = r.choice(TARGETS) if odd(.25) else b"/x%d?q=%d" % (n, n)
    version = r.choice([b"HTTP/1.0", b"HTTP/1.0", b"HTTP/1.2", b"HTTP/2.0", b"http/1.1", b"HTTP/1.1 ", b"", b"HTTP/01.1", b"HTTP/1.1x"]) if odd(.2) else b"HTTP/1.1"
    line = method + (b"  " if odd(.03) else b" ") + target + (r.choice([b"\t", b"  ", b""]) if odd(.04) else b" ") + version + end()
    body = bytes(r.choice(b"ab\r\n0:") for _ in range(r.randint(0, 40)))
    if r.random() < .3: body += SMUGGLED
    hs = [b"Host: a"] if not odd(.05) else r.choice([[], [b"Host: a", b"Host: b"], [b"Host : a"], [b"Host: a b"], [b"Host: a", b"host:b"], [b"Host:"]])
    hs.append(b"X-N: %d" % n)
    kind = r.choice(["none", "length", "chunked", "both"] if odd(.5) else ["none", "length", "chunked"])
    if method in (b"GET", b"HEAD") and r.random() < .6: kind = "none"
    sent = b""
    if kind in ("length", "both"):
        size = len(body) if not odd(.1) else r.choice([0, 5, len(body) + 3, len(body) // 2, 2**63, 2**64, 2**64 + len(body)])
        form = r.choice(LENGTHS) if odd(.25) else b"%d"
        hs.append((r.choice(NAMES) if odd(.2) else b"%s") % b"Content-Length" + b": " + (form % ((size,) * form.count(b"%")) if b"%" in form else form))
        if odd(.1): hs.append(b"Content-Length: %d" % r.choice([size, 0, 5]))
        sent = body
    if kind in ("chunked", "both"):
        hs.append((r.choice(NAMES) if odd(.25) else b"%s") % b"Transfer-Encoding" + b": " + (r.choice(CODINGS) if odd(.35) else b"chunked"))
        if odd(.1): hs.append(b"Transfer-Encoding: " + r.choice(CODINGS))
        sent = chunks(r, body)
    if odd(.15): hs.append(r.choice([b"Connection: Content-Length", b"Connection: Transfer-Encoding", b"Connection: keep-alive", b"Expect: 100-continue", b"Upgrade: h2c", b"X_N: 9", b"X: \xff", b"X", b": x", b" folded: 1", b"Content_Length: 5", b"X: " + b"y" * 9000, b"Connection: Host"]))
    r.shuffle(hs)
    out = line + b"".join(h + end() for h in hs) + end() + sent
    if r.random() < .3: out += SMUGGLED
    if odd(.05):
        i = r.randrange(len(out)); out = out[:i] + bytes([r.randrange(256)]) + out[i + r.randint(0, 1):]
    return (b"\r\n" + out) if odd(.02) else out
