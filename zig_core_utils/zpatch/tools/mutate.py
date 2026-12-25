#!/usr/bin/env python3
"""Break one rule at a time and see which tests notice: mutate.py ZIG [NAME...] [--jobs N]

Mutants of the module run its tests; mutants of the program are built and run through
test/safety.py and three seconds of test/compare_gnu.py. Each is a copy in a temporary
folder. Limits are on processor time, so a busy machine cannot fake a caught mutant.
"""
import argparse, os, re, resource, shutil, signal, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

CPU = 60
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
P, A, J, S, M = "patch.zig", "apply.zig", "reject.zig", "safe.zig", "main.zig"
MUTANTS = [
    ("absolute-name", S, "path[0] == '/' or ", "", "absolute names are accepted"),
    ("dot-dot", S, 'if (std.mem.eql(u8, c, "..")) return false;', "if (c.len > 4096) return false;", "names with .. are accepted"),
    ("follow-folders", S, "return sys.openAt(dir, part, .{ .directory = true, .nofollow = true }) catch", "return sys.openAt(dir, part, .{ .directory = true }) catch", "links to folders are followed"),
    ("follow-file", S, "const st = sys.statAt(p.dir, p.leaf, .nofollow) catch", "const st = sys.statAt(p.dir, p.leaf, .follow) catch", "a file that is a link is read through"),
    ("write-in-place", S, "        const fd = sys.openAt(p.dir, t, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e|\n", "        if (sys.openAt(p.dir, p.leaf, .{ .mode = .w, .create = true, .trunc = true })) |x| {\n            defer sys.close(x);\n            return sys.writeAll(x, c.bytes);\n        } else |_| {}\n        const fd = sys.openAt(p.dir, t, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e|\n", "files are written where they are, through links"),
    ("link-target", S, "if (depth == 0) return false;", "if (depth == 0) return true;", "links that lead outside are made"),
    ("pending-link", M, "return if (x.now == null) .file_gone else .file_there;", "return if (x.now == null) .file_gone else .nothing;", "a name through a link made by the same patch is noticed only when writing"),
    ("dry-run", M, "    if (dry) return;\n    in_commit = true;", "    in_commit = true;", "a dry run changes files"),
    ("name-choice", M, "return .{ std.mem.count(u8, s, \"/\"), s.len - i, s.len };", "return .{ s.len, s.len - i, s.len };", "of several files another is chosen"),
    ("strip-count", M, "while (left > 0) : (left -= 1) {", "while (left > 1) : (left -= 1) {", "one component too few is stripped"),
    ("in-the-way", M, "place = if (in_the_way and makesFile(f, h)) null else find(", "place = find(", "a new file is added to one that is there"),
    ("deletes", M, "if (bytes.len == 0 and (goesAway(f) or remove_empty)) {", "if (goesAway(f) or remove_empty) {", "a file is removed though it has other contents"),
    ("undo-copy", M, "if (g.move == .copy and reverse) {", "if (g.move == .copy and reverse and f.at == 1 << 40) {", "undoing a copy changes the original"),
    ("undo-changed-copy", M, "if (original_now != null and std.mem.eql(u8, now.bytes, original_now.?.bytes)) {", "if (original_now != null and now.bytes.len < 1 << 40) {", "undoing a copy removes it though it has changed"),
    ("backup", M, "if (got.found_existing) return;", "if (got.found_existing and x.path.len > 1 << 20) return;", "a second backup replaces the first"),
    ("status", M, "    if (failed > 0) status = @max(status, 1);\n", "", "failed hunks do not show in the exit status"),
    ("in-order", A, "const lowest: i64 = @as(i64, @intCast(p.settled)) + 1;", "const lowest: i64 = 1;", "a hunk may go before lines already changed"),
    ("settled", A, "                p.settled = line;\n", "", "deleted lines stay"),
    ("start-anchor", A, "if (skip_front < 0 and h.old <= 1) {", "if (false) {", "a hunk at the start of the file fits anywhere"),
    ("end-anchor", A, "        if (skip_back < 0) {", "        if (false) {", "a hunk at the end of the file fits anywhere"),
    ("fuzz-ends", A, "for (w[front .. w.len - back], front..) |want, i| {", "_ = front;\n        for (w[0 .. w.len - back], 0..) |want, i| {", "lines to be ignored are compared"),
    ("nearest", A, "if (over <= under) up += 1 else down -= 1;", "if (over <= under) up += 1 else down = 0;", "places before the expected one are given up"),
    ("tie", A, "const line = 1 + guess - 1 + (if (over <= under) over else -under);", "const line = 1 + guess - 1 + (if (over < under) over else -under);", "of two places as close the wrong one is taken"),
    ("offset-carries", A, "        p.offset = place.offset;\n", "", "the offset of a hunk is not used for the next"),
    ("newline-joins", A, "if (last.len > 0 and last[last.len - 1] != '\\n') try p.out.append(p.a, \"\\n\");", "if (last.len > 1 << 40) try p.out.append(p.a, \"\\n\");", "a line without a newline is joined to the next"),
    ("work", A, "if (p.left == 0) return error.TooMuchWork;", "if (p.left == 0) p.left = 1;", "the search has no end"),
    ("fuzz-clamp", A, "const f: i64 = @min(@as(i64, @intCast(@min(fuzz, w.len))), most);", "const f: i64 = @intCast(fuzz);", "more lines than there are can be ignored"),
    ("no-newline", P, 'if (p.starts(i + 1, "\\\\ ")) t = std.mem.cutSuffix(u8, t, "\\n") orelse t;', "", "a missing last newline is not understood"),
    ("counts", P, "if (left[0] == 0) return p.bad(.malformed, i);", "if (left[0] == 0) return null;", "too many deleted lines end the hunk without a word"),
    ("mangled", P, "if (!same(a[x].text, b[y].text)) return p.bad(.mangled, at + 1);", "", "halves that disagree are accepted"),
    ("empty-range", P, ".old = h.first[0] + @intFromBool(h.counts[0] == 0),", ".old = h.first[0],", "lines are added one line too early"),
    ("epoch-zone", P, "    return seconds == 0;\n", "    return seconds == 0 and off == 0;\n", "the epoch is known in one zone only"),
    ("nul-name", P, "if (std.mem.indexOfScalar(u8, q.text, 0) != null) return null;", "", "a quoted name may hold a NUL"),
    ("reversed-order", P, "for ([2]Op{ .add, .delete }) |op| for", "for ([2]Op{ .delete, .add }) |op| for", "undone hunks add before they delete"),
    ("reject-marks", J, 'if (both[0] and both[1]) "! " else', "if (false) \"! \" else", "rejected changes lose their mark"),
]


def limited(args, cwd=None):
    limit = lambda: resource.setrlimit(resource.RLIMIT_CPU, (CPU, CPU))
    p = subprocess.run(args, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, preexec_fn=limit)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def one(job):
    zig, (name, file, old, new, what) = job
    d = tempfile.mkdtemp(prefix="zmut-")
    try:
        src, exe = os.path.join(d, "src"), os.path.join(d, "patch")
        shutil.copytree(os.path.join(HERE, "src"), src)
        path = os.path.join(src, file)
        text = open(path).read()
        if old and text.count(old) != 1:
            return name, "STALE", what, "%d places" % text.count(old)
        if old:
            open(path, "w").write(text.replace(old, new))
        lines = "-Mzdiff=" + os.path.join(HERE, "../zdiff/src/diff.zig")
        program = file in (S, M)
        common = ["-fno-llvm", "--cache-dir", os.path.join(d, "cache"), "-femit-bin=" + exe]
        if program:
            args = [zig, "build-exe", *common, "--dep", "core", "--dep", "zpatch", "--dep", "zdiff", "-Mroot=" + os.path.join(src, "main.zig"),
                    "-Mcore=" + os.path.join(HERE, "../lib/core/core.zig"), "--dep", "zdiff", "-Mzpatch=" + os.path.join(src, "patch.zig"), lines]
        else:
            args = [zig, "test", "--test-no-exec", *common, "--dep", "zdiff", "-Mroot=" + os.path.join(src, "patch.zig"), lines]
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if p.returncode:
            return name, "BROKEN", what, p.stdout.decode("utf-8", "replace")[:300].replace("\n", " ")
        if program:
            red = []
            code, out = limited([sys.executable, "-I", os.path.join(HERE, "test/safety.py"), exe])
            if code:
                red.append("safety: " + "; ".join(sorted(set(re.findall(r"^FAIL: (.*?) \[", out, re.M)))[:3]))
            code, out = limited([sys.executable, "-I", os.path.join(HERE, "test/compare_gnu.py"), exe, "--seconds", "3", "--seed", "1", "--jobs", "2"])
            if code:
                red.append("comparison with GNU patch")
            for x in re.findall(r"in (/tmp/zpatch-\w+)/", out)[:1]:
                shutil.rmtree(x, ignore_errors=True)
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
