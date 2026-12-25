#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <work-dir> [mutation-id ...]

Run from anywhere. Each worker owns a private copy of this program (and the siblings its build
reads) under <work-dir>, so the tree you edit is never touched. Each mutation replaces one exact
snippet (it must occur exactly once), runs `zig build test`, and records the tests that failed.
A mutation that does not compile is an error in the list, not a catch. Prints a Markdown table
for MUTATIONS.md; exit 1 if any mutation left the suite green or did not compile.
"""
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROGRAMS = os.path.dirname(HERE)
SIBLINGS = ["zfont", "zraster", "zig_tui"]
WORKERS = 4

B, S, I = "src/bidi.zig", "src/segment.zig", "src/script.zig"
MUTATIONS = [
    # ---- bidi ----
    ("bidi-depth", B, "one embedding level too few", "pub const max_depth = 125;", "pub const max_depth = 124;"),
    ("bidi-fsi", B, "FSI with no strong character is RTL", "firstStrong(classes, matching, i + 1, true) orelse 0)", "firstStrong(classes, matching, i + 1, true) orelse 1)"),
    ("bidi-overflow", B, "a PDI inside an overflowed isolate closes a valid one", "                if (overflow_isolates > 0) {\n                    overflow_isolates -= 1;\n                } else if (valid", "                if (valid"),
    ("bidi-w1", B, "marks are neutral, not like the character before", "w[i] = if (isIsolateInitiator(prev) or prev == .pdi) .on else prev;", "w[i] = .on;"),
    ("bidi-w2", B, "W2 dropped", ".en => if (strong == .al) {\n                w[i] = .an;", ".en => if (strong == .al) {\n                w[i] = .en;"),
    ("bidi-w4", B, "ES joins Arabic numbers", "(a == .an and c == .cs)", "(a == .an)"),
    ("bidi-w5", B, "terminators only before numbers", "const en = (k > 0 and w[s[k - 1]] == .en) or ", "const en = "),
    ("bidi-w7", B, "W7 dropped", ".en => if (strong == .l) {\n                w[i] = .l;", ".en => if (strong == .l) {\n                w[i] = .en;"),
    ("bidi-n0-stack", B, "the bracket stack holds 62", "var stack: [63]struct", "var stack: [62]struct"),
    ("bidi-n0-canon", B, "U+232A does not close U+3008", "0x232A => 0x3009,", "0x232A => 0x232A,"),
    ("bidi-n0-nsm", B, "marks after a bracket do not follow it", "if (classes[i] != .nsm) break;", "if (classes[i] != .bn) break;"),
    ("bidi-n0-context", B, "N0c ignores the context before", "(if (before != embedding) before else embedding)", "embedding"),
    ("bidi-x10", B, "sos ignores the run before", ".sos = dirOf(@max(level, before)),", ".sos = dirOf(level + (before & 0)),"),
    ("bidi-link", B, "isolating runs are not joined", "        run.next = next;\n        runs[next].continues = true;", "        if (next < ri) runs[next].continues = true;"),
    ("bidi-l1", B, "trailing white space keeps its level", ".ws, .fsi, .lri, .rli, .pdi => if (trailing) {", ".ws, .fsi, .lri, .rli, .pdi => if (trailing and para > 1) {"),
    ("bidi-l2", B, "runs at the lowest odd level are not reversed", "    while (level >= lowest_odd and level > 0) : (level -= 1) {\n        var i: usize = 0;\n        while (i < order.len)", "    while (level > lowest_odd and level > 0) : (level -= 1) {\n        var i: usize = 0;\n        while (i < order.len)"),
    # ---- boundaries ----
    ("gb9c", S, "conjuncts are cut", "if (s.linked and p.incb", "if (s.linked and s.ri_odd and p.incb"),
    ("gb11", S, "emoji ZWJ sequences are cut", "if (s.pict == .joined and p.pict) return false;", "if (s.pict == .joined and p.pict) return true;"),
    ("gb12", S, "three flags join", "s.ri_odd = g == .regional_indicator and !s.ri_odd;", "s.ri_odd = g == .regional_indicator;"),
    ("wb4", S, "marks break words", "!ignored(b) and // WB4", "(!ignored(b) or b == .format) and // WB4"),
    ("wb6", S, "WB6 does not look ahead", "if (midLetter(b) and letter(self.ahead(i + 1))) return false;", "if (midLetter(b)) return false;"),
    ("wb7c", S, "WB7c takes any letter", "before == .hebrew_letter) return false; // WB7c", "before == .aletter) return false; // WB7c"),
    ("wb12", S, "WB12 dropped", "if (midNum(b) and self.ahead(i + 1) == .numeric) return false;", "if (midNum(b) and self.ahead(i + 1) == .katakana) return false;"),
    ("lb8a", S, "a break after ZWJ", "if (a.zwj_last) return true;", "if (a.zwj_last and a.wide) return true;"),
    ("lb15a", S, "LB15a at any quote", "s.opening_quote = it.quote(pi) and (", "s.opening_quote = it.quote(pi) and (true or "),
    ("lb15b", S, "LB15b dropped", "if (b.quote(pf)) {", "if (b.quote(pf) and b.dotted) {"),
    ("lb15c", S, "LB15c dropped", "if (c.class == .nu) return false;", "if (c.class == .zw) return false;"),
    ("lb19a", S, "East Asian quotes glue", "if (!a.wide) return true;\n", "if (!a.wide or a.wide) return true;\n"),
    ("lb20a", S, "word-initial hyphens break", ".bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl => return true,", ".bk, .cr, .lf, .nl, .zw, .cb, .gl => return true,"),
    ("lb21a", S, "LB21a joins Hebrew too", "(x == .hy or x == .hh) and y != .hl)", "(x == .hy or x == .hh))"),
    ("lb25", S, "brackets end a number", ".cl, .cp => if (s.number == .digits) .closed else .no,", ".cl, .cp => .no,"),
    ("lb28a", S, "LB28a's lookahead dropped", "if (c.class == .vf) return true;", "if (c.class == .zw) return true;"),
    ("lb30", S, "LB30 for wide brackets", "y == .op and !b.wide) return true;", "y == .op) return true;"),
    ("lb30a", S, "flags break anywhere", "if (x == .ri and y == .ri and s.ri_odd)", "if (x == .ri and y == .ri and !s.ri_odd)"),
    # ---- scripts ----
    ("script-bracket", I, "a closing bracket stays where it is", "if (!candidates.isSet(@intFromEnum(s))) break;", "if (!candidates.isSet(@intFromEnum(s))) continue;"),
    ("script-mark", I, "a mark can start a run", "if (i > start and extends(cp)) continue;", "if (i > start and extends(cp) and sc == .zyyy) continue;"),
    ("script-ext", I, "Script_Extensions ignored", "if (ext.len > 0) {\n", "if (ext.len > 200) {\n"),
]


def limited(cmd, cwd, seconds):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        return p.communicate(timeout=seconds)[0], p.returncode
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "error: 'the suite' failed (hangs)", 1


def copy_tree(work, n):
    # A new directory (and cache) per run: some machines refuse to replace existing cache entries.
    root = os.path.join(work, f"w-{os.getpid()}-{n}")
    for d in [os.path.basename(HERE)] + SIBLINGS:
        shutil.copytree(os.path.join(PROGRAMS, d), os.path.join(root, d),
                        ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    return os.path.join(root, os.path.basename(HERE))


def main():
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), set(sys.argv[3:])
    todo = [m for m in MUTATIONS if not only or m[0] in only]
    bad = 0
    for mid, path, _, find, _ in todo:
        n = open(os.path.join(HERE, path), encoding="utf-8").read().count(find)
        if n != 1:
            print(f"{mid}: snippet occurs {n} times in {path}", file=sys.stderr)
            bad += 1
    if bad:
        sys.exit("fix the snippets first")
    jobs, rows, lock = queue.Queue(), {}, threading.Lock()
    for m in todo:
        jobs.put(m)

    def worker(n):
        tree = copy_tree(work, n)
        cmd = [zig, "build", "test", "-j1", "--cache-dir", os.path.join(work, f"cache-{os.getpid()}-{n}")]
        out, rc = limited(cmd, tree, 600)
        if rc != 0:
            print(out[-3000:], file=sys.stderr)
            rows["not green before mutating"] = None
            return
        while True:
            try:
                mid, path, _, find, repl = jobs.get_nowait()
            except queue.Empty:
                return
            full = os.path.join(tree, path)
            src = open(full, encoding="utf-8").read()
            open(full, "w", encoding="utf-8").write(src.replace(find, repl))
            out, rc = limited(cmd, tree, 600)
            open(full, "w", encoding="utf-8").write(src)
            tests = sorted({t.split("test.", 1)[-1] for t in re.findall(r"error: '([^']+)' (?:failed|terminated)", out)})
            invalid = rc != 0 and not tests
            with lock:
                rows[mid] = "**invalid**" if invalid else "red" if rc else "**survived**", tests
                print(f"{mid}: {rows[mid][0]} ({len(tests)})", file=sys.stderr, flush=True)
                if invalid:
                    print(out[-1500:], file=sys.stderr)

    threads = [threading.Thread(target=worker, args=(n,)) for n in range(min(WORKERS, len(todo)))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    ok = "not green before mutating" not in rows
    for mid, path, what, _, _ in todo:
        res, tests = rows.get(mid, ("**not run**", []))
        ok &= res == "red"
        shown = "; ".join(tests[:3]) + (f"; and {len(tests) - 3} more" if len(tests) > 3 else "")
        print(f"| `{mid}`: {what} | `{path}` | {res} | {len(tests)}: {shown or '-'} |")
    sys.exit(0 if ok else 1)


main()
