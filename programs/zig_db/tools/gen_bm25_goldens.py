#!/usr/bin/env python3
"""BM25 goldens from SQLite FTS5 (an implementation zig_db did not write).

FTS5's bm25() with k1 = 1.2, b = 0.75, idf = ln((N - n + 0.5) / (n + 0.5)) floored at 1e-6,
returned negated. The unicode61 tokenizer splits ASCII on non-alphanumerics and folds case,
as zig_db's tokenizer does for ASCII. Prints Zig literals for src/text.zig's anchor test.
Run: python3 -I tools/gen_bm25_goldens.py
"""
import sqlite3

DOCS = [
    (1, "The quick brown fox jumps over the lazy dog"),
    (2, "A quick brown dog outpaces a quick red fox"),
    (3, "Lazy afternoons: the dog sleeps, the fox waits"),
    (4, "Databases store pages; a B+tree keeps keys in order"),
    (5, "Copy-on-write pages make crash recovery simple for the database"),
    (6, "The fox, the fox, the fox: three times the fox"),
    (7, "Write-ahead logs are one way; shadow paging is another way to commit pages"),
    (8, "Order matters: keys in a tree are kept in key order"),
]
QUERIES = ["fox", "quick dog", "pages database", "order keys tree", "the", "crash", "lazy fox dog", "zebra"]

con = sqlite3.connect(":memory:")
con.execute("CREATE VIRTUAL TABLE t USING fts5(body)")
con.executemany("INSERT INTO t(rowid, body) VALUES (?, ?)", DOCS)
print(f"// sqlite {sqlite3.sqlite_version}")
for q in QUERIES:
    terms = q.split()
    match = " OR ".join(terms)
    rows = con.execute("SELECT rowid, -bm25(t) FROM t WHERE t MATCH ? ORDER BY bm25(t), rowid", (match,)).fetchall()
    hits = ", ".join(f".{{ .id = {r}, .score = {s:.10e} }}" for r, s in rows)
    print(f'.{{ .query = "{q}", .hits = &.{{ {hits} }} }},')
