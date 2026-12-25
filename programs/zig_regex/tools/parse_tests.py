#!/usr/bin/env python3
"""Takes the tests that say something about a pattern alone out of Go's
regexp/syntax/parse_test.go: parse_tests.py PARSE_TEST_GO > vectors/re2/parse.txt

Each line is a kind, a tab, the pattern as a Go string without quotes, and for a class a tab
and its ranges. Patterns that Go computes are in src/tests.zig."""
import re, sys

text = open(sys.argv[1], encoding="utf-8").read()
STRING = r'(`[^`]*`|"(?:[^"\\]|\\.)*")'


def section(name):
    a = text.index("var " + name + " = ")
    return text[a:text.index("\n}\n", a)]


def show(s):
    return s[1:-1].replace("\\", "\\\\").replace('"', '\\"') if s[0] == "`" else s[1:-1]


for name, flags in (("parseTests", ""), ("foldcaseTests", "i")):
    for m in re.finditer(r"^\t\{" + STRING + r",\s*" + STRING + r"\}", section(name), re.M):
        dump = m[2][1:-1]
        c = re.fullmatch(r"cc\{([0-9a-fx \-]*)\}", dump)
        print("class" + flags if c else "valid" + flags, show(m[1]), *([c[1]] if c else []), sep="\t")
for name in ("invalidRegexps", "onlyPerl", "onlyPOSIX"):
    for m in re.finditer(r"^\t" + STRING + r",", section(name), re.M):
        print(name, show(m[1]), sep="\t")
