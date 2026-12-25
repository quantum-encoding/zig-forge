#!/usr/bin/env python3
"""cases.py ASK: asks the kernel, through tools/ask, about the programs in src/unit_test.zig
that the checker calls certainly wrong, or finds nothing wrong with. Exits with 1 if the kernel
takes one of the first kind."""
import os, re, subprocess, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
text = open(os.path.join(here, "src", "unit_test.zig")).read()
names = {n: v for n, v in re.findall(r'const (lookup|packet|end) = "(.*?)";', text)}
cases = []
for context, source, want in re.findall(r"try finds\(\.(\w+),(.*?), &\.\{(.*?)\}\);\n", text, re.S):
    parts = []
    for part in re.findall(r'"([^"]*)"|\\\\(.*?)\n|(\w+(?:\[0\.\.14\])?)', source + "\n"):
        name = part[2].partition("[")
        parts.append(part[0] or part[1] + ";" * bool(part[1]) or (names[name[0]][:14 if name[1] else None] if name[0] in names else ""))
    source = "".join(parts)
    if source:
        cases.append((context, source, "true" in want, not want.strip()))
r = subprocess.run([sys.argv[1]], input="".join(f"{c}\t{s}\n" for c, s, _, _ in cases), text=True, stderr=subprocess.PIPE)
answers = r.stderr.splitlines()
assert r.returncode == 0 and len(answers) == len(cases), r.stderr[-500:]
wrong = 0
for (c, s, certain, clean), a in zip(cases, answers):
    verdict, _, why = a.partition("\t")
    bad = certain and verdict == "accepted"
    wrong += bad
    print(("WRONG " if bad else "ok    ") + ("certain " if certain else "clean   " if clean else "perhaps ") + verdict + "  " + why[:70] + "  <- " + s[-60:])
print(f"{len(cases)} programs, {sum(x[2] for x in cases)} certainly wrong, {wrong} of those accepted by the kernel")
sys.exit(wrong != 0)
