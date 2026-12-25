#!/usr/bin/env python3
"""Ask GNU grep, GNU sed and CPython what random patterns match; write src/vectors/regex.golden.

    python3 -I tools/gen_regex_golden.py /usr/bin/grep /usr/bin/sed > src/vectors/regex.golden

A record is six lines, each after a colon: the pattern, `i` or `-`, a line of text, the
non-empty matches (U+001F between them), `=` when `grep -oE` prints the same or `!` when it does
not, and what `sed -E s/PATTERN/[&|\\1|\\2]/g` makes of the line, or `!` when sed does not
find the same matches.

The matches are CPython's, asked exhaustively: for every start and every end, longest first,
whether the pattern can match exactly that. That is leftmost-longest by definition, with no
search strategy involved. It settles the cases where glibc gets repeated groups holding ^, $,
\\b or \\B wrong. The generator is seeded: the same tools give the same file.
"""
import random
import re
import subprocess
import sys

GREP, SED = sys.argv[1], sys.argv[2]
ENV = {"LC_ALL": "C.UTF-8", "PATH": "/usr/bin:/bin"}
rnd = random.Random(20261225)
ATOMS = ["a", "b", "c", "ab", "x", "é", "ж", ".", "[ab]", "[^a]", "[a-c]", "[[:alpha:]]", "[[:digit:]x]",
         "[^[:space:]]", "\\w", "\\W", "\\s", "1", "_", " ", "\\.", "[]a]", "[^]b]", "[a-]", "[\\.]", "日"]
ZERO = ["^", "$", "\\b", "\\B", "\\<", "\\>"]
CHARS = ["a", "b", "c", "a", "b", "x", "A", "B", "1", "2", "_", " ", ".", "-", "]", "é", "É", "ж", "Ж", "日", "\\", "\t"]
QUANT = ["*", "+", "?", "{2}", "{1,2}", "{,2}", "{2,}", "{0,1}", "{0}"]


def pattern(depth):
    out = []
    for _ in range(rnd.randint(1, 3)):
        r = rnd.random()
        if r < 0.10:
            out.append(rnd.choice(ZERO))
            continue
        if r < 0.45 and depth < 3:
            atom = "(" + "|".join(pattern(depth + 1) for _ in range(rnd.choice([1, 1, 2, 3]))) + ")"
        else:
            atom = rnd.choice(ATOMS)
            if atom == "ab" and rnd.random() < 0.5:
                out.append(atom)
                continue
        if rnd.random() < 0.4:
            atom += rnd.choice(QUANT)
        out.append(atom)
    return "".join(out)


def run(cmd, line):
    p = subprocess.run(cmd, input=(line + "\n").encode(), capture_output=True, env=ENV)
    try:
        return p.returncode, p.stdout.decode(), p.stderr.decode()
    except UnicodeDecodeError:
        # sed 4.10 can cut a character in two after an empty match; that is no reference.
        return 1, "", "cut character"


def python_pattern(pat):
    for a, b in (("[[:alpha:]]", "[^\\W\\d_]"), ("[[:digit:]x]", "[0-9x]"), ("[^[:space:]]", "[^\\s]"),
                 ("[]a]", "[\\]a]"), ("[^]b]", "[^\\]b]"), ("[\\.]", "[\\\\.]"),
                 ("\\<", "\\b(?=\\w)"), ("\\>", "\\b(?<=\\w)"), ("$", "\\Z")):
        pat = pat.replace(a, b)
    return pat


def exhaustive(pat, icase, line):
    """Every match as sed counts them: (start, end) pairs."""
    exact = [re.compile(f"(?:{python_pattern(pat)})(?=.{{{k}}}\\Z)", re.S | (re.I if icase else 0))
             for k in range(len(line) + 1)]
    out, at, last = [], 0, None
    while at <= len(line):
        hit = next(((i, j) for i in range(at, len(line) + 1) for j in range(len(line), i - 1, -1)
                    if exact[len(line) - j].match(line, i)), None)
        if hit is None:
            break
        i, j = hit
        if j > i or last != i:
            out.append(hit)
            last = j
        at = j if j > i else j + 1
    return out


def main():
    ver = [subprocess.run([t, "--version"], capture_output=True, text=True).stdout.split("\n")[0] for t in (GREP, SED)]
    print(f"# {ver[0]}; {ver[1]}; CPython {sys.version.split()[0]}; LC_ALL=C.UTF-8")
    n = 0
    while n < 3000:
        pat = pattern(0)
        line = "".join(rnd.choice(CHARS) for _ in range(rnd.randint(0, 12)))
        icase = rnd.random() < 0.25
        matches = exhaustive(pat, icase, line)
        want = [line[i:j] for i, j in matches if j > i]
        marked, at = "", 0
        for i, j in matches:
            marked += line[at:i] + "[" + line[i:j] + "]"
            at = j
        marked += line[at:]
        rc, found, err = run([GREP, "-a", "-oE"] + (["-i"] if icase else []) + ["-e", pat], line)
        if rc > 1 or err:
            continue
        flags = "g" + ("I" if icase else "")
        rc, plain, err = run([SED, "-E", f"s/{pat}/[&]/{flags}"], line)
        if rc or err:
            continue
        groups = min(pat.count("("), 2)  # every ( in these patterns opens a group
        repl = "[&" + "".join(f"|\\{g}" for g in range(1, groups + 1)) + "]"
        rc, sub, err = run([SED, "-E", f"s/{pat}/{repl}/{flags}"], line)
        sep = "\x1f"
        for field in (pat, "i" if icase else "-", line, sep.join(want),
                      "=" if found.split("\n")[:-1] == want else "!",
                      sub[:-1] if plain[:-1] == marked and not err else "!"):
            print(":" + field)
        n += 1


main()
