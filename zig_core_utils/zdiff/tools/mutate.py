#!/usr/bin/env python3
"""Break one rule at a time and see whether the module's tests notice.

    mutate.py ZIG [NAME...] [--jobs N]

Each mutant is a copy of src in a temporary folder. Prints one line of a table each.
"""
import argparse, os, re, resource, shutil, signal, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

CPU = 90  # seconds; the unchanged tests take a small part of it
D, R = "diff.zig", "render.zig"
MUTANTS = [
    ("forward-step", D, "const from = if (lo < hi) hi else lo + 1;", "const from = if (lo <= hi) hi else lo + 1;", "the forward search prefers the other of two equal paths"),
    ("backward-step", D, "const from = if (lo < hi) lo else hi - 1;", "const from = if (lo + 1 < hi) lo else hi - 1;", "the backward search takes a worse path"),
    ("overlap", D, "if (odd and b_min <= d and d <= b_max and at(bd, d).* <= x)", "if (odd and b_min <= d and d < b_max and at(bd, d).* <= x)", "a meeting of the searches on the last diagonal is missed"),
    ("cost-limit", D, "return @max(4096, limit);", "return @max(256, limit);", "the search gives up earlier than GNU's"),
    ("best-forward", D, "if (f_best < @as(i64, x) + x - d) {", "if (f_best <= @as(i64, x) + x - d) {", "another of the equally good points is taken when giving up"),
    ("tired", D, "s.limit = @max(s.limit / 4, least);", "", "the limit never drops, so hostile input stays slow"),
    ("set-aside", D, "v.* = if (matches == 0) .drop else if (matches > many) .maybe else .keep;", "v.* = if (matches == 0) .drop else .keep;", "very common lines are never set aside"),
    ("set-aside-many", D, "many *= 2;", "many *= 1;", "the limit for common lines does not grow with the text"),
    ("settle-quarter", D, "if (unsure * 4 > run.len) {", "if (unsure * 2 > run.len) {", "runs with more unsure lines are dropped"),
    ("settle-group", D, "if (k - j >= least) @memset(run[j..k], .keep);", "", "long groups of unsure lines are dropped"),
    ("thin-end", D, "            thin(run, true);\n", "", "unsure lines near the end of a run stay dropped"),
    ("slide-up", D, "while (start > 0 and class[start - 1] == class[i - 1]) {", "while (false) {", "changes do not slide up"),
    ("slide-down", D, "while (i < n and class[start] == class[i]) {", "while (false) {", "changes do not slide down"),
    ("slide-level", D, "while (level < i) {", "while (false) {", "changes do not go back up to line up with the other text"),
    ("horizon", D, "start -|= horizon;", "start -|= 0;", "changes at the start have no room to slide"),
    ("horizon-end", D, "i = @min(i +| horizon, a.count());", "i = @min(i, a.count());", "changes at the end have no room to slide"),
    ("newline-counts", D, "                if (cut != null) {\n", "                if (false) {\n", "a missing last newline is lost when case is ignored"),
    ("hash-only", D, "if (k.hash == hash and std.mem.eql(u8, k.text, text)) {", "if (k.hash & 0xfff == hash & 0xfff) {", "lines with nearly the same hash count as equal"),
    ("space-amount", D, "            else => return solid,", "            else => return n,", "blanks at the end of a line count"),
    ("tabs-column", D, "'\\t' => column += o.tab - @mod(column, o.tab),", "'\\t' => column += o.tab,", "a tab always takes a full tab stop"),
    ("blank-lines", D, "if (i == line.len) return true;", "if (line.len == 0) return true;", "a line of blanks is not blank under -b and -w"),
    ("pass-over-new", D, "for (c.b..c.b + c.inserted) |i| if (!trivial(b.line(i), o)) return false;", "_ = b;", "added lines are not looked at"),
    ("last-line", D, "if (k == n) starts[k] = bytes.len;", "if (k == n) starts[k] = bytes.len - 1;", "the last byte of an unfinished line is lost"),
    ("hunk-join", R, "around *| 2 +| 1", "around *| 2", "neighbouring hunks are not joined"),
    ("hunk-ignored", R, "const least = if (y.ignore) around", "const least = if (x.ignore or y.ignore) around", "a passed-over change before another splits the hunk"),
    ("range-empty", R, "0 => try w.print(\"{d},0\", .{first}),", "0 => try w.print(\"{d},0\", .{first + 1}),", "an empty range names the line after it"),
    ("context-mark", R, "if (hunk[k].inserted > 0) \"!\" else \"-\"", "\"-\"", "changed lines are marked as deleted"),
    ("context-half", R, "    if (inserted) {\n", "    if (true) {\n", "the new half is written though nothing was added"),
    ("missing-newline", R, "if (body.len == text.len) try p.w.writeAll(missing_newline);", "", "a missing last newline is not shown"),
    ("expand", R, "const n = tab - @mod(column, tab);", "const n = tab;", "tabs are written with a full tab stop"),
    ("section-length", R, "t[0..@min(t.len, 40)]", "t[0..@min(t.len, 41)]", "the function name is longer than 40 bytes"),
    ("section-reuse", R, "return p.a.line(p.section orelse return null);", "return if (p.section) |s| (if (s >= before -| 1) p.a.line(s) else null) else null;", "a function found earlier is forgotten"),
]


def test(zig, src, d):
    exe = os.path.join(d, "test")
    p = subprocess.run([zig, "test", os.path.join(src, "diff.zig"), "-fno-llvm", "--cache-dir", os.path.join(d, "cache"), "--test-no-exec", "-femit-bin=" + exe],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode == 0:
        # Run directly, so that a mutant that never ends can be stopped.
        with open(os.path.join(d, "log"), "w+b") as log:
            # A limit on processor time, not on the clock: a busy machine must not make a
            # slow test look like a caught mutant.
            limit = lambda: resource.setrlimit(resource.RLIMIT_CPU, (CPU, CPU))
            code = subprocess.run([exe], stdin=subprocess.DEVNULL, stdout=log, stderr=log, preexec_fn=limit).returncode
            log.seek(0)
            return code, log.read().decode("utf-8", "replace")
    return p.returncode, p.stdout.decode("utf-8", "replace")


def one(job):
    zig, m = job
    name, file, old, new, what = m
    d = tempfile.mkdtemp(prefix="zmut-")
    try:
        src = os.path.join(d, "src")
        shutil.copytree(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../src"), src)
        path = os.path.join(src, file)
        text = open(path).read()
        if old and text.count(old) != 1:
            return name, "STALE", what, "%d places" % text.count(old)
        open(path, "w").write(text.replace(old, new) if old else text)
        code, out = test(zig, src, d)
        # A line "3/9 file.test.NAME..." that does not go on with OK is a failure or a crash.
        names = re.findall(r"^\d+/\d+ \w+\.test[._](.*?)\.\.\.(OK|SKIP)?", out, re.M)
        if not names:
            return name, "BROKEN", what, "does not compile: " + out[:300].replace("\n", " ")
        red = [n for n, ok in names if not ok]
        if code in (-signal.SIGXCPU, -signal.SIGKILL):
            return name, "red", what, "never ends: " + "; ".join(red)
        return name, "red" if code else "SURVIVED", what, "; ".join(red) or ("crash" if code else "")
    finally:
        shutil.rmtree(d, ignore_errors=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zig")
    p.add_argument("names", nargs="*")
    p.add_argument("--jobs", type=int, default=4)
    o = p.parse_args()
    base = one((o.zig, ("unchanged", D, "", "", "nothing", )))
    if base[1] != "SURVIVED":
        sys.exit("the unchanged tests fail: %s" % (base,))
    todo = [m for m in MUTANTS if not o.names or m[0] in o.names]
    with ThreadPoolExecutor(o.jobs) as x:
        done = []
        for r in x.map(one, [(o.zig, m) for m in todo]):
            done.append(r)
            print("| `%s`: %s | %s | %s |" % (r[0], r[2], r[1], r[3]), flush=True)
    bad = [d[0] for d in done if d[1] != "red"]
    print("\n%d mutations, %d red%s" % (len(done), len(done) - len(bad), "; not red: " + ", ".join(bad) if bad else ""), file=sys.stderr)
    sys.exit(bool(bad))


main()
