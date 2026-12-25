#!/usr/bin/env python3
"""Write vectors/data.zig: which files the tests read, and the SHA-256 of their rows.

    goldens.py ZPARQUET CORPUS

CORPUS is a checkout of apache/parquet-testing. A file only gets in if pyarrow reads the same
rows (compare.py), if both refuse it, or if it is in `documented`: then its rows were compared
with the description in the corpus (and those of incorrect_map_schema with what DuckDB reads).
"""
import hashlib, os, shutil, subprocess, sys
from concurrent.futures import ProcessPoolExecutor
from compare import attempt

documented = {
    "empty_data_pages_v1.parquet", "empty_data_pages_v2.parquet", "file_reference.parquet", "file_reference_shapes.parquet",
    "finite_vector_v1.parquet", "finite_vector_v2.parquet", "flba12_timestamp.parquet", "incorrect_map_schema.parquet",
    "int96_from_spark.parquet", "int96_timestamp_order.parquet", "map_no_value.parquet",
}
largest = 20000
# The only one with this encoding.
always = {"alp_extended.zstd.parquet"}
# With an encrypted footer, and with a plain one and encrypted columns.
encrypted = {"uniform_encryption.parquet.encrypted", "encrypt_columns_plaintext_footer.parquet.encrypted"}
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "vectors")
tool, corpus = sys.argv[1:]

for part in ("data", "bad_data"):
    os.makedirs(os.path.join(here, part), exist_ok=True)
    for f in sorted(os.listdir(os.path.join(corpus, part))):
        p = os.path.join(corpus, part, f)
        if f in encrypted or f.endswith(".parquet") and (os.path.getsize(p) <= largest or f in always) and "brotli" not in f:
            shutil.copyfile(p, os.path.join(here, part, f))

paths = [os.path.join(d, f) for d in ("data", "bad_data", "written", "damaged") for f in sorted(os.listdir(os.path.join(here, d))) if ".parquet" in f]
lines = []
with ProcessPoolExecutor() as pool:
    full = [os.path.join(here, p) for p in paths]
    for p, (_, ok, why) in zip(paths, pool.map(attempt, [tool] * len(paths), full)):
        if not ok and os.path.basename(p) not in documented:
            sys.exit("%s: %s" % (p, why))
        r = subprocess.run([tool, "cat", os.path.join(here, p)], capture_output=True)
        failure = "null"
        if r.returncode:
            failure = "error." + r.stderr.decode().strip().split(": ")[-1]
        lines.append('    .{ .name = "%s", .bytes = @embedFile("%s"), .rows = "%s", .failure = %s },' % (p, p, hashlib.sha256(r.stdout).hexdigest(), failure))
with open(os.path.join(here, "data.zig"), "w") as f:
    f.write("//! Written by tools/goldens.py.\n\npub const File = struct { name: []const u8, bytes: []const u8, rows: []const u8, failure: ?anyerror };\n\n")
    f.write("pub const files = [_]File{\n" + "\n".join(lines) + "\n};\n")
print(len(lines), "files")
