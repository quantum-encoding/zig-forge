#!/usr/bin/env python3
"""Random modules (wasm-tools smith) and broken copies of them, judged and run by
this runtime and by wasmtime.

    compare.py COMPARE WASM_TOOLS SECONDS JOBS DIR

COMPARE is zig-out/bin/compare. Needs the Python package `wasmtime`. What differs
is kept in DIR, which must exist."""
import hashlib, multiprocessing, os, random, struct, subprocess, sys, time

FEATURES = ["simd", "relaxed_simd", "threads", "tail_call", "multi_memory", "memory64",
            "exceptions", "gc", "function_references", "wide_arithmetic"]
OFF = ["simd", "relaxed-simd", "threads", "tail-call", "memory64", "exceptions", "gc", "extended-const",
       "wide-arithmetic", "shared-everything-threads", "custom-page-sizes", "custom-descriptors",
       "acquire-release-atomics", "multibyte-array-access", "compact-imports", "branch-hinting"]
SMITH = [f"--{f}-enabled=false" for f in OFF] + [
    "--ensure-termination", "--export-everything=true", "--canonicalize-nans=true", "--allow-start-export=true",
    "--bulk-memory-enabled=true", "--reference-types-enabled=true", "--multi-value-enabled=true",
    "--saturating-float-to-int-enabled=true", "--sign-extension-ops-enabled=true",
    "--max-memories=1", "--max-memory32-bytes=33554432", "--memory-max-size-required=true",
    "--max-tables=4", "--max-table-elements=5000", "--table-max-size-required=true", "--min-funcs=1"]
TRAPS = {"MEMORY_OUT_OF_BOUNDS": "OutOfBoundsMemoryAccess", "TABLE_OUT_OF_BOUNDS": "OutOfBoundsTableAccess",
         "INDIRECT_CALL_TO_NULL": "UninitializedElement", "BAD_SIGNATURE": "IndirectCallTypeMismatch",
         "INTEGER_OVERFLOW": "IntegerOverflow", "INTEGER_DIVISION_BY_ZERO": "IntegerDivideByZero",
         "BAD_CONVERSION_TO_INTEGER": "InvalidConversionToInteger", "UNREACHABLE": "Unreachable"}
# Refused by a limit of ours, or ended by one of either side: nothing to compare.
OURS = {"TooMany", "FunctionTooComplex"}
ENDS = {"OutOfFuel", "CallStackExhaustion", "StackOverflow"}
INTS = [0, 1, 2, 3, 4, 7, 8, 31, 32, 63, 64, 100, 255, 65535, 65536, 2**31 - 1, 2**31, 2**32 - 1, 2**32, 2**63 - 1, 2**63, 2**64 - 1]
FLOATS = [0.0, -0.0, 0.5, -0.5, 1.0, 1.5, 2.5, -2.5, 1e10, -1e30, 2147483647.0, 2147483648.0, -2147483649.0,
          9223372036854775808.0, 4294967296.0, float("inf"), float("-inf"), float("nan"), 5e-324, 1.4e-45]


def argument(rng, kind):
    """(bits, what wasmtime takes)"""
    if kind in ("i32", "i64"):
        w = int(kind[1:])
        v = (rng.choice(INTS) if rng.random() < .7 else rng.getrandbits(w)) % 2**w
        return v, v - 2**w if v >= 2**(w - 1) else v
    if kind in ("f32", "f64"):
        c, i = ("<f", "<I") if kind == "f32" else ("<d", "<Q")
        try:
            b = struct.pack(c, rng.choice(FLOATS))
        except OverflowError:
            b = struct.pack(c, 1.0)
        return struct.unpack(i, b)[0], struct.unpack(c, b)[0]
    return 0, None


def shown(kind, v):
    if kind in ("i32", "i64"):
        return str(v % 2**int(kind[1:]))
    if kind in ("f32", "f64"):
        if v != v:
            return "nan"
        return str(struct.unpack("<I", struct.pack("<f", v))[0] if kind == "f32" else struct.unpack("<Q", struct.pack("<d", v))[0])
    return "null" if v is None or getattr(v, "value", v) is None else "ref"


class Theirs:
    def __init__(self):
        import wasmtime
        self.w = w = wasmtime
        c = w.Config()
        for f in FEATURES:
            try:
                setattr(c, "wasm_" + f, False)
            except Exception:
                pass
        c.consume_fuel = True
        c.cranelift_opt_level = "none"
        self.engine = w.Engine(c)

    def valid(self, data):
        try:
            self.w.Module.validate(self.engine, data)
            return None
        except self.w.WasmtimeError as e:
            return str(e)

    def trap(self, e):
        code = getattr(e, "trap_code", None)
        return TRAPS.get(code.name if code else "", "OutOfFuel" if "fuel" in str(e) else "StackOverflow" if "stack" in str(e) else str(e)[:200])

    def run(self, data, calls):
        w = self.w
        store = w.Store(self.engine)
        store.set_fuel(20_000_000)
        store.set_limits(memory_size=1024 << 16)  # as compare.zig sets it
        module = w.Module(self.engine, data)
        out = []
        imports = []
        for i in module.imports:
            t = i.type
            if isinstance(t, w.FuncType):
                zeros = [{"i": 0, "f": 0.0}.get(str(r)[0]) if str(r)[1:] in ("32", "64") else None for r in t.results]
                if len(zeros) > 1:
                    return None
                imports.append(w.Func(store, t, lambda *a, z=zeros: z[0] if z else None))
            elif isinstance(t, w.GlobalType):
                k = str(t.content)
                imports.append(w.Global(store, t, w.Val.i32(0) if k == "i32" else w.Val.i64(0) if k == "i64" else w.Val.f32(0.) if k == "f32" else w.Val.f64(0.) if k == "f64" else None))
            else:
                return None
        try:
            inst = w.Instance(store, module, imports)
        except (w.Trap, w.WasmtimeError) as e:
            return ["start " + self.trap(e)]
        ex = inst.exports(store)
        for name, args in calls:
            f = ex[name]
            store.set_fuel(20_000_000)
            try:
                r = f(store, *[a[1] for a in args])
            except (w.Trap, w.WasmtimeError) as e:
                out.append("trap " + self.trap(e))
                continue
            kinds = [str(k) for k in f.type(store).results]
            r = [] if not kinds else [r] if len(kinds) == 1 else r
            out.append(" ".join(["ok"] + [shown(k, v) for k, v in zip(kinds, r)]))
        mems = [e for e in module.exports if isinstance(e.type, w.MemoryType)]
        for e in mems[:1]:
            m = ex[e.name]
            out.append(f"memory {m.size(store)} {hashlib.sha256(m.read(store, 0, m.data_len(store))).hexdigest()}")
        for e in module.exports:
            if isinstance(e.type, w.GlobalType):
                out.append("global " + shown(str(e.type.content), ex[e.name].value(store)))
        return out


def broken(rng, data):
    b = bytearray(data)
    for _ in range(rng.choice([1, 1, 1, 2, 4])):
        i = rng.randrange(8, len(b))
        k = rng.random()
        if k < .5:
            b[i] = rng.choice([rng.randrange(256), b[i] ^ (1 << rng.randrange(8)), rng.choice(b"\x00\x01\x0b\x40\x7f\x7e\x7d\x7c\x70\x6f\x80\xff\x41\x20\x1a\x0c\x0f\x05")])
        elif k < .7:
            del b[i]
        elif k < .9:
            b.insert(i, rng.randrange(256))
        else:
            j = rng.randrange(8, len(b))
            n = rng.randrange(1, 20)
            b[i:i + n] = b[j:j + n]
        if len(b) < 9:
            break
    return bytes(b)


def work(job, compare, tools, seconds, folder, seed):
    rng = random.Random(seed * 1000 + job)
    theirs = Theirs()
    judge = subprocess.Popen([compare, "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    n = dict(modules=0, broken=0, accepted=0, runs=0, calls=0, ended=0, differ=0)

    def keep(data, why, calls=()):
        n["differ"] += 1
        p = f"{folder}/{seed}-{job}-{n['modules']}-{n['broken']}"
        open(p + ".wasm", "wb").write(data)
        open(p + ".txt", "w").write(why + "\n--\n" + "\n".join(" ".join([c] + [f"{a[0]}" for a in args]) for c, args in calls) + "\n")

    def ours(data):
        judge.stdin.write(struct.pack("<I", len(data)) + data)
        judge.stdin.flush()
        line = judge.stdout.readline().decode().strip()
        if not line:
            keep(data, "CRASH in parse\n" + judge.stderr.read().decode()[:4000])
            raise SystemExit(1)
        return line

    def check(data):
        mine, other = ours(data), theirs.valid(data)
        if mine in OURS:
            return False
        if (mine == "valid") != (other is None):
            keep(data, f"ours: {mine}\nwasmtime: {other}")
            return False
        return mine == "valid"

    def run(data):
        w = theirs.w
        module = w.Module(theirs.engine, data)
        names = [(i.module, i.name) for i in module.imports]
        if len(set(names)) != len(names):
            return  # the resolver knows a function by its names only
        calls = []
        for e in module.exports:
            if isinstance(e.type, w.FuncType):
                if " " in e.name or "\n" in e.name or not e.name:
                    continue
                for _ in range(2):
                    calls.append((e.name, [argument(rng, str(p)) for p in e.type.params]))
        calls = calls[:40]
        path = f"{folder}/run-{seed}-{job}"
        open(path, "wb").write(data)
        try:
            other = theirs.run(data, calls)
        except Exception as e:
            other = None
        text = "\n".join(" ".join([c] + [str(a[0]) for a in args]) for c, args in calls)
        try:
            p = subprocess.run([compare, path], input=text.encode(), capture_output=True, timeout=60)
        except subprocess.TimeoutExpired:
            return keep(data, "SLOW: 60 s", calls)
        if p.returncode:
            return keep(data, "CRASH\n" + p.stderr.decode()[:4000], calls)
        n["runs"] += 1
        mine = p.stdout.decode().splitlines()
        if other is None or (mine and mine[0] in ("init MemoryLimit", "init TableLimit")):
            return
        if mine and mine[0].startswith("init "):
            mine[0] = "start " + mine[0][5:]
        for a, b in zip(mine, other):
            if a.split()[-1] in ENDS or b.split()[-1] in ENDS:
                n["ended"] += 1
                return
            n["calls"] += 1
            if a != b:
                return keep(data, f"ours: {a}\nwasmtime: {b}\nline {n['calls']}", calls)
        if len(mine) != len(other):
            keep(data, f"ours: {len(mine)} lines\nwasmtime: {len(other)}", calls)

    end = time.time() + seconds
    while time.time() < end:
        source = rng.randbytes(rng.choice([200, 1000, 4000, 20000]))
        p = subprocess.run([tools, "smith", *SMITH, f"--max-imports={rng.choice([0, 0, 3])}"], input=source, capture_output=True)
        if p.returncode:
            continue
        n["modules"] += 1
        data = p.stdout
        if check(data):
            run(data)
        for _ in range(60):
            b = broken(rng, data)
            n["broken"] += 1
            if check(b):
                n["accepted"] += 1
                if rng.random() < .1:
                    run(b)
    return n


if __name__ == "__main__":
    compare, tools, seconds, jobs, folder = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
    seed = int(os.environ.get("SEED", time.time()))
    print("seed", seed, flush=True)
    with multiprocessing.Pool(jobs) as pool:
        parts = [pool.apply_async(work, (j, compare, tools, seconds, folder, seed)) for j in range(jobs)]
        total = {}
        for part in parts:
            try:
                for k, v in part.get(seconds + 300).items():
                    total[k] = total.get(k, 0) + v
            except BaseException as e:
                print("job ended:", repr(e)[:300])
    print(total)
    sys.exit(1 if total.get("differ") else 0)
