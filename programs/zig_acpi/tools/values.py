#!/usr/bin/env python3
"""What this library and ACPICA's acpiexec get from the same tables.

    python3 -I tools/values.py ACPI ACPIEXEC TABLE[,TABLE...] ...

Each argument is one set, the DSDT first. Every named value and every method without arguments
is evaluated by both, some after each other in one run, so what one leaves behind the next one
finds. Regions are plain memory, all zero at first. -x NAME leaves one out, such as a method
that never ends. Exit 1 if one set differs.
"""
import re, subprocess, sys

PLAIN = {"Integer", "String", "Buffer", "Package"}


def paths(acpi, files):
    out, at = [], []
    for line in subprocess.run([acpi] + files, capture_output=True, text=True).stdout.splitlines():
        m = re.match(r"(\d+) (\S{4}) (\w+) ?(.*)$", line)
        if not m:
            continue
        depth = int(m[1])
        at = at[:depth] + [m[2].rstrip("_") or "_"]
        if m[3] in PLAIN or (m[3] == "Method" and m[4].split()[0] == "0"):
            out.append("\\" + ".".join(at))
    return out


def judged(text):
    """acpiexec's answers in the words of `acpi`."""
    out = {}
    for part in re.split(r"^Evaluating ", text, flags=re.M)[1:]:
        path, _, rest = part.partition("\n")
        path = path.strip()
        if "failed with status" in rest:
            out[path] = "FAILED " + re.search(r"failed with status (\w+)", rest)[1]
            continue
        if "No object was returned" in rest:
            out[path] = "none"
            continue
        lines = [l for l in rest.splitlines()[1:] if re.match(r" +(\[|[0-9A-F]{4}: )", l)]
        out[path] = value(lines)[0]
    return out


def value(lines, k=0):
    """The value that begins at line k, and the line after it."""
    l = lines[k].strip()
    if m := re.match(r"\[Integer\] = ([0-9A-F]+)", l):
        return "%x" % int(m[1], 16), k + 1
    if m := re.match(r"\[String\] Length [0-9A-F]+ = (\".*\")", l):
        return m[1], k + 1
    if m := re.match(r"\[Buffer\] Length ([0-9A-F]+) =(.*)", l):
        n, data = int(m[1], 16), ""
        row = m[2].strip()
        k += 1
        while len(data) < 2 * n:
            if not row:
                row = lines[k].strip()
                k += 1
            data += row.split(":", 1)[1].split("//")[0].replace(" ", "")
            row = ""
        return "<" + data.lower() + ">", k
    if m := re.match(r"\[Package\] Contains (\d+) Elements", l):
        items = []
        k += 1
        for _ in range(int(m[1])):
            v, k = value(lines, k)
            items.append(v)
        return "[" + " ".join(items) + "]", k
    if m := re.match(r"\[Object Reference\].* Name (\S{4})", l):
        return "ref:" + m[1], k + 1
    return l, k + 1


def batches(names):
    """acpiexec takes 511 characters."""
    some, long = [], 0
    for n in names:
        if long + len(n) + 9 > 500:
            yield some
            some, long = [], 0
        some.append(n)
        long += len(n) + 9
    if some:
        yield some


def main():
    acpi, judge, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
    out = {rest[k + 1] for k in range(len(rest) - 1) if rest[k] == "-x"}
    sets = [a for k, a in enumerate(rest) if a != "-x" and (k == 0 or rest[k - 1] != "-x")]
    bad = 0
    for s in sets:
        files = s.split(",")
        names = [n for n in paths(acpi, files) if n not in out]
        ours, theirs = {}, {}
        for some in batches(names):
            args = [a for n in some for a in ("-e", n)]
            for line in subprocess.run([acpi] + args + files, capture_output=True, text=True, errors="replace").stdout.splitlines():
                if m := re.match(r"(\\\S*) = (.*)$", line):
                    ours[m[1]] = m[2]
                elif m := re.match(r"(\\\S*): (FAILED .*)$", line):
                    ours[m[1]] = m[2]
            run = [judge, "-di", "-dr", "-b", ";".join("execute " + n for n in some)] + files
            theirs.update(judged(subprocess.run(run, capture_output=True, text=True, errors="replace", stdin=subprocess.DEVNULL, timeout=600).stdout))
        differ = []
        for n in names:
            a, b = ours.get(n, "nothing"), theirs.get(n, "nothing")
            if a.startswith("FAILED") and b.startswith("FAILED"):
                continue
            if a != b:
                differ.append((n, a, b))
        print("%-9s %4d values  %s" % ("same" if not differ else "DIFFERENT", len(names), s))
        for n, a, b in differ[:20]:
            print("    %s\n        ours:  %s\n        judge: %s" % (n, a[:300], b[:300]))
        bad += bool(differ) or not names
    print("%d sets, %d different" % (len(sets), bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
