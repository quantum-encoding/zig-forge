#!/usr/bin/env python3
"""Compare the rows that zparquet writes with those that pyarrow reads.

    compare.py ZPARQUET FILE...

Prints a line for every file that differs, and how many are the same. Needs pyarrow, numpy.
"""
import base64, json, subprocess, sys
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import numpy as np
import pyarrow as pa
import pyarrow.parquet as pq

T = pa.types
PER = {"s": 1, "ms": 10**3, "us": 10**6, "ns": 10**9}
DIGITS = {"s": 0, "ms": 3, "us": 6, "ns": 9}


def date(days):
    y = str(np.datetime64(int(days), "D"))
    if y[0] == "-":
        return "-" + y[1:].rjust(10, "0")
    return "+" + y if len(y) > 10 else y


def clock(v, unit):
    if not 0 <= v < 86400 * PER[unit]:
        return v
    s, part = divmod(v, PER[unit])
    if unit == "s":
        return "%02d:%02d:%02d" % (s // 3600, s // 60 % 60, s % 60)
    return "%02d:%02d:%02d.%0*d" % (s // 3600, s // 60 % 60, s % 60, DIGITS[unit], part)


def number(x):
    x = float(x)
    return "NaN" if x != x else "Infinity" if x == float("inf") else "-Infinity" if x == -float("inf") else x


class Pairs(dict):
    """Objects in which a name can be there twice."""

    def __init__(self, pairs):
        n = Counter()
        for k, v in pairs:
            n[k] += 1
            self[k if n[k] == 1 else "%s #%d" % (k, n[k])] = v


def plain(t, a):
    """What an array should look like in JSON."""
    if isinstance(a, pa.ChunkedArray):
        return [x for c in a.chunks for x in plain(t, c)]
    if isinstance(t, pa.BaseExtensionType):
        if t.extension_name == "arrow.uuid":
            return [None if x is None else str(x) for x in a.to_pylist()]
        return plain(t.storage_type, a.storage)
    if T.is_dictionary(t):
        return plain(t.value_type, a.dictionary_decode())
    ok = a.is_valid().to_pylist()

    def each(f, b):
        return [f(x) if k else None for x, k in zip(b, ok)]

    if T.is_struct(t):
        parts = [plain(t.field(i).type, a.field(i)) for i in range(t.num_fields)]
        names = [t.field(i).name for i in range(t.num_fields)]
        return each(lambda i: Pairs((n, p[i]) for n, p in zip(names, parts)), range(len(a)))
    if T.is_map(t):
        k, v, o = plain(t.key_type, a.keys), plain(t.item_type, a.items), a.offsets.to_pylist()
        return each(lambda i: [{"key": k[j], "value": v[j]} for j in range(o[i], o[i + 1])], range(len(a)))
    if T.is_list(t) or T.is_large_list(t):
        v, o = plain(t.value_type, a.values), a.offsets.to_pylist()
        return each(lambda i: v[o[i]:o[i + 1]], range(len(a)))
    if T.is_fixed_size_list(t):
        v, n = plain(t.value_type, a.values), t.list_size
        return each(lambda i: v[(i + a.offset) * n:(i + a.offset + 1) * n], range(len(a)))
    if T.is_run_end_encoded(t):
        ends, v = a.run_ends.to_pylist(), plain(t.value_type, a.values)
        return [v[next(k for k, e in enumerate(ends) if e > i + a.offset)] for i in range(len(a))]
    if T.is_union(t):
        ids, kids = a.type_codes.to_pylist(), [plain(t.field(i).type, a.field(i)) for i in range(t.num_fields)]
        at = a.offsets.to_pylist() if t.mode == "dense" else range(len(a))
        return [kids[t.type_codes.index(k)][i] for k, i in zip(ids, at)]
    if T.is_list_view(t) or T.is_large_list_view(t):
        v, o, n = plain(t.value_type, a.values), a.offsets.to_pylist(), a.sizes.to_pylist()
        return each(lambda i: v[o[i]:o[i] + n[i]], range(len(a)))
    if T.is_interval(t):
        return each(lambda x: {"months": x.months, "days": x.days, "nanoseconds": x.nanoseconds}, a.to_pylist())
    if T.is_timestamp(t):
        z, day = "Z" if t.tz else "", 86400 * PER[t.unit]
        return each(lambda x: date(x // day) + "T" + clock(x % day, t.unit) + z, a.cast(pa.int64()).to_pylist())
    if T.is_date(t):
        if T.is_date32(t):
            return each(date, a.cast(pa.int32()).to_pylist())
        return each(lambda x: date(x // 86400000), a.cast(pa.int64()).to_pylist())
    if T.is_time(t):
        return each(lambda x: clock(x, t.unit), a.cast(pa.int32() if T.is_time32(t) else pa.int64()).to_pylist())
    if T.is_duration(t):
        return a.cast(pa.int64()).to_pylist()
    if T.is_decimal(t):
        return each(lambda x: format(x, "f"), a.to_pylist())
    if T.is_floating(t):
        return each(number, a.to_pylist())
    if T.is_boolean(t) or T.is_integer(t) or T.is_null(t):
        return a.to_pylist()
    if T.is_string(t) or T.is_large_string(t) or T.is_string_view(t):
        return each(lambda x: x.decode("utf-8", "replace"), a.cast(pa.large_binary()).to_pylist())
    return each(lambda x: base64.b64encode(x).decode(), a.to_pylist())


def same(t, want, got):
    """Exact, but numbers of fewer bits are compared as such."""
    if isinstance(t, pa.BaseExtensionType):
        return same(t.storage_type, want, got)
    if want is None or got is None:
        return want is got
    if T.is_struct(t):
        return list(want) == list(got) and all(same(t.field(i).type, a, b) for i, (a, b) in enumerate(zip(want.values(), got.values())))
    if T.is_map(t):
        return len(want) == len(got) and all(
            same(t.key_type, a["key"], b["key"]) and same(t.item_type, a["value"], b.get("value")) for a, b in zip(want, got))
    if T.is_list(t) or T.is_large_list(t) or T.is_fixed_size_list(t):
        return len(want) == len(got) and all(same(t.value_type, a, b) for a, b in zip(want, got))
    if T.is_floating(t) and not isinstance(want, str) and not isinstance(got, str):
        f = {16: np.float16, 32: np.float32, 64: np.float64}[t.bit_width]
        return f(want).tobytes() == f(got).tobytes()
    if T.is_timestamp(t):
        # INT96 is read as microseconds, because nanoseconds do not reach far enough.
        return want.rstrip("Z").rstrip("0") == got.rstrip("Z").rstrip("0") and (want[-1] == "Z") == (got[-1] == "Z")
    return want == got


def compare(tool, path):
    r = subprocess.run([tool, "cat", path], capture_output=True, timeout=300)
    err = r.stderr.decode().strip().replace(path + ": ", "").replace("zparquet: ", "")
    try:
        table = pq.ParquetFile(path, page_checksum_verification=True, coerce_int96_timestamp_unit="us").read()
    except Exception as e:
        why = str(e).split("\n")[0][:150]
        return path, r.returncode != 0, ("both refuse: %s | %s" % (err, why)) if r.returncode else "only pyarrow refuses: " + why
    if r.returncode:
        return path, False, "only zparquet refuses: " + err
    rows = r.stdout.decode().splitlines()
    if len(rows) != table.num_rows and table.num_columns:
        return path, False, "%d rows, pyarrow has %d" % (len(rows), table.num_rows)
    got = [json.loads(x) for x in rows]
    for field, column in zip(table.schema, table.columns):
        for i, w in enumerate(plain(field.type, column)):
            g = got[i][field.name]
            if not same(field.type, w, g):
                return path, False, "row %d, %s (%s): %.150r, pyarrow has %.150r" % (i, field.name, field.type, g, w)
    return path, True, None


def attempt(tool, path):
    try:
        return compare(tool, path)
    except Exception as e:
        return path, False, "the comparison failed: %r" % e


def main():
    tool, files = sys.argv[1], sys.argv[2:]
    good = 0
    with ProcessPoolExecutor() as pool:
        for path, ok, why in pool.map(attempt, [tool] * len(files), files):
            good += ok
            if why:
                print(("  " if ok else "! ") + path.split("/")[-1] + ": " + why)
    print("%d of %d files are the same" % (good, len(files)))
    sys.exit(good != len(files))


if __name__ == "__main__":
    main()
