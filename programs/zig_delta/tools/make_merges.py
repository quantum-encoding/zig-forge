"""Writes vectors/merges.answers, the answers of git merge-file to made-up texts:
make_merges.py FILE. Numbers are u32, little-endian. A case is the base, our side and their
side, each with its length in front, then for each of WAYS the exit status and the text."""
import os, struct, subprocess, sys, tempfile

sys.argv, out = [sys.argv[0], "true", "random:vectors", "0", "1"], sys.argv[1]
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import compare_merge as c

cases = []
c.check = cases.append
n = 0
data = b""
kept = 0
# Ours, base, theirs. First line ends: each side has a say about those of the markers.
CHOSEN = [
    (b"a\r\n", b"", b"b\r\n"), (b"a\n", b"", b"b\r\n"),
    (b"k\r\na\r\n", b"k\r\nx\r\n", b"k\r\nb\r\n"), (b"k\r\na\n", b"k\r\nx\n", b"k\r\nb\n"),
    (b"0\nk\r\nl\r\na\r\n", b"k\r\nl\r\nx\r\n", b"k\r\nl\r\nb\r\n"),
    (b"K\na\r\n", b"k\r\nm\r\nx\r\n", b"k\r\nm\r\nb\r\n"),
    (b"k\r\nm\r\nb\r\n", b"k\r\nm\r\nx\r\n", b"K\na\r\n"),
    (b"k\r\nN\n1\r\nz\r\na", b"k\r\n1\r\nz\r\nx", b"k\r\n1\r\nz\r\nb"),
    (b"k\r\nz\n1\r\n", b"k\r\nz\n2\r\n", b"k\r\nz\n3\r\n"),
    # Between two conflicts: five lines without a letter or digit, four such, four with one, and four with one that is not ASCII.
    (b"a\n{\n\n}\n--\n}\nc\n", b"x\n{\n\n}\n--\n}\ny\n", b"b\n{\n\n}\n--\n}\nd\n"),
    (b"a\n{\n\n}\n--\nc\n", b"x\n{\n\n}\n--\ny\n", b"b\n{\n\n}\n--\nd\n"),
    (b"a\n{\n\n}\n1\nc\n", b"x\n{\n\n}\n1\ny\n", b"b\n{\n\n}\n1\nd\n"),
    (b"a\n{\n\n}\n\xc3\xa9_\nc\n", b"x\n{\n\n}\n\xc3\xa9_\ny\n", b"b\n{\n\n}\n\xc3\xa9_\nd\n"),
    (b"a", b"x", b"b"), (b"k\r\na", b"k\r\nx", b"k\r\nb"),
]
text = lambda b: struct.pack("<I", len(b)) + b
while kept < 150 + len(CHOSEN):
    cases[:] = CHOSEN[kept:kept + 1]
    if not cases:
        c.made_up(n)
        n += 1
    ours, base, theirs = cases[0]
    if ours == theirs or base in (ours, theirs): continue
    kept += 1
    data += text(base) + text(ours) + text(theirs)
    with tempfile.TemporaryDirectory() as d:
        paths = [d + "/ours", d + "/base", d + "/theirs"]
        for p, t in zip(paths, cases[0]): open(p, "wb").write(t)
        for w in c.WAYS:
            r = subprocess.run(["git", "merge-file", *w, "-p", "-q", *c.LABELS, *paths], capture_output=True)
            data += struct.pack("<I", r.returncode) + text(r.stdout)
open(out, "wb").write(data)
