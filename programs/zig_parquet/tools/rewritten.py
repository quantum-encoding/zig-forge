#!/usr/bin/env python3
"""Ask pyarrow and DuckDB what is in files that `zparquet rewrite` has written.

    rewritten.py ZPARQUET FILE...

Each file is written anew with several sets of options. The rows, by both readers, have to be
those of the file that it was made of, and with filters, which use bounds, page indexes and
Bloom filters, no row may be missing. Needs pyarrow, numpy and duckdb.
"""
import os, subprocess, sys, tempfile
from concurrent.futures import ProcessPoolExecutor
import duckdb
import pyarrow as pa
import pyarrow.parquet as pq

OPTIONS = [
    "--codec zstd --bloom 100",
    "--codec snappy --encoding plain --page-rows 7",
    "--codec lz4_raw --encoding delta_binary_packed --v2 --page-size 300",
    "--codec gzip --encoding delta_length_byte_array --page-rows 30 --bloom 10",
    "--codec uncompressed --encoding delta_byte_array --v2 --page-rows 5",
    "--codec zstd --level 9 --encoding byte_stream_split",
    "--codec snappy --encoding rle --v2",
]


def arrow(path):
    return pq.ParquetFile(path, page_checksum_verification=True, coerce_int96_timestamp_unit="us").read()


def duck(db, path):
    return [tuple(map(repr, r)) for r in db.execute("select * from read_parquet(?)", [path]).fetchall()]


def attempt(f, *a):
    try:
        return f(*a), None
    except Exception as e:
        return None, str(e).split("\n")[0][:160]


def filters(db, new, blind):
    """For each plain column, the number of rows equal to some of its values, and around them.

    The numbers to expect come from the table `original`, where no statistics of a file are used:
    in a file that does not say that it has NaN, DuckDB 2.0.1 counts them as <= the maximum.
    """
    n = 0
    columns = [r[:2] for r in db.execute("describe original").fetchall() if "(" not in r[1].replace("DECIMAL(", "") and "[" not in r[1]]
    for c, kind in columns:
        q = '"' + c.replace('"', '""') + '"'
        values = [r[0] for r in db.execute("select distinct %s from original where %s is not null order by 1 limit 200" % (q, q)).fetchall()]
        for v in values[:: max(1, len(values) // 5)]:
            for op in ("<=", ">") if c in blind else ("=", "<=", ">"):
                sql = "select count(*) from %%s where %s %s ?::%s" % (q, op, kind)
                a = db.execute(sql % "original", [v]).fetchone()[0]
                b = db.execute(sql % "read_parquet(?)", [new, v]).fetchone()[0]
                if a != b:
                    return n, "%s %s %r: %d rows, not %d" % (c, op, v, b, a)
                n += 1
    return n, None


def one(job):
    tool, path = job
    out = []
    checked = {"arrow": 0, "duckdb": 0, "filters": 0, "not by DuckDB": 0}
    if subprocess.run([tool, "check", path], capture_output=True, timeout=120).returncode:
        return path, checked, ["skipped: zparquet refuses it"]
    db = duckdb.connect(config={"threads": 1})
    want, why = attempt(arrow, path)
    # DuckDB 2.0.1 reads these as FLOAT and DOUBLE, and looks for them as such in Bloom filters,
    # also in those that pyarrow writes.
    other = lambda t: pa.types.is_float16(t) or pa.types.is_decimal(t) and t.precision > 38
    blind = [f.name for f in want.schema if other(f.type)] if want is not None else []
    rows, no = attempt(duck, db, path)
    if want is not None and rows is not None and want.num_rows != len(rows):
        # The two files empty_data_pages of parquet-testing: 3 rows by their description.
        out.append("pyarrow reads %d rows of the original and DuckDB %d; only DuckDB is asked" % (want.num_rows, len(rows)))
        want = None
    if rows is not None:
        db.execute("create temp table original as select * from read_parquet(?)", [path])
    with tempfile.TemporaryDirectory() as d:
        for i, o in enumerate(OPTIONS):
            new = os.path.join(d, "%d.parquet" % i)
            r = subprocess.run([tool, "rewrite", *o.split(), path, new], capture_output=True, timeout=120)
            if r.returncode:
                out.append("! %s: %s" % (o, r.stderr.decode().strip()))
                continue
            if want is not None:
                got, e = attempt(arrow, new)
                if e or not got.schema.equals(want.schema) or not all(same(a, b) for a, b in zip(got.columns, want.columns)):
                    out.append("! %s: pyarrow: %s" % (o, e or "other rows or types"))
                else:
                    checked["arrow"] += 1
            if rows is not None:
                got, e = attempt(duck, db, new)
                # DuckDB 2.0.1 does not have these for FIXED_LEN_BYTE_ARRAY and for decimals.
                if e and e.startswith(("BYTE_STREAM_SPLIT encoding is only supported for", "Delta Length Byte Array encoding is only supported for")):
                    checked["not by DuckDB"] += 1
                    continue
                if e or got != rows:
                    out.append("! %s: DuckDB: %s" % (o, e or "other rows"))
                    continue
                checked["duckdb"] += 1
                n, e = attempt(filters, db, new, blind if "--bloom" in o else [])
                if e or n[1]:
                    out.append("! %s: DuckDB, filter: %s" % (o, e or n[1]))
                else:
                    checked["filters"] += n[0]
    if want is None and why:
        out.append("pyarrow does not read the original: " + why)
    if rows is None:
        out.append("DuckDB does not read the original: " + no)
    return path, checked, out


def same(a, b):
    # NaN is not equal to itself, but its text is.
    return a.equals(b) or repr(a.to_pylist()) == repr(b.to_pylist())


def main():
    tool, files = os.path.abspath(sys.argv[1]), sys.argv[2:]
    total, bad = {}, 0
    with ProcessPoolExecutor() as pool:
        for path, checked, out in pool.map(one, [(tool, f) for f in files]):
            for k, v in checked.items():
                total[k] = total.get(k, 0) + v
            for line in out:
                bad += line.startswith("!")
                print("%s: %s" % (os.path.basename(path), line))
    print("%d files; the same rows: %s; %d faults" % (len(files), total, bad))
    sys.exit(bad != 0)


if __name__ == "__main__":
    main()
