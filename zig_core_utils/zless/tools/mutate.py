#!/usr/bin/env python3
"""Break one rule at a time and see which tests notice: mutate.py ZIG [NAME...] [--jobs N]

Mutants of the module run its tests; mutants of the program are built and run through
test/behaviour.py, which needs Linux. Each is a copy in a temporary folder. Limits are on
processor time, so a busy machine cannot fake a caught mutant.
"""
import argparse, os, re, resource, shutil, signal, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

CPU = 60
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
P, L, D, M = "pager.zig", "layout.zig", "doc.zig", "main.zig"
MUTANTS = [
    ("line-start", D, "return if (try d.newlineBefore(edge, edge - longest)) |i| i + 1 else edge;", "return edge;", "a long line begins at another place when reached from its end"),
    ("line-end", D, "std.mem.alignForward(u64, start + longest, longest)", "std.mem.alignForward(u64, start + 1, longest)", "a line is cut in two at each multiple"),
    ("stale-block", D, "if (b.len >= need or b.final) return b.bytes[0..b.len];", "if (b.len < 1 << 30) return b.bytes[0..b.len];", "what came through the pipe later is not seen"),
    ("line-count", D, "m.lines += std.mem.countScalar(u8, t, '\\n');", "m.lines += std.mem.countScalar(u8, s, '\\n');", "lines after the place are counted as well"),
    ("numbered", D, "const want = n -| 1;", "const want = n;", "the line after the one wanted is found"),
    ("escape", L, "cell.text = \"ESC\";\n                cell.mark.odd = true;", "{}", "escape characters are sent as they are"),
    ("control", L, "} else if (use.c < 0x20 or use.c == 0x7f) {", "} else if (use.c == 0) {", "control characters are sent as they are"),
    ("direction", L, "} else if (!s.shown(use) or steers(use.c)) {", "} else if (!s.shown(use)) {", "characters that turn the direction of writing are sent"),
    ("bad-byte", L, "} else if (use.bad) {", "} else if (use.bad and use.c == 0) {", "bytes that are no character are sent"),
    ("colour-only", L, "        'm' => return i + 1,\n", "        'm', 'J', 'n' => return i + 1,\n", "other sequences count as colours"),
    ("colour-reset", L, "                s.len = 0;\n                from = end + 1;", "                from = end + 1;", "a reset keeps the colours before it"),
    ("colour-zero", L, "while (skip > 0 and i <= numbers.len) : (skip -= 1) i =", "while (false) : (skip -= 1) i =", "a zero within a colour counts as a reset"),
    ("tab-stop", L, "cell.width = s.o.tab - s.column % s.o.tab;", "cell.width = s.o.tab;", "a tab is always a full stop wide"),
    ("strike-bold", L, "mark.bold = true;", "mark.under = true;", "bold by overstriking is underlined"),
    ("wrap", L, "if (used + width > o.width and used > 0) {", "if (used + width >= o.width and used > 0) {", "rows are one column short"),
    ("row-style", L, ".plain = @intCast(c.plain), .style = style });", ".plain = @intCast(c.plain), .style = if (style.len > 200) style else .{} });", "colours end with the row"),
    ("clear-after", P, "            try w.print(\"\\x1b[{d};1H\\x1b[K\", .{y + 1});\n            try w.writeAll(row.written());", "            try w.print(\"\\x1b[{d};1H\", .{y + 1});\n            try w.writeAll(row.written());", "what was in a row before stays"),
    ("half", P, "v.half orelse (v.height + 2) / 2;", "v.half orelse v.height / 2;", "half a screen is less"),
    ("go-end", P, "for (1..v.height) |i| v.top =", "for (0..v.height) |i| v.top =", "the end is a row too high"),
    ("search-next", P, "if (again or v.top.row > 0) at = try v.d.next(x);", "if (v.top.row > 0) at = try v.d.next(x);", "searching again finds the same line"),
    ("search-back", P, "at = if (backwards) try v.d.previous(line) else try v.d.next(line);", "at = try v.d.next(line);", "a search backwards goes forwards"),
    ("invert", P, "return (m.find(m.ctx, text, 0) != null) != v.inverted;", "return m.find(m.ctx, text, 0) != null;", "! before a pattern has no effect"),
    ("highlight", P, "cell.plain + cell.plain_len > c.spans[span].start;", "cell.plain + cell.plain_len >= c.spans[span].start;", "one character too many is marked"),
    ("safe-name", P, "if (total <= room) try w.writeAll(if (c.text.len == 0) \" \" else c.text) else", "if (total <= room) try w.writeAll(s[c.at..c.next]) else", "a file's name is sent as it is"),
    ("pending", P, "                v.pending.clearRetainingCapacity();\n                v.count = null;\n                v.fresh = false;\n                try v.say(\"{s}\", .{if", "                v.count = null;\n                v.fresh = false;\n                try v.say(\"{s}\", .{if", "a key that was interrupted spoils the next one"),
    ("resize-place", P, "        try v.settle(at);\n        if (v.pad > 0) {\n            if (try", "        v.top.row = @min(at, 0);\n        if (v.pad > 0) {\n            if (try", "a resize goes back to the beginning of the line"),
    ("narrow", P, "return v.set.numbers and v.width > 8;", "return v.set.numbers;", "numbers are written past the edge of a narrow screen"),
    ("restore", M, "    host.setTerminal(tty, &before_us, false) catch {};\n}\n\nfn onEnd", "}\n\nfn onEnd", "a signal leaves the terminal without echo"),
    ("leave", M, "        if (other_screen) out.write(leave_text);", "", "the other screen stays"),
    ("shrink", M, "v.d.refresh(now < size and size != std.math.maxInt(u64));", "v.d.refresh(false);", "a file that was written anew shows its old text"),
    ("lone-interrupt", M, "            if (interrupted) {\n                interrupted = false;\n                return error.Interrupted;\n            }\n", "", "waiting for a pipe cannot be interrupted"),
    ("environment", M, "if (std.mem.indexOfScalar(u8, \"bhjkoOPtTuyzD\\\"#\", c) != null) break;", "", "the value of an unknown option in LESS counts as options"),
    ("proc", M, "if (st.isReg() and st.size > 0) {", "if (st.isReg()) {", "files in /proc are empty"),
]


def limited(args, cwd=None):
    limit = lambda: resource.setrlimit(resource.RLIMIT_CPU, (CPU, CPU))
    p = subprocess.run(args, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, preexec_fn=limit)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def one(job):
    zig, (name, file, old, new, what) = job
    d = tempfile.mkdtemp(prefix="zmut-")
    try:
        src, exe = os.path.join(d, "src"), os.path.join(d, "zless")
        shutil.copytree(os.path.join(HERE, "src"), src)
        path = os.path.join(src, file)
        text = open(path).read()
        if old and text.count(old) != 1:
            return name, "STALE", what, "%d places" % text.count(old)
        if old:
            open(path, "w").write(text.replace(old, new))
        program = file == M
        common = ["-fno-llvm", "--cache-dir", os.path.join(d, "cache"), "-femit-bin=" + exe]
        if program:
            args = [zig, "build-exe", *common, "--dep", "core", "--dep", "zless", "-Mroot=" + os.path.join(src, "main.zig"),
                    "-Mcore=" + os.path.join(HERE, "../lib/core/core.zig"), "-Mzless=" + os.path.join(src, "pager.zig")]
        else:
            args = [zig, "test", "--test-no-exec", *common, "-Mroot=" + os.path.join(src, "pager.zig")]
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if p.returncode:
            return name, "BROKEN", what, p.stdout.decode("utf-8", "replace")[:300].replace("\n", " ")
        if program:
            red = []
            code, out = limited([sys.executable, os.path.join(HERE, "test/behaviour.py"), exe])
            if code:
                red = sorted(set(re.findall(r"^FAIL: (.*)", out, re.M)))[:3] or ["the program ended"]
        else:
            code, out = limited([exe])
            names = re.findall(r"^\d+/\d+ \w+\.test[._](.*?)\.\.\.(OK|SKIP)?", out, re.M)
            red = [n for n, ok in names if not ok]
            if code in (-signal.SIGXCPU, -signal.SIGKILL):
                red = ["never ends: " + "; ".join(red)]
        return name, "red" if red else "SURVIVED", what, "; ".join(red)
    finally:
        shutil.rmtree(d, ignore_errors=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zig")
    p.add_argument("names", nargs="*")
    p.add_argument("--jobs", type=int, default=3)
    o = p.parse_args()
    for file in (P, M):
        base = one((o.zig, ("unchanged", file, "", "", "nothing")))
        if base[1] != "SURVIVED":
            sys.exit("the unchanged tests fail: %s" % (base,))
    todo, done = [m for m in MUTANTS if not o.names or m[0] in o.names], []
    with ThreadPoolExecutor(o.jobs) as x:
        for r in x.map(one, [(o.zig, m) for m in todo]):
            done.append(r)
            print("| `%s`: %s | %s | %s |" % (r[0], r[2], r[1], r[3]), flush=True)
    bad = [d[0] for d in done if d[1] != "red"]
    print("%d mutations, %d red%s" % (len(done), len(done) - len(bad), "; not red: " + ", ".join(bad) if bad else ""), file=sys.stderr)
    sys.exit(bool(bad))


main()
