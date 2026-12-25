#!/usr/bin/env python3
"""Writes signatures.txt and chains.txt to a directory: signatures and certificate chains made by
OpenSSL (through pyca/cryptography), and for each chain what OpenSSL's verifier says of it.
Usage: make_vectors.py OUTDIR. The keys are new each time and thrown away."""
import datetime, subprocess, sys, tempfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, mldsa, padding, rsa
from cryptography.x509.oid import NameOID
from OpenSSL import crypto

out = sys.argv[1]
message = b"zig_passkey"
H = {256: hashes.SHA256(), 384: hashes.SHA384(), 512: hashes.SHA512()}


def cbor(v):
    def head(major, n):
        for size, info in ((1, 24), (2, 25), (4, 26)):
            if n < 24:
                return bytes([major << 5 | n])
            if n < 1 << 8 * size:
                return bytes([major << 5 | info]) + n.to_bytes(size, "big")
    if isinstance(v, bytes):
        return head(2, len(v)) + v
    if isinstance(v, int):
        return head(0, v) if v >= 0 else head(1, -1 - v)
    items = sorted((cbor(k), cbor(x)) for k, x in v.items())
    return head(5, len(items)) + b"".join(k + x for k, x in items)


rows = []
for bits in (2048, 3072, 4096):
    key = rsa.generate_private_key(65537, bits)
    n, e = key.public_key().public_numbers().n, b"\1\0\1"
    for h, pkcs1, pss in ((256, -257, -37), (384, -258, -38), (512, -259, -39)):
        for alg, pad in ((pkcs1, padding.PKCS1v15()), (pss, padding.PSS(padding.MGF1(H[h]), h // 8))):
            rows.append((alg, {1: 3, 3: alg, -1: n.to_bytes(bits // 8, "big"), -2: e}, key.sign(message, pad, H[h])))
for alg, crv, curve, h in ((-7, 1, ec.SECP256R1(), 256), (-35, 2, ec.SECP384R1(), 384), (-47, 8, ec.SECP256K1(), 256), (-9, 1, ec.SECP256R1(), 256), (-51, 2, ec.SECP384R1(), 384)):
    key = ec.generate_private_key(curve)
    p, size = key.public_key().public_numbers(), curve.key_size // 8
    rows.append((alg, {1: 2, 3: alg, -1: crv, -2: p.x.to_bytes(size, "big"), -3: p.y.to_bytes(size, "big")}, key.sign(message, ec.ECDSA(H[h]))))
raw = lambda k: k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
for alg in (-8, -19):
    key = ed25519.Ed25519PrivateKey.generate()
    rows.append((alg, {1: 1, 3: alg, -1: 6, -2: raw(key)}, key.sign(message)))
for alg, kind in ((-48, mldsa.MLDSA44PrivateKey), (-49, mldsa.MLDSA65PrivateKey), (-50, mldsa.MLDSA87PrivateKey)):
    key = kind.generate()
    rows.append((alg, {1: 7, 3: alg, -1: raw(key)}, key.sign(message)))
with open(f"{out}/signatures.txt", "w") as f:
    for alg, key, signature in rows:
        f.write(f"{alg} {cbor(key).hex()} {signature.hex()}\n")

day = lambda y: datetime.datetime(y, 1, 1)
new = lambda: ec.generate_private_key(ec.SECP256R1())


def name(n):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, n)]) if n else x509.Name([])


def issue(subject, key, issuer, issuer_key, ca=True, path=None, start=2024, end=2050, h=256, usage=None, extra=None):
    b = x509.CertificateBuilder().subject_name(name(subject)).issuer_name(name(issuer)).public_key(key.public_key())
    b = b.serial_number(x509.random_serial_number()).not_valid_before(day(start)).not_valid_after(day(end))
    b = b.add_extension(x509.BasicConstraints(ca, path if ca else None), critical=True)
    if usage is not None:
        b = b.add_extension(x509.KeyUsage(True, False, False, False, False, usage, False, False, False), critical=True)
    if extra:
        b = b.add_extension(extra, critical=True)
    return b.sign(issuer_key, H[h])


rk, ik, jk, lk, xk = new(), new(), new(), new(), new()
root = issue("root", rk, "root", rk)
mid = issue("mid", ik, "root", rk)
sub = issue("sub", jk, "mid", ik)
leaf = lambda by="mid", k=None, **a: issue("leaf", lk, by, k or ik, ca=False, **a)
rsa_key = lambda bits: rsa.generate_private_key(65537, bits)
r2, r1 = rsa_key(2048), rsa_key(1024)
p384, p521 = ec.generate_private_key(ec.SECP384R1()), ec.generate_private_key(ec.SECP521R1())
constraints = x509.NameConstraints([x509.DirectoryName(name("elsewhere"))], None)
chains = {
    "one intermediate": ([leaf(), mid], [root]),
    "two intermediates": ([leaf("sub", jk), sub, mid], [root]),
    "root sent too": ([leaf(), mid, root], [root]),
    "second root with the same name": ([leaf(), mid], [issue("root", xk, "root", xk), root]),
    "RSA 2048 root, SHA-384": ([issue("leaf", lk, "r2", r2, ca=False, h=384)], [issue("r2", r2, "r2", r2)]),
    "P-384 root": ([issue("leaf", lk, "p384", p384, ca=False, h=384)], [issue("p384", p384, "p384", p384, h=384)]),
    "path length 0, one intermediate": ([leaf(), issue("mid", ik, "root", rk, path=0)], [root]),
    "path length 0, two intermediates": ([leaf("sub", jk), sub, issue("mid", ik, "root", rk, path=0)], [root]),
    "root with path length 0": ([leaf(), mid], [issue("root", rk, "root", rk, path=0)]),
    "missing intermediate": ([leaf()], [root]),
    "wrong order": ([leaf("sub", jk), mid, sub], [root]),
    "intermediate is no authority": ([leaf(), issue("mid", ik, "root", rk, ca=False)], [root]),
    "intermediate may not sign certificates": ([leaf(), issue("mid", ik, "root", rk, usage=False)], [root]),
    "intermediate may sign certificates": ([leaf(), issue("mid", ik, "root", rk, usage=True)], [root]),
    "expired leaf": ([leaf(end=2025), mid], [root]),
    "expired intermediate": ([leaf(), issue("mid", ik, "root", rk, end=2025)], [root]),
    "intermediate not valid yet": ([leaf(), issue("mid", ik, "root", rk, start=2030)], [root]),
    "intermediate by another key": ([leaf(), issue("mid", ik, "root", xk)], [root]),
    "leaf by another key": ([leaf("mid", xk), mid], [root]),
    "name constraints": ([leaf(), issue("mid", ik, "root", rk, extra=constraints)], [root]),
    "another root": ([leaf(), mid], [issue("other", xk, "other", xk)]),
    "RSA 1024 root": ([issue("leaf", lk, "r1", r1, ca=False)], [issue("r1", r1, "r1", r1)]),
    "P-521 root": ([issue("leaf", lk, "p521", p521, ca=False, h=512)], [issue("p521", p521, "p521", p521, h=512)]),
}
# pyca/cryptography does not sign with SHA-1; the openssl program does.
with tempfile.TemporaryDirectory() as d:
    pem = serialization.Encoding.PEM
    open(f"{d}/k", "wb").write(r2.private_bytes(pem, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    r = issue("r2", r2, "r2", r2)
    open(f"{d}/c", "wb").write(r.public_bytes(pem))
    open(f"{d}/l", "wb").write(serialization.load_pem_private_key(open(f"{d}/k", "rb").read(), None).public_key().public_bytes(pem, serialization.PublicFormat.SubjectPublicKeyInfo))
    open(f"{d}/x", "w").write("basicConstraints=critical,CA:FALSE\n")
    subprocess.run(["openssl", "req", "-new", "-key", f"{d}/k", "-subj", "/CN=leaf", "-out", f"{d}/r"], check=True)
    subprocess.run(["openssl", "x509", "-req", "-in", f"{d}/r", "-CA", f"{d}/c", "-CAkey", f"{d}/k", "-set_serial", "7", "-sha1", "-days", "9000", "-extfile", f"{d}/x", "-out", f"{d}/s"], check=True, capture_output=True)
    chains["signed with SHA-1"] = ([x509.load_pem_x509_certificate(open(f"{d}/s", "rb").read())], [r])

der = lambda c: c.public_bytes(serialization.Encoding.DER)
with open(f"{out}/chains.txt", "w") as f:
    for title, (chain, roots) in chains.items():
        store = crypto.X509Store()
        store.set_time(datetime.datetime(2027, 6, 1))
        for r in roots:
            store.add_cert(crypto.X509.from_cryptography(r))
        try:
            crypto.X509StoreContext(store, crypto.X509.from_cryptography(chain[0]), [crypto.X509.from_cryptography(c) for c in chain[1:]]).verify_certificate()
            verdict = "good"
        except crypto.X509StoreContextError as e:
            verdict = "bad: " + str(e)
        print(f"{title}: {verdict}")
        f.write("\t".join([title, verdict, ",".join(der(r).hex() for r in roots), ",".join(der(c).hex() for c in chain)]) + "\n")
