"""The patch format as FORMAT.md has it, without any of this library's code: a second
implementation to compare with. It needs the program zstd.

reference.py apply OLD PATCH NEW    apply, with every rule of the format checked
reference.py make OLD NEW PATCH     a plain patch, from the matches difflib finds in blocks
"""
import difflib, hashlib, math, struct, subprocess, sys

def need(x, what):
    if not x: sys.exit("refused: " + what)

def zstd(args, b):
    r = subprocess.run(["zstd", "-q", *args], input=b, capture_output=True)
    need(r.returncode == 0, "zstd: " + r.stderr.decode().strip())
    return r.stdout

M = 0xffffffff
def near(x): return math.floor(abs(x) + .5) * (1 if x >= 0 else -1)
SQUASH = [min(4095, max(1, near(4096 / (1 + math.exp(-(i - 2048) / 256))))) for i in range(4096)]
STRETCH = [-2047] + [min(2047, max(-2047, near(256 * math.log(i / (4096 - i))))) for i in range(1, 4096)]
SHARE = [near(65536 / (n + 1.6)) for n in range(7)]

def mix(a, b):
    x = ((a ^ b * 0x9E3779B1 & M) * 0x85EBCA6B) & M
    return x ^ x >> 15

class Encode:
    def __init__(self): self.low, self.high, self.out = 0, M, bytearray()
    def bit(self, p, b):
        mid = self.low + ((self.high - self.low) * p >> 12)
        if b: self.high = mid
        else: self.low = mid + 1
        while self.low >> 24 == self.high >> 24:
            self.out.append(self.high >> 24)
            self.low, self.high = self.low << 8 & M, self.high << 8 & M | 255
        return b
    def end(self): return bytes(self.out) + struct.pack(">I", self.low)

class Decode:
    def __init__(self, b):
        need(len(b) >= 4, "differences"); self.low, self.high, self.b, self.at = 0, M, b, 4
        self.v = int.from_bytes(b[:4], "big")
    def bit(self, p, _):
        mid = self.low + ((self.high - self.low) * p >> 12)
        b = self.v <= mid
        if b: self.high = mid
        else: self.low = mid + 1
        while self.low >> 24 == self.high >> 24:
            self.low, self.high = self.low << 8 & M, self.high << 8 & M | 255
            need(self.at < len(self.b), "differences")
            self.v = self.v << 8 & M | self.b[self.at]; self.at += 1
        return int(b)

class Seven:
    def __init__(self): self.odds, self.w = [{} for _ in range(7)], {}
    def bit(self, c, v, choice, b):
        w = self.w.setdefault(choice, [20000] * 7)
        k = [x >> 14 for x in v]
        o = [t.get(i, (2048, 0)) for t, i in zip(self.odds, k)]
        x = [STRETCH[p] for p, _ in o]
        s = min(2047, max(-2047, sum(a * q for a, q in zip(x, w)) >> 16))
        p = SQUASH[s + 2048]
        b = c.bit(p, b)
        e = ((b << 12) - p) * 6
        for i in range(7): w[i] = min(1 << 20, max(-(1 << 20), w[i] + (x[i] * e + 8192 >> 14)))
        for t, i, (q, n) in zip(self.odds, k, o):
            t[i] = (q + (((4095 if b else 0) - q) * SHARE[n] + 32768 >> 16), min(n + 1, 6))
        return b

class Model:
    def __init__(self): self.zero, self.value, self.calm, self.calms, self.nonzero = Seven(), Seven(), [32768] * 256, 0, 0
    def piece(self, c, old, at, new_at, d):
        """Code the differences d, or decode as many as d if that is a number."""
        n = d if isinstance(d, int) else len(d)
        given, out = [0] * n if isinstance(d, int) else d, bytearray()
        g = lambda i: old[i] if 0 <= i < len(old) else 0
        num = lambda i: g(i) | g(i + 1) << 8 | g(i + 2) << 16 | g(i + 3) << 24
        shift, history, last, into = at - new_at & M, 0, 0, 0
        while len(out) < n:
            i = len(out)
            if n - i >= 32 and history == 0:
                p = self.calm[self.calms]
                b = c.bit(max(1, p >> 4), int(not any(given[i:i + 32])))
                self.calm[self.calms] = p + (65535 - p >> 5) if b else p - (p >> 5)
                self.calms = self.calms << 1 & 255 | b
                if b: out += bytes(32); last = 0; continue
            for i in range(i, min(n, i + 32)):
                q = at + i
                if history & 15 == 0: number, target, into, field = num(q), num(q) + q & M, 0, 0
                lane = q & 3; w = num(q - lane); a = q - lane
                if w & 0x7c000000 == 0x14000000: aim = a + ((w & 0x3ffffff) << 2) & M
                elif w & 0x9f000000 == 0x90000000: aim = ((a & M) >> 12) + (w >> 29 & 3 | (w >> 3 & 0x1ffffc)) + 0x40000000 & M
                else: aim = w
                rest = [mix(mix(target, into), mix(field, shift)), mix(mix(target >> 10, into | g(q - 1) << 8), mix(field, shift)),
                        mix(mix(aim >> 8, last & (1 << 8 * lane) - 1), mix(lane, shift)), mix(mix(number >> 8, into), field)]
                v = [mix(history & 0xffff, 0), mix(mix(g(q), g(q - 1)), mix(history & 7, g(q - 2) >> 4)), mix(last, lane)] + rest
                x = 0
                some = self.zero.bit(c, v, history & 255, int(given[i] != 0))
                if some:
                    u, x = [last & 0xffff, self.nonzero | 1 << 29, mix(g(q), last & 255 | (history & 15) << 8)] + rest, 1
                    for j in range(7, -1, -1):
                        t = x * 0x2545F491 & M
                        x = x << 1 | self.value.bit(c, [mix(y, t) for y in u], min(into, 3) * 4 + lane, given[i] >> j & 1)
                    x &= 255
                    self.nonzero = x
                out.append(x)
                history = (history << 1 | some) & M; last = last << 8 & 0xffffff | x; field = field << 8 & M | x; into = min(into + 1, 7)
        return bytes(out)

def apply(old, p):
    need(p[:8] == b"zdelta\0\1", "magic")
    size, sha, rsize, rsha, check = struct.unpack("<Q32sQ32s4s", p[8:92])
    need(hashlib.sha256(p[:88]).digest()[:4] == check, "header")
    need((size, sha) == (len(old), hashlib.sha256(old).digest()), "source")
    b, i, pos, out, model = zstd(["-dc", "--memory=8MB"], p[92:]), 0, 0, bytearray(), Model()
    while len(out) < rsize:
        n, c, e, d = struct.unpack("<4I", b[i:i + 16]); i += 16
        need(1 <= n <= 65536 and c + e + d <= 1 << 20 and i + c + e + d <= len(b), "segment")
        end, v = i + c, []
        for _ in range(3 * n):
            x = s = 0
            while True:
                need(i < end, "controls"); y = b[i]; i += 1
                x |= (y & 127) << s; s += 7
                if y < 128: break
            need(x < 1 << 64 and s <= 70 and (y or s == 7), "number")
            v.append(x)
        need(i == end and sum(v[n:2 * n]) == e, "lengths")
        extra, coder = b[i:i + e], Decode(b[i + e:i + e + d]) if any(v[:n]) else None
        i += e + d
        x = 0
        for copy, more, seek in zip(v[:n], v[n:2 * n], v[2 * n:]):
            need(copy or more, "empty piece")
            pos += -(seek + 1) // 2 if seek & 1 else seek // 2
            need(0 <= pos and pos + copy <= size, "position")
            if copy: out += bytes((a + q) & 255 for a, q in zip(old[pos:pos + copy], model.piece(coder, old, pos, len(out), copy), strict=True))
            pos += copy
            out += extra[x:x + more]; x += more
            need(len(out) <= rsize, "size")
        need(coder.at == d if coder else d == 0, "differences")
    need(i == len(b), "end")
    need((len(out), hashlib.sha256(out).digest()) == (rsize, rsha), "result")
    return bytes(out)

def num(x):
    b = bytearray()
    while x > 127: b.append(x & 127 | 128); x >>= 7
    return bytes(b + bytes([x]))

def make(old, new):
    head = b"zdelta\0\1" + struct.pack("<Q32sQ32s", len(old), hashlib.sha256(old).digest(), len(new), hashlib.sha256(new).digest())
    k = 16
    A, B = ([x[i:i + k] for i in range(0, len(x), k)] for x in (old, new))
    pieces, extra, at, pos = [], b"", 0, 0
    for m in difflib.SequenceMatcher(None, A, B, False).get_matching_blocks():
        a, b, n = m.a * k, m.b * k, min(m.size * k, len(new) - m.b * k, len(old) - m.a * k)
        b = min(b, len(new))
        # What stands between two matches at the same distance is copied with differences.
        if 0 < b - at == a - pos: pieces.append((b - at, 0, 0)); pos, at = a, b
        if b > at: pieces.append((0, b - at, 0)); extra += new[at:b]; at = b
        if n > 0: pieces.append((n, 0, a - pos)); pos = a + n; at = b + n
    c = b"".join(num(p[0]) for p in pieces) + b"".join(num(p[1]) for p in pieces) + b"".join(num(2 * p[2] if p[2] >= 0 else -2 * p[2] - 1) for p in pieces)
    coder, model, src, dst = Encode(), Model(), 0, 0
    for copy, more, seek in pieces:
        src += seek
        if copy: model.piece(coder, old, src, dst, bytes((y - x) & 255 for x, y in zip(old[src:src + copy], new[dst:dst + copy])))
        src += copy; dst += copy + more
    d = coder.end() if any(p[0] for p in pieces) else b""
    body = struct.pack("<4I", len(pieces), len(c), len(extra), len(d)) + c + extra + d if pieces else b""
    return head + hashlib.sha256(head).digest()[:4] + zstd(["-19", "-c"], body)

if __name__ == "__main__":
    f = [open(x, "rb").read() for x in sys.argv[2:4]]
    open(sys.argv[4], "wb").write({"apply": apply, "make": make}[sys.argv[1]](*f))
