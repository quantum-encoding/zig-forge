#!/usr/bin/env python3
"""Compare the rows that zparquet reads from Arrow streams and files with those of others.

    compare_arrow.py ZPARQUET FILE...

What a FILE with a .json.gz of the same name beside it has in it comes from there: the
integration format of Arrow, as arrow-testing has it. The rows of all files are compared with
pyarrow, too, where it can turn them into Python's values.
"""
import base64, gzip, json, os, subprocess, sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import decimal
from decimal import Decimal
import pyarrow as pa
from compare import PER, Pairs, clock, date, number, plain, same

decimal.getcontext().prec = 100
UNIT = {"SECOND": "s", "MILLISECOND": "ms", "MICROSECOND": "us", "NANOSECOND": "ns"}


class Golden:
    """Rows from the integration format."""

    def __init__(self, j):
        self.j = j
        self.dictionaries = {d["id"]: d["data"] for d in j.get("dictionaries", [])}

    def rows(self):
        out = []
        for b in self.j["batches"]:
            columns = [self.column(f, c) for f, c in zip(self.j["schema"]["fields"], b["columns"])]
            out += [[(f["name"], c[i]) for f, c in zip(self.j["schema"]["fields"], columns)] for i in range(b["count"])]
        return out

    def column(self, f, c, values=False):
        n, ok = c["count"], c.get("VALIDITY")
        if f.get("dictionary") and not values:
            d = self.dictionaries[f["dictionary"]["id"]]
            all = self.column(f, d["columns"][0], True)
            return [all[int(x)] if k else None for x, k in zip(c["DATA"], ok)]
        t, name = f["type"], f["type"]["name"]
        kids = [self.column(x, y) for x, y in zip(f["children"], c.get("children", []))]
        if name == "null":
            return [None] * n
        if name == "union":
            ids = t["typeIds"]
            return [kids[ids.index(k)][c["OFFSET"][i] if t["mode"] == "DENSE" else i] for i, k in enumerate(c["TYPE_ID"])]
        if name == "runendencoded":
            return [next(v for e, v in zip(kids[0], kids[1]) if e > i) for i in range(n)]
        if name == "struct":
            v = [Pairs((x["name"], k[i]) for x, k in zip(f["children"], kids)) for i in range(n)]
        elif name in ("list", "largelist"):
            o = [int(x) for x in c["OFFSET"]]
            v = [kids[0][o[i]:o[i + 1]] for i in range(n)]
        elif name in ("listview", "largelistview"):
            v = [kids[0][int(o):int(o) + int(s)] for o, s in zip(c["OFFSET"], c["SIZE"])]
        elif name == "fixedsizelist":
            s = t["listSize"]
            v = [kids[0][i * s:i * s + s] for i in range(n)]
        elif name == "map":
            o = c["OFFSET"]
            v = [[{"key": list(p.values())[0], "value": list(p.values())[1]} for p in kids[0][o[i]:o[i + 1]]] for i in range(n)]
        elif name in ("utf8view", "binaryview"):
            v = [self.view(x, c["VARIADIC_DATA_BUFFERS"], name) for x in c["VIEWS"]]
        else:
            uuid = {m["key"]: m["value"] for m in f.get("metadata") or []}.get("ARROW:extension:name") == "arrow.uuid"
            v = [self.one(t, name, x, uuid) if k else None for x, k in zip(c["DATA"], ok)]
        return [x if k else None for x, k in zip(v, ok)]

    def view(self, x, buffers, name):
        if "INLINED" in x:
            return x["INLINED"] if name == "utf8view" else base64.b64encode(bytes.fromhex(x["INLINED"])).decode()
        b = bytes.fromhex(buffers[x["BUFFER_INDEX"]])[x["OFFSET"]:x["OFFSET"] + x["SIZE"]]
        return b.decode() if name == "utf8view" else base64.b64encode(b).decode()

    def one(self, t, name, x, uuid):
        if name == "int":
            return int(x)
        if name == "floatingpoint":
            return number(x)
        if name == "bool":
            return bool(x)
        if name in ("binary", "largebinary", "fixedsizebinary"):
            b = bytes.fromhex(x)
            if uuid:
                h = b.hex()
                return "-".join((h[:8], h[8:12], h[12:16], h[16:20], h[20:]))
            return base64.b64encode(b).decode()
        if name in ("utf8", "largeutf8"):
            return x
        if name == "decimal":
            return Decimal(int(x)).scaleb(-t["scale"])
        if name == "date":
            return date(int(x) if t["unit"] == "DAY" else int(x) // 86400000)
        if name == "time":
            return clock(int(x), UNIT[t["unit"]])
        if name == "timestamp":
            u, x = UNIT[t["unit"]], int(x)
            day = 86400 * PER[u]
            return date(x // day) + "T" + clock(x % day, u) + ("Z" if t.get("timezone") else "")
        if name == "duration":
            return int(x)
        if name in ("interval", "interval_mdn"):
            return {"months": x} if t["unit"] == "YEAR_MONTH" else x
        raise ValueError(name)


class Out(list):
    """What is known already is printed, should the process end."""

    def append(self, x):
        print(json.dumps(x), flush=True)


def equal(a, b):
    if isinstance(a, Decimal):
        return isinstance(b, str) and Decimal(b) == a
    if isinstance(a, dict):
        return isinstance(b, dict) and list(a) == list(b) and all(equal(a[k], b[k]) for k in a)
    if isinstance(a, list):
        return isinstance(b, list) and len(a) == len(b) and all(map(equal, a, b))
    if isinstance(a, float) and isinstance(b, float):
        # The integration format has three digits after the point.
        return abs(a - b) <= max(0.0006, abs(a) * 1e-6)
    if isinstance(a, float) or isinstance(b, float):
        return a == b
    return type(a) == type(b) and a == b


def compare(tool, path):
    r = subprocess.run([tool, "cat", path], capture_output=True, timeout=300)
    err = r.stderr.decode().strip().replace(path + ": ", "").replace("zparquet: ", "")
    got = [json.loads(x, object_pairs_hook=Pairs) for x in r.stdout.decode().splitlines()]
    out = Out()
    golden = path.rsplit(".", 1)[0] + ".json.gz"
    if os.path.exists(golden):
        want = [Pairs(x) for x in Golden(json.load(gzip.open(golden))).rows()]
        bad = next((i for i, (a, b) in enumerate(zip(want, got)) if not equal(a, b)), None)
        if err or len(want) != len(got) or bad is not None:
            why = err or ("row %d: %s" % (bad, "; ".join("%s: %.80r, not %.80r" % (k, got[bad].get(k), x) for k, x in want[bad].items() if not equal(x, got[bad].get(k)))) if bad is not None else "%d rows, not %d" % (len(got), len(want)))
            out.append((False, "JSON: " + why))
        else:
            out.append((True, None))
    try:
        data = open(path, "rb").read()
        reader = pa.ipc.open_file(data) if data[:6] == b"ARROW1" else pa.ipc.open_stream(data)
        batches = [reader.get_batch(i) for i in range(reader.num_record_batches)] if data[:6] == b"ARROW1" else list(reader)
        for b in batches:
            b.validate()
    except Exception as e:
        why = str(e).split("\n")[0][:150]
        out.append((r.returncode != 0, "both refuse: %s | %s" % (err, why) if r.returncode else "only pyarrow refuses: " + why))
        return
    if err:
        return out.append((False, "only zparquet refuses: " + err))
    at = 0
    try:
        for b in batches:
            for k, (f, c) in enumerate(zip(b.schema, b.columns)):
                want = plain(f.type, c)
                for i, x in enumerate(want):
                    y = list(got[at + i].values())[k]
                    if not (same(f.type, x, y) or equal(x, y)):
                        return out.append((False, "pyarrow: row %d, %s (%s): %.150r, not %.150r" % (at + i, f.name, f.type, y, x)))
            at += b.num_rows
    except (NotImplementedError, pa.ArrowNotImplementedError, KeyError, AttributeError) as e:
        return out.append((None, "pyarrow has no Python values: %.100s" % str(e).split("\n")[0]))
    if at != len(got):
        return out.append((False, "%d rows, pyarrow has %d" % (len(got), at)))
    out.append((True, None))


def attempt(tool, path):
    """In a process of its own, because pyarrow 27.0.0 does not survive some of the files."""
    r = subprocess.run([sys.executable, __file__, "--one", tool, path], capture_output=True, text=True)
    out = [json.loads(l) for l in r.stdout.splitlines()]
    if r.returncode < 0:
        out.append((None, "pyarrow ends with signal %d" % -r.returncode))
    elif r.returncode:
        out.append((False, "the comparison failed: " + r.stderr.strip().split("\n")[-1]))
    return path, out


def main():
    if sys.argv[1] == "--one":
        return compare(*sys.argv[2:])
    tool, files = os.path.abspath(sys.argv[1]), sys.argv[2:]
    n = Counter()
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for path, out in pool.map(attempt, [tool] * len(files), files):
            for ok, why in out:
                n[ok] += 1
                if why:
                    print("%s %s: %s" % ({True: " ", False: "!", None: "?"}[ok], "/".join(path.split("/")[-2:]), why))
    print("%d files: %d comparisons agree, %d do not, %d could not be made" % (len(files), n[True], n[False], n[None]))
    sys.exit(n[False] != 0)


if __name__ == "__main__":
    main()
