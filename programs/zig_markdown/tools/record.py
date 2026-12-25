"""Writes tests/recorded.zig, the answers of cmark and cmark-gfm to tests/cases.txt:
record.py CMARK CMARK_GFM > tests/recorded.zig

CMARK is cmark 0.31.2, CMARK_GFM is cmark-gfm 0.29.0.gfm.13. Cases are separated by lines
of %%; a line "commonmark", "gfm" or "github" (with footnotes) says what the ones after it are for."""
import subprocess, sys

def quote(b):
    return '"' + "".join({10: "\\n", 34: '\\"', 92: "\\\\", 9: "\\t"}.get(c) or (chr(c) if 32 <= c < 127 else f"\\x{c:02x}") for c in b) + '"'

print("//! Written by tools/record.py: the answers of cmark 0.31.2 and cmark-gfm 0.29.0.gfm.13.\n")
print("pub const Case = struct { gfm: bool, github: bool, source: []const u8, html: []const u8 };\n\n// zig fmt: off\npub const cases = [_]Case{")
gfm = github = False
for case in open("tests/cases.txt", "rb").read().split(b"%%\n"):
    for mode in (b"commonmark\n", b"gfm\n", b"github\n"):
        if case.startswith(mode): gfm, github, case = mode != b"commonmark\n", mode == b"github\n", case[len(mode):]
    command = [sys.argv[2], "--unsafe", "-e", "table", "-e", "strikethrough", "-e", "autolink", "-e", "tasklist", "-e", "tagfilter"] + ["-e", "footnotes"] * github if gfm else [sys.argv[1], "--unsafe"]
    html = subprocess.run(command, input=case, capture_output=True, check=True).stdout
    print(f"    .{{ .gfm = {str(gfm).lower()}, .github = {str(github).lower()}, .source = {quote(case)}, .html = {quote(html)} }},")
print("};")
