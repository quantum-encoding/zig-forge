#!/usr/bin/env python3
"""Compares zprotoc's FileDescriptorSet with protoc's, octet for octet.

    compare_protoc.py ZPROTOC PROTOC ROOT[:ROOT...] [FILE...]

Without files: every .proto below the first root. Both compilers must accept or both refuse
each file, and what they write must be the same. Differences are shown as text.
"""
import concurrent.futures, difflib, os, subprocess, sys, tempfile

zprotoc, protoc, roots = sys.argv[1], sys.argv[2], sys.argv[3].split(":")
files = sys.argv[4:] or sorted(os.path.relpath(os.path.join(d, f), roots[0])
                               for d, _, fs in os.walk(roots[0]) for f in fs if f.endswith(".proto"))
flags = [f"-I{r}" for r in roots]


def run(tool, paths, out):
    p = subprocess.run([tool, *flags, "--include_imports", f"--descriptor_set_out={out}", *paths],
                       capture_output=True, text=True, errors="replace", timeout=60)
    return p.returncode, p.stderr.strip()


def text(data):
    p = subprocess.run([protoc, f"-I{roots[-1]}", "--decode=google.protobuf.FileDescriptorSet", "google/protobuf/descriptor.proto"],
                       input=data, capture_output=True)
    return p.stdout.decode(errors="replace").splitlines()


def one(path):
    with tempfile.TemporaryDirectory() as t:
        a, b = os.path.join(t, "z"), os.path.join(t, "p")
        (za, ze), (pa, pe) = run(zprotoc, [path], a), run(protoc, [path], b)
        if za not in (0, 1):
            return "CRASH", ze[:1500]
        if (za == 0) != (pa == 0):
            return ("only zprotoc refuses", ze[:300]) if za else ("only protoc refuses", pe[:300])
        if za:
            return "both refuse", f"    z: {ze[:150]}\n    p: {pe[:150]}"
        x, y = open(a, "rb").read(), open(b, "rb").read()
        if x == y:
            return "same", ""
        return "DIFFERENT", "\n".join(list(difflib.unified_diff(text(y), text(x), "protoc", "zprotoc", lineterm="", n=2))[:14])


def batch(paths):
    """Many files in one run of each compiler; one by one only where that is not the same."""
    if len(paths) > 1:
        with tempfile.TemporaryDirectory() as t:
            a, b = os.path.join(t, "z"), os.path.join(t, "p")
            if run(zprotoc, paths, a)[0] == 0 == run(protoc, paths, b)[0] and open(a, "rb").read() == open(b, "rb").read():
                return [("same", "")] * len(paths)
        half = len(paths) // 2
        return batch(paths[:half]) + batch(paths[half:])
    return [one(paths[0])]


count = {}
batches = [files[i:i + 32] for i in range(0, len(files), 32)]
with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    results = [r for b in pool.map(batch, batches) for r in b]
    for path, (what, why) in zip(files, results):
        count[what] = count.get(what, 0) + 1
        if what != "same" and (what != "both refuse" or "-v" in os.environ.get("FLAGS", "")):
            print(f"{what}: {path}\n{why}")
print(count)
sys.exit(0 if set(count) <= {"same", "both refuse"} else 1)
