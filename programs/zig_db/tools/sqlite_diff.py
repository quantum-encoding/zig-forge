#!/usr/bin/env python3
"""Long random runs compared with SQLite: the same operations on both, every answer equal.

    python3 -I tools/sqlite_diff.py PATH/zig-db-audit FIRST_SEED SEEDS OPERATIONS

SQLite holds the pairs in `CREATE TABLE kv(k BLOB PRIMARY KEY, v BLOB) WITHOUT ROWID`.
zig-db-audit also checks every page of its file after each reopen, compaction and at the end.
"""
import os, random, shutil, sqlite3, struct, subprocess, sys, tempfile, zlib


def run(exe, seed, ops, work):
    r = random.Random(seed)
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("CREATE TABLE kv(k BLOB PRIMARY KEY, v BLOB) WITHOUT ROWID")
    space, longest = r.choice([(50, 8), (2000, 20), (200000, 60), (3000, 511)])
    growing = r.random() < 0.5
    script, want, inside = bytearray(), [], False

    def key():
        n = r.randrange(space)
        k = (b"%x" % (n * 2654435761 % 2**32)) if seed % 2 else (b"%08d" % n)
        return (k + bytes([n % 256]) * (n % longest))[:511]

    def rows(sql, k, n):
        got = db.execute(sql, (k, n)).fetchall()
        c = 0
        for a, b in got: c = zlib.crc32(b, zlib.crc32(a, c))
        return "%d %08x" % (len(got), c)

    for line in range(ops):
        x = r.random()
        op, k, v, n = "P", b"", b"", 0
        if x < (0.52 if growing else 0.40):
            k = key()
            v = r.randbytes(r.choice([0, 5, 40, 40, 200, 1000, 1010, 4064, 4065, 30000 if r.random() < 0.05 else 90]))
        elif x < 0.72: op, k = "D", key()
        elif x < 0.90: op, k = "G", key()
        elif x < 0.93: op, k, n = "S", key(), r.randrange(1, 300)
        elif x < 0.96: op, k, n = "R", key(), r.randrange(1, 300)
        elif x < 0.99: op = "C"
        elif x < 0.996: op = "A"
        elif x < 0.999: op = "O"
        else: op = "K"
        if op in "CAOK":
            if inside: db.execute("COMMIT" if op == "C" else "ROLLBACK")
            elif op in "CA": pass
            inside = False
        elif not inside:
            db.execute("BEGIN")
            inside = True
        if op == "P": db.execute("INSERT INTO kv VALUES(?1,?2) ON CONFLICT(k) DO UPDATE SET v=?2", (k, v))
        elif op == "D": want.append("%d %d" % (line, db.execute("DELETE FROM kv WHERE k=?", (k,)).rowcount))
        elif op == "G":
            got = db.execute("SELECT v FROM kv WHERE k=?", (k,)).fetchone()
            want.append("%d %s" % (line, "%08x" % zlib.crc32(got[0]) if got else "-"))
        elif op == "S": want.append("%d %s" % (line, rows("SELECT k,v FROM kv WHERE k>=? ORDER BY k LIMIT ?", k, n)))
        elif op == "R": want.append("%d %s" % (line, rows("SELECT k,v FROM kv WHERE k<=? ORDER BY k DESC LIMIT ?", k, n)))
        script += op.encode() + struct.pack("<HII", len(k), len(v), n) + k + v
    if inside: db.execute("ROLLBACK")
    want.append("end %d entries" % db.execute("SELECT count(*) FROM kv").fetchone()[0])
    path = os.path.join(work, "s%d" % seed)
    open(path, "wb").write(script)
    p = subprocess.run([exe, "replay", path, path + ".zdb"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    got = p.stdout.decode("utf-8", "replace").splitlines()
    if p.returncode != 0: return "exit code %d: %s" % (p.returncode, got[-3:])
    for a, b in zip(want, got):
        if a != b.split(",")[0]: return "SQLite says %r, zig_db %r" % (a, b)
    if len(want) != len(got): return "%d answers, not %d" % (len(got), len(want))
    os.remove(path); os.remove(path + ".zdb"); os.remove(path + ".zdb-lock")
    print("seed %d: %d answers equal, %s" % (seed, len(want), got[-1]), flush=True)


exe, first, seeds, ops = sys.argv[1], *map(int, sys.argv[2:5])
work = tempfile.mkdtemp(prefix="zig-db-diff-")
for seed in range(first, first + seeds):
    bad = run(exe, seed, ops, work)
    if bad: sys.exit("seed %d: DIFFERENT: %s (files kept in %s)" % (seed, bad, work))
shutil.rmtree(work)
print("%d seeds, %d operations each, SQLite %s: all equal" % (seeds, ops, sqlite3.sqlite_version))
