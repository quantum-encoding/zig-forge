#!/usr/bin/env python3
"""Write vectors/arrow.zig: the SHA-256 of the rows of each file of vectors/arrow, or the error.

    goldens_arrow.py ZPARQUET ARROW_TESTING

ARROW_TESTING is a checkout of apache/arrow-testing, whose files with contents as JSON are the
measure, and pyarrow, both by compare_arrow.py. `stricter` are the ones only refused here.
"""
import filecmp, hashlib, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from compare_arrow import attempt

stricter = {
    # An order of bytes that is none.
    "clusterfuzz-testcase-minimized-arrow-ipc-stream-fuzz-5718685113384960",
    "clusterfuzz-testcase-arrow-ipc-file-fuzz-6051391008473088",
}
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "vectors")
tool, corpus = sys.argv[1:]
data = os.path.join(corpus, "data")
paths, originals = [], []
for d in sorted(os.listdir(os.path.join(here, "arrow"))):
    for f in sorted(os.listdir(os.path.join(here, "arrow", d))):
        p = os.path.join("arrow", d, f)
        for o in ("arrow-ipc-stream/integration/" + d, "arrow-ipc-stream", "arrow-ipc-file"):
            o = os.path.join(data, o, f)
            if os.path.exists(o) and filecmp.cmp(o, os.path.join(here, p), shallow=False):
                paths.append(p)
                originals.append(o)
                break
        else:
            sys.exit(p + " is not that of the corpus")

lines, by_json = [], 0
with ThreadPoolExecutor(os.cpu_count()) as pool:
    for p, (_, out) in zip(paths, pool.map(attempt, [tool] * len(paths), originals)):
        if not any(x[0] for x in out) and os.path.basename(p) not in stricter or any(x[0] is False for x in out) and os.path.basename(p) not in stricter:
            sys.exit("%s: %s" % (p, out))
        r = subprocess.run([tool, "cat", os.path.join(here, p)], capture_output=True)
        failure = "error." + r.stderr.decode().strip().split(": ")[-1] if r.returncode else "null"
        rows = "" if r.returncode else hashlib.sha256(r.stdout).hexdigest()
        lines.append('    .{ .name = "%s", .bytes = @embedFile("%s"), .rows = "%s", .failure = %s },' % (p, p, rows, failure))
with open(os.path.join(here, "arrow.zig"), "w") as f:
    f.write("//! Written by tools/goldens_arrow.py.\n\npub const File = struct { name: []const u8, bytes: []const u8, rows: []const u8, failure: ?anyerror };\n\n")
    f.write("pub const files = [_]File{\n" + "\n".join(lines) + "\n};\n")
print(len(lines), "files")
