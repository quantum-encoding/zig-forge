"""A raw SSH client that can say anything at any time. For attacks on servers; not a library."""
import os, socket, struct, hashlib
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms
from cryptography.hazmat.primitives.poly1305 import Poly1305
from cryptography.hazmat.primitives import serialization as ser

GCM, CHACHA = "aes256-gcm@openssh.com", "chacha20-poly1305@openssh.com"
def s(b): b = b.encode() if isinstance(b, str) else b; return struct.pack(">I", len(b)) + b
def u(n): return struct.pack(">I", n & 0xffffffff)
def mpint(b):
    b = b.lstrip(b"\0"); return s((b"\0" if b and b[0] & 0x80 else b"") + b)
class Closed(Exception): pass

class Clear:
    tag, block = 0, 8
    def seal(self, seq, p): return p
class Gcm:
    tag, block = 16, 16
    def __init__(self, key, iv): self.a, self.iv = AESGCM(key[:32]), bytearray(iv)
    def nonce(self):
        n = bytes(self.iv); c = (struct.unpack(">Q", n[4:])[0] + 1) & (2**64 - 1); self.iv[4:] = struct.pack(">Q", c); return n
    def seal(self, seq, p): return p[:4] + self.a.encrypt(self.nonce(), p[4:], p[:4])
    def length(self, seq, h): return h
    def open(self, seq, h, rest): return self.a.decrypt(self.nonce(), rest, h)
class ChaCha:
    tag, block = 16, 8
    def __init__(self, key, iv): self.k2, self.k1 = key[:32], key[32:]
    def x(self, k, ctr, seq, d): return Cipher(algorithms.ChaCha20(k, struct.pack("<Q", ctr) + struct.pack(">Q", seq)), None).encryptor().update(d)
    def seal(self, seq, p):
        c = self.x(self.k1, 0, seq, p[:4]) + self.x(self.k2, 1, seq, p[4:])
        return c + Poly1305.generate_tag(self.x(self.k2, 0, seq, b"\0" * 32), c)
    def length(self, seq, h): return self.x(self.k1, 0, seq, h)
    def open(self, seq, h, rest):
        Poly1305.verify_tag(self.x(self.k2, 0, seq, b"\0" * 32), h + rest[:-16], rest[-16:]); return self.x(self.k2, 1, seq, rest[:-16])

class Peer:
    def __init__(self, port, cipher=GCM, strict=True, ext=True, timeout=5, key=None, user=None):
        self.sock = socket.create_connection(("127.0.0.1", port)); self.sock.settimeout(timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.cipher, self.strict, self.ext = cipher, strict, ext
        self.key = key; self.user = user or os.environ.get("USER", "me")
        self.tx, self.rx, self.ts, self.rs = Clear(), Clear(), 0, 0
        self.buf, self.sid, self.log = b"", None, []
        self.peer_strict = False
    def raw(self, b): self.sock.sendall(b)
    def version(self, line=b"SSH-2.0-peer"):
        self.vc = line; self.raw(line + b"\r\n")
        while b"\n" not in self.buf: self.more()
        l, self.buf = self.buf.split(b"\n", 1); self.vs = l.rstrip(b"\r")
    def more(self):
        try: d = self.sock.recv(65536)
        except ConnectionError: raise Closed()
        if not d: raise Closed()
        self.buf += d
    def packet(self, payload, pad=None):
        t = self.tx; n = 1 + len(payload) + (4 if t.tag == 0 or False else 0)
        p = t.block - n % t.block
        if p < 4: p += t.block
        if pad is not None: p = pad
        b = t.seal(self.ts, struct.pack(">IB", 1 + len(payload) + p, p) + payload + b"\0" * p)
        self.ts = (self.ts + 1) & 0xffffffff
        return b
    def send(self, payload):
        try: self.raw(self.packet(payload))
        except ConnectionError: raise Closed()
    def need(self, n):
        while len(self.buf) < n: self.more()
    def recv(self):
        self.need(4); t = self.rx
        n = struct.unpack(">I", self.buf[:4] if t.tag == 0 else t.length(self.rs, self.buf[:4]))[0]
        self.need(4 + n + t.tag); h, rest = self.buf[:4], self.buf[4:4 + n + t.tag]; self.buf = self.buf[4 + n + t.tag:]
        p = rest if t.tag == 0 else t.open(self.rs, h, rest)
        self.rs = (self.rs + 1) & 0xffffffff
        m = p[1:len(p) - p[0]]; self.log.append(m[0])
        return m
    def expect(self, *kinds, skip=(2, 3, 4, 7, 53, 80)):
        while True:
            m = self.recv()
            if m[0] in kinds: return m
            if m[0] == 1: raise Closed(m)
            if m[0] in skip: continue
            raise AssertionError(f"{m[0]} instead of {kinds}")
    def kexinit(self, kex=None, guess=False):
        names = kex or ",".join(["curve25519-sha256"] + (["ext-info-c"] if self.ext and not self.sid else []) + (["kex-strict-c-v00@openssh.com"] if self.strict and not self.sid else []))
        self.ic = bytes([20]) + os.urandom(16) + s(names) + s("ssh-ed25519") + s(self.cipher) * 2 + s("hmac-sha2-256") * 2 + s("none") * 2 + s("") * 2 + bytes([guess]) + u(0)
        return self.ic
    def kex_a(self): self.send(self.kexinit())
    def kex_b(self):
        self.isrv = self.expect(20)
        if not self.sid: self.peer_strict = b"kex-strict-s-v00@openssh.com" in self.isrv
        self.x = X25519PrivateKey.generate()
        self.qc = self.x.public_key().public_bytes(ser.Encoding.Raw, ser.PublicFormat.Raw)
        self.send(bytes([30]) + s(self.qc))
    def kex_c(self):
        m = self.expect(31); i = 1; f = []
        for _ in range(3): n = struct.unpack(">I", m[i:i + 4])[0]; f.append(m[i + 4:i + 4 + n]); i += 4 + n
        k = mpint(self.x.exchange(X25519PublicKey.from_public_bytes(f[1])))
        h = hashlib.sha256(b"".join(map(s, (self.vc, self.vs, self.ic, self.isrv, f[0], self.qc, f[1]))) + k).digest()
        self.sid = self.sid or h
        def d(c, n):
            o = hashlib.sha256(k + h + c + self.sid).digest()
            while len(o) < n: o += hashlib.sha256(k + h + o).digest()
            return o[:n]
        C = Gcm if self.cipher == GCM else ChaCha
        self.new = C(d(b"C", 64), d(b"A", 12)), C(d(b"D", 64), d(b"B", 12))
    def kex_d(self):
        both = self.strict and self.peer_strict
        self.send(bytes([21])); self.tx = self.new[0]
        if both: self.ts = 0
        self.expect(21); self.rx = self.new[1]
        if both: self.rs = 0
    def rekey(self): self.kex_a(); self.kex_b(); self.kex_c(); self.kex_d()
    def service(self): self.send(bytes([5]) + s("ssh-userauth")); self.expect(6)
    def none(self): self.send(bytes([50]) + s(self.user) + s("ssh-connection") + s("none")); return self.expect(51)
    def blob(self): return s("ssh-ed25519") + s(self.key.public_key().public_bytes(ser.Encoding.Raw, ser.PublicFormat.Raw))
    def offer(self): self.send(bytes([50]) + s(self.user) + s("ssh-connection") + s("publickey") + b"\0" + s("ssh-ed25519") + s(self.blob())); return self.expect(60)
    def signed(self, sid=None, user=None):
        r = bytes([50]) + s(user or self.user) + s("ssh-connection") + s("publickey") + b"\1" + s("ssh-ed25519") + s(self.blob())
        return r + s(s("ssh-ed25519") + s(self.key.sign(s(sid or self.sid) + r)))
    def auth(self): self.send(self.signed()); self.expect(52)
    def session(self): self.send(bytes([90]) + s("session") + u(0) + u(1 << 20) + u(32768)); m = self.expect(91); self.remote = struct.unpack(">I", m[5:9])[0]
    def close(self): self.sock.close()

def load(path): return ser.load_ssh_private_key(open(path, "rb").read(), None)
