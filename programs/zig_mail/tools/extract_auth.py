#!/usr/bin/env python3
"""Cut the signed message of RFC 8463 appendix A, its keys and records into testdata/rfc_auth.txt.

    python3 -I tools/extract_auth.py rfc8463.txt > testdata/rfc_auth.txt

Each piece starts with a line "%% name".
"""
import re, sys

lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
# Page breaks: the footer, a form feed and the header.
clean, i = [], 0
while i < len(lines):
    if i + 2 < len(lines) and re.match(r"\S.*\[Page \d+\]$", lines[i]):
        while clean and not clean[-1]:
            clean.pop()
        i += 3
        while i < len(lines) and not lines[i]:
            i += 1
        clean.append("")
        continue
    clean.append(lines[i])
    i += 1


def between(start, end, after=0):
    a = next(n for n in range(after, len(clean)) if re.search(start, clean[n]))
    b = next(n for n in range(a, len(clean)) if re.search(end, clean[n]))
    return a, b


a, b = between(r"^A\.1\.  Secret Keys", r"END RSA PRIVATE KEY")
seed = next(l.strip() for l in clean[a:b] if l.strip().endswith("A="))
k = next(n for n in range(a, b) if "BEGIN RSA" in clean[n])
print("%% ed25519 seed\n" + seed)
print("%% rsa key\n" + "\n".join(l.strip() for l in clean[k:b + 1] if l.strip()))
for who in ("brisbane", "test"):
    a, b = between(r"^%s\._domainkey" % who, r'"\)$')
    print("%% " + clean[a].split(". IN TXT")[0] + "\n" + "".join(re.findall(r'"([^"]*)"', "\n".join(clean[a:b + 1]))))
a, b = between(r"^   DKIM-Signature: v=1; a=ed25519", r"^   Joe\.$")
print("%% message\n" + "\n".join(l[3:] for l in clean[a:b + 1]) + "\n")
