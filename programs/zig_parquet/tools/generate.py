#!/usr/bin/env python3
"""Write Parquet files with pyarrow (and DuckDB, if it is there) for compare.py.

    generate.py DIRECTORY [SEED [ROWS]]

ROWS is the most that any of them has.
"""
import decimal, os, random, sys
import numpy as np
import pyarrow as pa
import pyarrow.parquet as pq

out = sys.argv[1]
R = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
most = int(sys.argv[3]) if len(sys.argv) > 3 else 5000
os.makedirs(out, exist_ok=True)
D = decimal.Decimal
wide = decimal.Context(prec=100)
count = 0


def nulls(v, share):
    return [None if R.random() < share else x for x in v]


def integers(bits, signed, n):
    lo, hi = (-(1 << bits - 1), (1 << bits - 1) - 1) if signed else (0, (1 << bits) - 1)
    kind = R.randrange(4)
    if kind == 0:
        return [R.randint(lo, hi) for _ in range(n)]
    if kind == 1:
        return [R.choice([lo, hi, 0, 1]) for _ in range(n)]
    if kind == 2:
        return [min(hi, i // 3) for i in range(n)]
    return [R.randint(0, 15) for _ in range(n)]


def text(n):
    kind = R.randrange(3)
    if kind == 0:
        return ["".join(R.choice("abc\u00e9\u20ac\U0001f600\"\\\n") for _ in range(R.randrange(30))) for _ in range(n)]
    if kind == 1:
        return [R.choice(["", "red", "green", "a longer word that repeats"]) for _ in range(n)]
    return ["https://example.org/path/%08d" % (i * 7) for i in range(n)]


def floats(n):
    odd = [float("nan"), float("inf"), -float("inf"), -0.0, 0.0, 1.5]
    if R.random() < 0.5:
        return [R.choice(odd) if R.random() < 0.1 else round(R.gauss(0, 1e3), 2) for _ in range(n)]
    return [R.choice(odd) if R.random() < 0.1 else R.gauss(0, 1e3) for _ in range(n)]


def flat(n, share):
    c = {}
    for bits in (8, 16, 32, 64):
        c["i%d" % bits] = pa.array(nulls(integers(bits, True, n), share), getattr(pa, "int%d" % bits)())
        c["u%d" % bits] = pa.array(nulls(integers(bits, False, n), share), getattr(pa, "uint%d" % bits)())
    c["b"] = pa.array(nulls([R.random() < 0.3 for _ in range(n)], share), pa.bool_())
    c["f16"] = pa.array([None if x is None else np.float16(x) for x in nulls(floats(n), share)], pa.float16())
    c["f32"] = pa.array(nulls(floats(n), share), pa.float32())
    c["f64"] = pa.array(nulls(floats(n), share), pa.float64())
    for name, digits, scale, t in (("dec5", 5, 2, pa.decimal128(5, 2)), ("dec18", 18, 9, pa.decimal128(18, 9)),
                                   ("dec38", 38, 38, pa.decimal128(38, 38)), ("dec76", 76, 0, pa.decimal256(76, 0))):
        v = [D(R.randint(-10**digits + 1, 10**digits - 1)).scaleb(-scale, wide) for _ in range(n)]
        c[name] = pa.array(nulls(v, share), t)
    c["date"] = pa.array(nulls([R.randint(-800000, 3000000) for _ in range(n)], share), pa.date32())
    c["t_ms"] = pa.array(nulls([R.randrange(86400000) for _ in range(n)], share), pa.time32("ms"))
    c["t_us"] = pa.array(nulls([R.randrange(86400000000) for _ in range(n)], share), pa.time64("us"))
    c["t_ns"] = pa.array(nulls([R.randrange(86400000000000) for _ in range(n)], share), pa.time64("ns"))
    for u in ("ms", "us", "ns"):
        c["ts_" + u] = pa.array(nulls([R.randint(-10**14, 10**14) for _ in range(n)], share), pa.timestamp(u))
        c["tz_" + u] = pa.array(nulls([R.randint(-10**14, 10**14) for _ in range(n)], share), pa.timestamp(u, "UTC"))
    c["s"] = pa.array(nulls(text(n), share), pa.string())
    c["bin"] = pa.array(nulls([R.randbytes(R.randrange(20)) for _ in range(n)], share), pa.binary())
    c["flba"] = pa.array(nulls([R.randbytes(5) for _ in range(n)], share), pa.binary(5))
    c["nothing"] = pa.nulls(n)
    return c


def nested(n):
    def I(): return R.choice([None, R.randint(-5, 5), R.randint(-10**9, 10**9)])
    def S(): return R.choice([None, "", "x", "some text"])
    def L(f): return None if R.random() < 0.15 else [f() for _ in range(R.randrange(4))]
    def St(): return None if R.random() < 0.15 else {"a": I(), "b": S(), "l": L(I)}
    def M(f): return None if R.random() < 0.15 else [(str(k), f()) for k in range(R.randrange(4))]
    one = pa.struct([("a", pa.int32()), ("b", pa.string()), ("l", pa.list_(pa.int64()))])
    t = pa.table({
        "list": pa.array([L(I) for _ in range(n)], pa.list_(pa.int64())),
        "list2": pa.array([L(lambda: L(S)) for _ in range(n)], pa.list_(pa.list_(pa.string()))),
        "list3": pa.array([L(lambda: L(lambda: L(I))) for _ in range(n)], pa.list_(pa.list_(pa.list_(pa.int32())))),
        "struct": pa.array([St() for _ in range(n)], one),
        "structs": pa.array([L(St) for _ in range(n)], pa.list_(one)),
        "map": pa.array([M(I) for _ in range(n)], pa.map_(pa.string(), pa.int64())),
        "maps": pa.array([M(lambda: L(St)) for _ in range(n)], pa.map_(pa.string(), pa.list_(one))),
        "deep": pa.array([None if R.random() < 0.2 else {"x": St(), "y": M(St)} for _ in range(n)],
                         pa.struct([("x", one), ("y", pa.map_(pa.string(), one))])),
        "fixed": pa.array([None if R.random() < 0.2 else [I(), I(), I()] for _ in range(n)], pa.list_(pa.int64(), 3)),
    })
    must = pa.field("must", pa.struct([pa.field("l", pa.list_(pa.field("e", pa.int32(), False)), False)]), False)
    v = pa.array([{"l": [R.randrange(9) for _ in range(R.randrange(4))]} for _ in range(n)], must.type)
    return t.append_column(must, v)


def write(name, table, **options):
    global count
    path = os.path.join(out, name + ".parquet")
    try:
        pq.write_table(table, path, **options)
        count += 1
    except Exception as e:
        if os.path.exists(path):
            os.remove(path)
        print("not written:", name, str(e).split("\n")[0], file=sys.stderr)


ENCODINGS = {
    "DELTA_BINARY_PACKED": ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "date", "t_ms", "ts_us"],
    "DELTA_LENGTH_BYTE_ARRAY": ["s", "bin"],
    "DELTA_BYTE_ARRAY": ["s", "bin", "flba", "dec38"],
    "BYTE_STREAM_SPLIT": ["f16", "f32", "f64", "i32", "i64", "u32", "flba", "dec38", "dec76"],
    "RLE": ["b"],
    "ALP": ["f32", "f64"],
}
CODECS = ["none", "snappy", "gzip", "zstd", "lz4"]

for v in ("1.0", "2.0"):
    for codec in CODECS:
        for share in (0, 0.2):
            t = pa.table(flat(min(most, R.choice([1, 100, 3000])), share))
            o = dict(compression=codec, data_page_version=v, data_page_size=R.choice([100, 4000, 1 << 20]),
                     write_page_checksum=R.random() < 0.5)
            tag = "v%s-%s-%d" % (v[0], codec, share * 100)
            write("dictionary-" + tag, t, **o)
            write("plain-" + tag, t, use_dictionary=False, **o)
            write("nested-" + tag, nested(min(most, R.choice([1, 50, 1500]))), use_dictionary=R.random() < 0.5,
                  row_group_size=R.choice([20, 700, 10000]), **o)
    for share in (0, 0.3, 1):
        for encoding, names in ENCODINGS.items():
            c = flat(min(most, R.choice([1, 33, 129, 5000])), share)
            write("%s-v%s-%d" % (encoding, v[0], share * 100), pa.table({k: c[k] for k in names}), use_dictionary=False,
                  column_encoding={k: encoding for k in names}, data_page_version=v, compression=R.choice(CODECS),
                  data_page_size=R.choice([500, 1 << 20]), version="2.6")
write("empty", pa.table(flat(0, 0)))
write("no-columns", pa.table({}))
required = pa.table(flat(min(most, 2000), 0))
schema = pa.schema([f.with_nullable(pa.types.is_null(f.type)) for f in required.schema])
write("required", pa.Table.from_arrays(required.columns, schema=schema))
if most > 1000:
    long = [R.randbytes(400000) for _ in range(3)] + [b"y" * 700000] * 5
    write("long-strings", pa.table({"b": long, "d": long}), column_encoding={"b": "DELTA_BYTE_ARRAY", "d": "PLAIN"}, use_dictionary=False)

# With all that lets a reader leave something out: statistics, page indexes, Bloom filters.
for k, names in enumerate((["i8", "u8", "i32", "u32", "date", "dec5"], ["i64", "u64", "dec18", "ts_us", "t_ns"], ["f16", "f32", "f64"], ["s", "bin", "flba", "dec38", "dec76"], ["b", "nothing", "i16"])):
    c = flat(min(most, 3000), 0.2)
    blooms = {n: {"ndv": 20, "fpp": 0.05} for n in names if n not in ("b", "nothing")}
    write("indexed-%d" % k, pa.table({n: c[n] for n in names}), write_page_index=True, max_rows_per_page=max(1, most // 7), write_batch_size=1,
          bloom_filter_options=blooms, data_page_version=R.choice(("1.0", "2.0")), row_group_size=max(1, most * 2 // 3), use_dictionary=k % 2 == 0)
write("indexed-nested", nested(min(most, 3000)), write_page_index=True, max_rows_per_page=max(1, most // 7), write_batch_size=1)

try:
    import duckdb
except ImportError:
    duckdb = None
if duckdb:
    db = duckdb.connect()
    db.execute("""create table t as select i::int as i, i::hugeint * 1000000007 as h,
        case when i %% 7 = 0 then null else 'text ' || (i %% 50) end as s, (i / 7)::double as d, (i / 3)::float as f,
        (i / 100)::decimal(12, 3) as dec, i %% 3 = 0 as b, [i, null, i + 1] as l, {'a': i, 'b': [i::varchar]} as st,
        map([i, i + 1], ['x', null]) as m, date '1992-01-01' + (i %% 9000)::int as dt,
        timestamp '1992-01-01' + interval (i) second as ts, md5(i::varchar)::blob as bl, uuid() as u,
        time '00:00:00' + interval (i) second as tm, (i %% 256)::utinyint as ut from range(0, %d) r(i)""" % most)
    for v in ("V1", "V2"):
        for codec in ("uncompressed", "snappy", "gzip", "zstd", "lz4_raw"):
            db.execute("copy t to '%s/duckdb-%s-%s.parquet' (format parquet, codec '%s', parquet_version '%s', row_group_size 2048)"
                       % (out, v, codec, codec, v))
            count += 1
print(count, "files")
