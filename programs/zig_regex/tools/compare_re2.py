#!/usr/bin/env python3
"""Asks Google's RE2 (pip package google-re2) for the answers that `fuzz COUNT SEED emit` gives:
compare_re2.py < CASES"""
import sys
import re2

cases = refused = wrong = 0
known, options = {}, {}
for flags in range(4):
    o = re2.Options()
    o.longest_match = bool(flags & 1)
    o.case_sensitive = not flags & 2
    o.log_errors = False
    options[flags] = o
for line in sys.stdin:
    flags, pattern, text, answer = line.rstrip("\n").split("\t")
    key = (flags, pattern)
    if key not in known:
        known.clear()
        try:
            known[key] = re2.compile(bytes.fromhex(pattern), options[int(flags)])
        except re2.error as e:
            known[key] = None
            print("RE2 refuses", bytes.fromhex(pattern).decode(), e)
            refused += 1
    r = known[key]
    if r is None:
        continue
    cases += 1
    m = r.search(bytes.fromhex(text))
    want = "-" if m is None else "".join("- " if m.start(i) < 0 else f"{m.start(i)},{m.end(i)} " for i in range(r.groups + 1))
    if want != answer:
        wrong += 1
        if wrong <= 20:
            print(f"flags {flags} {bytes.fromhex(pattern).decode()!r} in {bytes.fromhex(text).decode()!r}: RE2 {want}, here {answer}")
print(f"{cases} cases compared, {wrong} differ, {refused} patterns refused by RE2")
sys.exit(wrong > 0 or refused > 0)
