"""Writes data.zig from what is in this directory: python3 -I index.py"""
import os
here = os.path.dirname(os.path.abspath(__file__))
sums = dict(reversed(l.split()) for l in open(here + "/SHA256SUMS"))
out = ["//! Written by index.py. Where the files are from: README.md.", "",
       "pub const File = struct { name: []const u8, data: []const u8, sha256: *const [64]u8 = undefined };", ""]
for name, d in (("golden", "golden"), ("golden_errors", "errors"), ("corpus", "corpus"), ("crafted", "crafted"),
                ("xz", "xz"), ("xz_filters", "xz-filters"),
                ("damaged_zstd", "damaged-zstd"), ("strict_zstd", "damaged-zstd/strict"), ("damaged_xz", "damaged-xz")):
    out.append(f"pub const {name} = [_]File{{")
    for f in sorted(os.listdir(f"{here}/{d}")):
        p = f"{d}/{f}"
        if os.path.isdir(f"{here}/{p}"): continue
        s = f', .sha256 = "{sums[p]}"' if p in sums else ""
        out.append(f'    .{{ .name = "{p}", .data = @embedFile("{p}"){s} }},')
    out.append("};")
out.append("""
pub const Dictionary = struct { dictionary: []const u8, id: u32, data: []const u8, want: []const u8 };
pub const dictionary: Dictionary = .{
    .dictionary = @embedFile("dictionary/trained.dict"),
    .id = 8878,
    .data = @embedFile("dictionary/sample.trained.zst"),
    .want = @embedFile("dictionary/sample.txt"),
};
pub const raw_dictionary: Dictionary = .{
    .dictionary = @embedFile("dictionary/raw.dict"),
    .id = 0,
    .data = @embedFile("dictionary/sample.raw.zst"),
    .want = @embedFile("dictionary/sample.txt"),
};
pub const missing_symbols = @embedFile("dictionary/http-dict-missing-symbols");
pub const http = @embedFile("dictionary/http");""")
open(here + "/data.zig", "w").write("\n".join(out) + "\n")
