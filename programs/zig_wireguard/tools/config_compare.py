#!/usr/bin/env python3
"""zwg's configuration parser against wireguard-tools' and inet_pton.

    python3 -I tools/config_compare.py <zwg> <wg>

In a new user and network namespace, gives each file to `wg setconf` on a kernel WireGuard
interface, reads it back with `wg showconf`, and compares with `zwg showconf`. Files that `wg`
takes and zwg refuses on purpose are listed as such and must be refused. Then 3000 generated
addresses: zwg must accept exactly those inet_pton does, with the same value.
"""
import base64
import ipaddress
import os
import random
import socket
import subprocess
import sys
import tempfile

K = "PrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM=\n"
P1 = "[Peer]\nPublicKey = GtL7fZc/bLnqZldpVofMCD6hDjrK28SsdLxevJ+qtKU=\n"
P2 = "[Peer]\nPublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=\n"
I = "[Interface]\n" + K

SAME = [
    I, I + "ListenPort = 51820\n", I + "ListenPort=0\n", I + "FwMark = 0xca6c\n", I + "FwMark = 51820\n", I + "FwMark = off\n",
    I + P1, I + P1 + P2, I + P1 + "AllowedIPs = 10.0.0.0/8, 192.168.1.7\nAllowedIPs = fd00::/8,::1\n" + P2 + "AllowedIPs = 0.0.0.0/0, ::/0\n",
    I + P1 + "AllowedIPs = 10.1.2.3/8, 2001:DB8::ffff/33\n",
    I + P1 + "Endpoint = 192.0.2.1:51820\nPersistentKeepalive = 25\n", I + P1 + "Endpoint = [2001:db8::1]:1\nPersistentKeepalive = off\n",
    I + P1 + "PresharedKey = /UwcSPg38hW/D9Y3tcS1FOV0K1wuURMbS0sesJEP5ak=\n",
    "# c\n\n [ Interface ] \n".replace(" [ Interface ] ", "  [interface]\t") + "privatekey\t=oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM= # x\r\n",
    I + P1 + "AllowedIPs = ::ffff:1.2.3.4/128, 1:2:3:4:5:6:7::\n", I + "ListenPort = 65535",
    # refused by both
    "PrivateKey = x\n", I + P1 + "AllowedIPs =\n", I + "ListenPort = -1\n", I + "FwMark = 0x1ffffffff\n", I + "FwMark = x\n",
    I + "Nonsense = 1\n", I + "PublicKey = GtL7fZc/bLnqZldpVofMCD6hDjrK28SsdLxevJ+qtKU=\n", "[Interfac]\n" + K,
    "[Interface]\nPrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM\n", "[Interface]\nPrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQN=\n",
    "[Interface]\nPrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQ==\n", "[Interface]\nPrivateKey = !K56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM=\n",
    I + "[Peer]\nAllowedIPs = 10.0.0.0/8\n", I + P1 + "AllowedIPs = 10.0.0.0/33\n", I + P1 + "AllowedIPs = ::/129\n", I + P1 + "AllowedIPs = 10.0.0/8\n",
    I + P1 + "AllowedIPs = 10.0.0.0/8,,\n", I + P1 + "PersistentKeepalive = 65536\n", I + P1 + "PersistentKeepalive = 1x\n",
    I + P1 + "Endpoint = 192.0.2.1\n", I + P1 + "Endpoint = [2001:db8::1]\n", I + P1 + "Endpoint = 192.0.2.1:\n", I + P1 + "Endpoint = [::1:5\n",
]
STRICTER = {
    "port 65536 (wg takes it as 0)": I + "ListenPort = 65536\n",
    "no private key": "[Interface]\nListenPort = 5\n",
    "the same peer twice": I + P1 + P1,
    "a setting twice": I + "ListenPort = 1\nListenPort = 2\n",
    "[Interface] twice": I + "[Interface]\n",
    "a +/- list change": I + P1 + "AllowedIPs = +10.0.0.0/8\n",
    "spaces inside a value": I + "ListenPort = 5 1\n",
}


def shape(text):
    """The meaning of `showconf` output, whatever the order and the spelling of addresses."""
    out, section = {"peers": {}}, None
    for line in text.splitlines():
        if line == "[Interface]":
            section = out
        elif line == "[Peer]":
            section = {}
        elif line.strip():
            k, v = line.split(" = ", 1)
            if k == "AllowedIPs":
                v = sorted(str(ipaddress.ip_network(x, strict=False)) for x in v.split(", ") if x != "(none)")
                if not v:
                    continue
            if k == "Endpoint":
                host, port = v.rsplit(":", 1)
                v = (str(ipaddress.ip_address(host.strip("[]"))), port)
            if k == "PrivateKey":
                # The kernel keeps the clamped key; the two are the same key to X25519.
                raw = bytearray(base64.b64decode(v))
                raw[0] &= 248
                raw[31] = raw[31] & 127 | 64
                v = raw.hex()
            section[k] = v
            if k == "PublicKey":
                out["peers"][v] = section
    return out


def main():
    zwg, wg = map(os.path.abspath, sys.argv[1:3])
    if os.environ.get("ZWG_INSIDE") != "1":
        os.execvpe("unshare", ["unshare", "-Urnm", "--", sys.executable, "-I", os.path.abspath(__file__), zwg, wg], {**os.environ, "ZWG_INSIDE": "1"})
    subprocess.run(["mount", "-t", "tmpfs", "tmpfs", "/run"], check=True)
    d = tempfile.mkdtemp(dir="/run")
    path = os.path.join(d, "t.conf")

    def put(text):
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(text)

    def ours():
        r = subprocess.run([zwg, "showconf", path], capture_output=True, text=True)
        assert r.returncode in (0, 1), f"zwg died: {r.returncode} {r.stderr}"
        return shape(r.stdout) if r.returncode == 0 else None

    def theirs():
        subprocess.run(["ip", "link", "add", "wgt", "type", "wireguard"], check=True)
        try:
            if subprocess.run([wg, "setconf", "wgt", path], capture_output=True, env={"WG_ENDPOINT_RESOLUTION_RETRIES": "0"}).returncode != 0:
                return None
            return shape(subprocess.run([wg, "showconf", "wgt"], capture_output=True, text=True, check=True).stdout)
        finally:
            subprocess.run(["ip", "link", "del", "wgt"], check=True)

    bad = taken = 0
    for text in SAME:
        put(text)
        a, b = ours(), theirs()
        taken += b is not None
        if a != b:
            bad += 1
            print(f"DIFFERS\n{text}\n  zwg {a}\n  wg  {b}")
    print(f"{len(SAME) - bad} of {len(SAME)} files agree with wg ({taken} accepted by it, {len(SAME) - taken} refused)")
    for what, text in STRICTER.items():
        put(text)
        ok = ours() is None and theirs() is not None
        bad += not ok
        print(f"{'ok  ' if ok else 'FAIL'} refused by zwg only: {what}")

    rng = random.Random(7)
    good4 = lambda: ".".join(str(rng.choice([0, 1, 9, 10, 99, 100, 255, 256, rng.randrange(300)])) for _ in range(rng.choice([4, 4, 4, 4, 3, 5])))
    group = lambda: "%x" % rng.choice([0, 1, 0xF, 0xFF, 0xFFFF, rng.randrange(1 << 16)])

    def address():
        kind = rng.randrange(4)
        if kind == 0:
            s = good4()
        elif kind == 1:
            s = ":".join(group() for _ in range(rng.choice([8, 8, 7, 9])))
        else:
            left, right = rng.randrange(6), rng.randrange(5)
            s = ":".join(group() for _ in range(left)) + "::" + ":".join(group() for _ in range(right))
            if kind == 3:
                s += ("" if s.endswith(":") else ":") + good4()
        if rng.randrange(4) == 0 and s:
            i = rng.randrange(len(s))
            s = s[:i] + rng.choice(["", ":", "0", ".", "g", "00", "::"]) + s[i + 1 :]
        return s

    lines, wanted, refused, wrong = [], [], [], 0
    for _ in range(3000):
        s = address()
        fam, bits = (socket.AF_INET6, 128) if ":" in s else (socket.AF_INET, 32)
        try:
            lines.append(s)
            wanted.append(ipaddress.ip_network((socket.inet_pton(fam, s), bits)))
        except OSError:
            lines.pop()
            refused.append(s)
    # The accepted ones fit in one file; each refused one needs its own.
    put(I + P1 + "AllowedIPs = " + ", ".join(lines) + "\n")
    got = ours()
    got = got and list(got["peers"].values())[0]["AllowedIPs"]
    if got != sorted(map(str, wanted)):
        wrong += 1
        print("DIFFERS: accepted addresses", None if got is None else set(got) ^ set(map(str, wanted)))
    refused = refused[:600]
    for s in refused:
        put(I + P1 + f"AllowedIPs = {s}/7\n")
        if ours() is not None:
            wrong += 1
            print("ACCEPTED BY zwg ONLY:", repr(s))
    print(f"{len(lines)} generated addresses accepted with inet_pton's value, {len(refused)} refused with it, {wrong} differences")
    sys.exit(1 if bad or wrong else 0)


if __name__ == "__main__":
    main()
