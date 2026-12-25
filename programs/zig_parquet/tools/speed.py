#!/usr/bin/env python3
"""How long reading a file takes: zig_parquet, pyarrow and DuckDB, on one thread each.

    speed.py BENCH DIR [ROWS]

Writes the files to DIR if they are not there. All readers take the best of several rounds.
zig_parquet and pyarrow decode every column from memory, without checksums. pyarrow builds
Arrow arrays of a whole column, zig_parquet gives batches that are gone with the next one.
DuckDB reads from the page cache and has to give a sum or a count for each column.
"""
import io, os, re, subprocess, sys, time
import duckdb, numpy as np, pyarrow as pa, pyarrow.parquet as pq

bench, where = sys.argv[1:3]
rows = int(sys.argv[3]) if len(sys.argv) > 3 else 4_000_000
rounds = 5
os.makedirs(where, exist_ok=True)
r = np.random.default_rng(1)


def table():
    n = rows
    words = np.array(["%s-%d" % (w, i) for i in range(250) for w in ("ash", "birch", "cedar", "oak")])
    return {
        "int64 plain": ({"a": r.integers(-2**62, 2**62, n)}, dict(use_dictionary=False)),
        "int64 dictionary": ({"a": r.integers(0, 1000, n)}, {}),
        "int64 dictionary, 10% null": ({"a": pa.array(r.integers(0, 1000, n), mask=r.random(n) < 0.1)}, {}),
        "int64 delta": ({"a": np.cumsum(r.integers(0, 100, n))}, dict(use_dictionary=False, column_encoding="DELTA_BINARY_PACKED")),
        "double split": ({"a": np.round(r.normal(size=n), 4)}, dict(use_dictionary=False, column_encoding="BYTE_STREAM_SPLIT")),
        "strings dictionary": ({"a": pa.array(words[r.integers(0, 1000, n)])}, {}),
        "strings plain": ({"a": pa.array(words[r.integers(0, 1000, n)])}, dict(use_dictionary=False)),
        "lists of int32": ({"a": pa.ListArray.from_arrays(pa.array(np.arange(0, n + 1, 4), pa.int32()), pa.array(r.integers(0, 1000, n), pa.int32()))}, {}),
        "mixed, snappy": (mixed(n, words), dict(compression="snappy")),
        "mixed, zstd": (mixed(n, words), dict(compression="zstd")),
        "mixed, gzip": (mixed(n, words), dict(compression="gzip")),
        "mixed, lz4": (mixed(n, words), dict(compression="lz4")),
    }


def mixed(n, words):
    q = np.random.default_rng(2)
    k = n // 4
    return {"id": np.arange(k), "price": np.round(q.gamma(2, 50, k), 2), "kind": pa.array(words[q.integers(0, 1000, k)]), "at": pa.array(np.cumsum(q.integers(0, 10**6, k)), pa.timestamp("us")), "ok": q.random(k) < 0.7}


names = {}
missing = None
for name in ("int64 plain", "int64 dictionary", "int64 dictionary, 10% null", "int64 delta", "double split", "strings dictionary", "strings plain", "lists of int32", "mixed, snappy", "mixed, zstd", "mixed, gzip", "mixed, lz4"):
    names[name] = os.path.join(where, re.sub(r"\W+", "_", name) + "_%d.parquet" % rows)
    if not os.path.exists(names[name]):
        missing = missing or table()
        columns, options = missing[name]
        pq.write_table(pa.table(columns), names[name] + ".part", **{"compression": "none", **options})
        os.rename(names[name] + ".part", names[name])


def best(f):
    t = []
    for _ in range(rounds):
        a = time.perf_counter()
        f()
        t.append(time.perf_counter() - a)
    return min(t)


pa.set_cpu_count(1)
db = duckdb.connect(config={"threads": 1})
print("| File | MB | zig_parquet | pyarrow %s | DuckDB %s |\n|---|---|---|---|---|" % (pa.__version__, duckdb.__version__))
for name, path in names.items():
    data = open(path, "rb").read()
    ours = float(re.match(r"([\d.]+) s", subprocess.run([bench, path, str(rounds)], capture_output=True, text=True, check=True).stderr)[1])
    arrow = best(lambda: pq.ParquetFile(io.BytesIO(data)).read(use_threads=False))
    schema = pq.read_schema(path)
    each = ", ".join({"string": "sum(strlen(%s))", "bool": "count_if(%s)", "timestamp[us]": "max(%s)"}.get(str(f.type), "sum(len(%s))" if "list" in str(f.type) else "sum(%s)") % ('"%s"' % f.name) for f in schema)
    duck = best(lambda: db.execute("select %s from '%s'" % (each, path)).fetchall())
    print("| %s | %.1f | %.1f ms | %.1f ms | %.1f ms |" % (name, len(data) / 1e6, ours * 1e3, arrow * 1e3, duck * 1e3), flush=True)
