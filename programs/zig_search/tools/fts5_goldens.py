#!/usr/bin/env python3
"""Ask SQLite FTS5 the queries tests/oracle.zig asks zig_search.

    python3 -I tools/fts5_goldens.py SEED DOCS QUERIES > tests/fts5.txt

Lines, tab separated:
  V version            of SQLite
  D first second       a document of two fields; its number is the count of D lines before it
  S query n doc:score...   index of the first field only: every match and -bm25(), k1 1.2, b 0.75
  M query n doc...         index of both fields: every match
The words are lower-case ASCII, on which FTS5's tokenizer and UAX #29 agree.
"""
import random
import sqlite3
import sys

rnd = random.Random(int(sys.argv[1]))
DOCS, QUERIES = int(sys.argv[2]), int(sys.argv[3])
SYL = ["ba", "co", "di", "fu", "ga", "ke", "lo", "mi", "no", "pa", "re", "su", "ta", "vi", "zo"]
VOCAB = []
while len(VOCAB) < 400:
    w = "".join(rnd.choice(SYL) for _ in range(rnd.randint(1, 4)))
    if w not in VOCAB:
        VOCAB.append(w)
WEIGHTS = [1 / (i + 1) for i in range(len(VOCAB))]


def words(n):
    return rnd.choices(VOCAB, WEIGHTS, k=n)


docs = [(" ".join(words(rnd.randint(1, 60))), " ".join(words(rnd.randint(0, 12)))) for _ in range(DOCS)]
con = sqlite3.connect(":memory:")
con.execute("create virtual table one using fts5(a)")
con.execute("create virtual table two using fts5(a, b)")
for i, d in enumerate(docs):
    con.execute("insert into one(rowid, a) values (?, ?)", (i, d[0]))
    con.execute("insert into two(rowid, a, b) values (?, ?, ?)", (i, *d))


def leaf():
    """The same clause for zig_search and for FTS5."""
    kind = rnd.random()
    if kind < 0.5:
        w = words(1)[0] if rnd.random() < 0.7 else rnd.choice(VOCAB)
        return w, w
    d = rnd.choice(docs)[0].split()
    if kind < 0.65:
        p = rnd.choice(VOCAB)[:rnd.randint(1, 5)]
        return p + "*", p + " *"
    n = rnd.randint(2, 4)
    at = rnd.randrange(max(1, len(d) - n + 1))
    p = d[at:at + n]
    if rnd.random() < 0.2:
        p = words(2)
    if kind < 0.9:
        return f'"{" ".join(p)}"', f'"{" ".join(p)}"'
    p[-1] = p[-1][:rnd.randint(1, len(p[-1]))]
    return f'"{" ".join(p)}"*', f'"{" ".join(p)}" *'


def flat():
    parts = [leaf() for _ in range(rnd.randint(1, 5))]
    kind = rnd.random()
    if len(parts) == 1:
        return parts[0]
    if kind < 0.5:
        return " ".join(p[0] for p in parts), " OR ".join(p[1] for p in parts)
    if kind < 0.8:
        return " AND ".join(p[0] for p in parts), " AND ".join(p[1] for p in parts)
    return (" ".join(p[0] for p in parts[1:]) + " -" + parts[0][0],
            "(" + " OR ".join(p[1] for p in parts[1:]) + ") NOT " + parts[0][1])


def tree(depth):
    if depth == 0 or rnd.random() < 0.3:
        a, b = leaf()
        if rnd.random() < 0.4:
            f = rnd.choice("ab")
            return f"{f}:{a}", f"{f} : {b}"
        return a, b
    x, y = tree(depth - 1), tree(depth - 1)
    op = rnd.choice(["AND", "OR", "NOT"])
    return f"({x[0]}) {'AND NOT' if op == 'NOT' else op} ({y[0]})", f"({x[1]}) {op} ({y[1]})"


print("V", sqlite3.sqlite_version, sep="\t")
for d in docs:
    print("D", *d, sep="\t")
for _ in range(QUERIES):
    q, f = flat()
    rows = con.execute("select rowid, -bm25(one) from one where one match ? order by rowid", (f,)).fetchall()
    print("S", q, len(rows), " ".join(f"{r}:{s:.8e}" for r, s in rows), sep="\t")
    q, f = tree(3)
    rows = con.execute("select rowid from two where two match ? order by rowid", (f,)).fetchall()
    print("M", q, len(rows), " ".join(str(r[0]) for r in rows), sep="\t")
