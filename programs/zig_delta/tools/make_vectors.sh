#!/bin/bash
# Makes the files of vectors/ with programs that are not this library:
# make_vectors.sh OLD_SQLITE3 NEW_SQLITE3 DIR. DIR has to be new. Sources and versions:
# vectors/README.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
old=$(realpath "$1") new=$(realpath "$2")
mkdir "$3"
out=$(realpath "$3")
tmp=$(mktemp -d)

part() { tail -c +500001 "$1" | head -c 60000; }
cd "$out"
part "$old" > sqlite.old
part "$new" > sqlite.new
bsdiff sqlite.old sqlite.new sqlite.bsdiff
python3 -I "$here/reference.py" make sqlite.old sqlite.new sqlite.zdelta

# From almost nothing and from nothing, and to nothing.
printf x > "$tmp/tiny"
touch "$tmp/empty"
head -c 3000 sqlite.new > "$tmp/short"
bsdiff "$tmp/tiny" "$tmp/short" from-tiny.bsdiff
bsdiff "$tmp/short" "$tmp/tiny" to-tiny.bsdiff
python3 -I "$here/reference.py" make "$tmp/empty" "$tmp/short" from-empty.zdelta
python3 -I "$here/reference.py" make "$tmp/short" "$tmp/empty" to-empty.zdelta

# bzip2: runs of every kind, all bytes, several blocks, and nothing.
cd "$tmp"
python3 -I - <<'P'
import hashlib
runs = b"".join(bytes([65 + i % 3]) * i for i in range(270)) + b"x" * 1000
every = bytes(range(256)) * 3
noise = b"".join(hashlib.sha256(bytes([i & 255, i >> 8])).digest() for i in range(1100))
blocks = noise[:3400] * 80
for n, b in dict(runs=runs, every=every, blocks=blocks, nothing=b"").items(): open(n + ".plain", "wb").write(b)
P
sha256sum ./*.plain | sed 's/\.\///; s/\.plain$/.bz2, decoded/' > "$out/SHA256SUMS"
cd "$out"
for n in runs every blocks; do bzip2 -1c "$tmp/$n.plain" > $n.bz2; done
bzip2 -9c "$tmp/nothing.plain" > nothing.bz2
sha256sum sqlite.old sqlite.new >> SHA256SUMS

# Controls that give nothing, as many as are taken and one more; and controls that copy or
# add more than the result has.
python3 -I - <<'P'
import bz2, struct
num = lambda v: struct.pack("<Q", v)
def patch(name, controls):
    c, d, e = map(bz2.compress, (controls, b"\1\1\1", b"xyz"))
    open(name + ".bsdiff", "wb").write(b"BSDIFF40" + num(len(c)) + num(len(d)) + num(2) + c + d + e)
patch("idle", bytes(24 * 1000) + num(2) + bytes(16))
patch("too-idle", bytes(24 * 1001) + num(2) + bytes(16))
patch("copies-more", num(3) + bytes(16))
patch("adds-more", num(1) + num(2) + bytes(8))
# Blocks longer than the first bytes say, by a run and by one byte.
for name, text in ("too-long-run", b"ab" * 60000), ("too-long", b"ab" * 50000 + b"c"):
    b = bytearray(bz2.compress(text))
    b[3] = ord("1")
    open(name + ".bz2", "wb").write(b)
P
