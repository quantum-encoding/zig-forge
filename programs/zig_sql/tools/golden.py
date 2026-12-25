#!/usr/bin/env python3
"""Record sqlite3's answers to src/testdata/scripts/*.sql in src/testdata/golden/*.txt.

    python3 -I tools/golden.py [sqlite3]

The files have the format tools/diff.py --save writes: "Q sql" (rows in order) or "U sql"
(rows in any order), the rows as `quote` mode prints them or ERROR, and a blank line.
"""
import glob, importlib.util, os, sys

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("diff", os.path.join(here, "diff.py"))
diff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diff)

sqlite = sys.argv[1] if len(sys.argv) > 1 else "sqlite3"
for path in sorted(glob.glob(os.path.join(here, "../src/testdata/scripts/*.sql"))):
    with open(path, encoding="utf-8") as f:
        script = [(l.rstrip("\n").rstrip(";"), "ORDER BY" in l.upper()) for l in f if l.strip()]
    answers, _ = diff.run([sqlite, "-batch", "-init", "/dev/null", "-quote", ":memory:"], script, diff.SQLITE_PROLOGUE)
    # An unterminated literal swallows the marker after it: such a line is always an error.
    while len(answers) < len(script): answers.append(["Parse error"])
    out = os.path.join(here, "../src/testdata/golden", os.path.basename(path)[:-4] + ".txt")
    with open(out, "w", encoding="latin-1") as f:
        for (q, ordered), rows in zip(script, answers):
            f.write("%s %s\n%s\n\n" % ("Q" if ordered else "U", q.encode().decode("latin-1"), "\n".join(diff.canon(rows, ordered))))
    print(os.path.basename(out), len(script), "statements,", sum(diff.canon(r, True) == ["ERROR"] for r in answers), "errors")
