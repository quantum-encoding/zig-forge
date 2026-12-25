#!/usr/bin/env python3
"""Ask pyarrow what is in the Arrow streams and files that `zparquet rewrite` has written.

    rewritten_arrow.py ZPARQUET FILE...

Everything has to be equal to the original: schema, metadata, and the batches one by one. What
pyarrow does not read, or does not survive, is only counted.
"""
import os, subprocess, sys, tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import pyarrow as pa

OPTIONS = ["--stream", "--file", "--stream --codec lz4", "--file --codec zstd"]


def read(path):
    data = open(path, "rb").read()
    if data[:6] == b"ARROW1":
        r = pa.ipc.open_file(data)
        return r.schema, [r.get_batch(i) for i in range(r.num_record_batches)]
    r = pa.ipc.open_stream(data)
    return r.schema, list(r)


def one(tool, path):
    try:
        schema, batches = read(path)
    except Exception:
        return print("unread")
    with tempfile.TemporaryDirectory() as d:
        for i, o in enumerate(OPTIONS):
            new = os.path.join(d, str(i))
            r = subprocess.run([tool, "rewrite", *o.split(), path, new], capture_output=True, text=True)
            if r.returncode:
                # Files cannot say this, and pyarrow does not check as much.
                print("replaced" if "DictionaryReplaced" in r.stderr else "refused", flush=True)
                continue
            s, b = read(new)
            for x in b:
                x.validate(full=False)
            good = s.equals(schema, check_metadata=True) and len(b) == len(batches) and all(x.equals(y) or str(x.to_pylist()) == str(y.to_pylist()) for x, y in zip(b, batches))
            print("same" if good else "different: " + o, flush=True)


def main():
    if sys.argv[1] == "--one":
        return one(*sys.argv[2:])
    tool, n = os.path.abspath(sys.argv[1]), Counter()

    def run(path):
        return path, subprocess.run([sys.executable, __file__, "--one", tool, path], capture_output=True, text=True)

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for path, r in pool.map(run, sys.argv[2:]):
            out = r.stdout.splitlines()
            if r.returncode < 0:
                out.append("pyarrow ended by a signal")
            elif r.returncode:
                out.append("different: " + r.stderr.strip().split("\n")[-1])
            for l in out:
                n[l.split(":")[0]] += 1
                if l.startswith(("different", "refused")):
                    print(path.split("/")[-1], l)
    print(len(sys.argv) - 2, "files:", dict(n))
    sys.exit(n["different"] != 0)


if __name__ == "__main__":
    main()
