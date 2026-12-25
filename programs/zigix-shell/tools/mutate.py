#!/usr/bin/env python3
"""Break one rule at a time, run the tests, and say which of them noticed.

    python3 -I tools/mutate.py ZIG [--workers N] [--list] [id...]

Run on Linux. Works on copies in a temporary directory; this tree is only read. Each mutation
replaces a snippet that must occur exactly once. Its copy then runs the unit tests, the recorded
scripts, the editor's tests, the fuzzer (300 scripts a seed), and tools/pty-test.py for those
marked `pty`. One that does not compile is a mistake here, not a catch. Prints a Markdown table;
exit 1 if any survived or was invalid.
"""
import argparse, concurrent.futures, os, queue, re, resource, shutil, signal, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
E, S, P, A, J, G, D, X = "expand", "shell", "parser", "arith", "jobs", "pattern", "edit", "posix"
# id, what is wrong, file, snippet, replacement, PTY tests that must run
M = [
    ("errexit-tested", "set -e also in the condition of an if", S, "sh.opts.errexit and sh.tested == 0", "sh.opts.errexit", ""),
    ("errexit-off", "set -e does nothing", S, "sh.opts.errexit and sh.tested == 0", "sh.opts.errexit and sh.tested == 99", ""),
    ("nounset", "set -u does nothing", E, "if (sh.opts.nounset and p.op != .assign)", "if (sh.opts.nounset and p.op != .assign and p.name.len == 0)", ""),
    ("nounset-arith", "set -u ignored in arithmetic", E, "if (v == null and s.opts.nounset) {", "if (v == null and s.opts.nounset and s.opts.noglob) {", ""),
    ("noglob", "set -f does nothing", E, "if (magic and !s.sh.opts.noglob) {", "if (magic) {", ""),
    ("noclobber", "set -C does nothing", S, "if (sh.opts.noclobber) try", "if (sh.opts.noclobber and path.len == 0) try", ""),
    ("pipefail", "pipefail takes the first failure, not the last", J, "        var i = j.procs.len;\n        while (i > 0) {\n            i -= 1;", "        var i: usize = 0;\n        while (i < j.procs.len) {\n            defer i += 1;", ""),
    ("quoted-glob", "quoted text is a pattern", E, "try appendPattern(s.a, &pat, p.text, p.quoted);", "try appendPattern(s.a, &pat, p.text, p.quoted and p.text.len == 0);", ""),
    ("ifs-space", "white space and a separator make two fields", E, "if (!s.after_space) try s.end();", "try s.end();", ""),
    ("ifs-default", "a field ends at every space", E, "                if (s.present) {\n                    try s.end();\n                    s.after_space = true;\n                }", "                try s.end();", ""),
    ("glob-dot", "* matches a leading dot", E, "(name[0] == '.' and !l.dots)", "(name[0] == '.' and l.dots)", ""),
    ("glob-dir", "*/ names files too", E, "_ = g.sh.sys.stat(path, true) catch continue;", "_ = g.sh.sys.stat(path, true) catch {};", ""),
    ("for-status", "$? is lost at a for loop", S, "        if (list.items.len == 0) sh.status = 0;", "        sh.status = 0;", ""),
    ("trap-status", "a trap changes $?", S, "            try sh.runText(copy, 1, false);\n            sh.status = status;", "            try sh.runText(copy, 1, false);", ""),
    ("subshell-traps", "a subshell keeps the traps", S, "            if (t.len > 0) s.stale = true;", "            if (t.len > 1 << 20) s.stale = true;", ""),
    ("exit-trap-subshell", "a subshell runs the outer EXIT trap", S, "if (sh.exit_trap != null) sh.exit_trap_stale = true;", "if (sh.exit_trap != null) sh.exit_trap_stale = false;", ""),
    ("bg-stdin", "a background job reads the shell's input", S, "if (fd > 0) sh.moveFd(fd, 0);", "if (fd > 0) sh.sys.close(fd);", ""),
    ("command-tail", "a command replaces a shell that has a trap to run", S, "        if (sh.exit_trap != null and !sh.exit_trap_stale) return false;\n", "", ""),
    ("dquote-escape", "a backslash in double quotes escapes everything", P, "                        .dquote => n == '$' or n == '`' or n == '\"' or n == '\\\\',", "                        .dquote => true,", ""),
    ("heredoc-tabs", "<<- keeps the tabs", P, "            if (d.strip) while", "            if (d.strip and d.literal) while", ""),
    ("alias-bound", "aliases expand for ever", P, "const max_alias_expansions = 10_000;", "const max_alias_expansions = 1 << 60;", ""),
    ("fd-bound", "a number too large is a descriptor", P, "const fd = std.fmt.parseInt(i32, w[0].lit, 10) catch max_fd;", "const fd = std.fmt.parseInt(i32, w[0].lit, 10) catch 1;", ""),
    ("stack-guard", "no bound on recursion", "mem", "        if (used > g.budget) return error.TooDeep;", "        if (used > g.budget and g.budget == 0) return error.TooDeep;", ""),
    ("memory-bound", "no bound on memory", "mem", "            if (s.held + cap > s.limit) return null;\n", "", ""),
    ("arith-octal", "010 is ten", A, "                base = 8;", "                base = 10;", ""),
    ("arith-saturate", "a constant too large wraps", A, "v = v *| base +| d;", "v = v *% base +% d;", ""),
    ("arith-dead", "1 || x=2 assigns", A, "        if (e.dead > 0) return 0;\n        const text", "        const text", ""),
    ("pattern-negate", "[^x] is not negated", G, "const negate = p[i + 1] == '!' or p[i + 1] == '^';", "const negate = p[i + 1] == '!';", ""),
    ("pattern-range", "a range leaves out its end", G, "cp <= hi.cp.?) hit", "cp < hi.cp.?) hit", ""),
    ("pattern-backtrack", "* does not go back", G, "            const x = star orelse return false;", "            const x = star orelse return false;\n            if (i > resume_at + 1) return false;", ""),
    ("pattern-escape", "a quoted * matches anything", G, "                if (p[i] == '\\\\' and i + 1 < p.len) i += 1;", "                if (p[i] == '\\\\' and i + 1 < p.len and p[i + 1] != '*') i += 1;", ""),
    ("edit-wrap", "the cursor hangs at the margin", D, "        if (cols != 0 and end.col == cols) {", "        if (cols != 0 and end.col > cols) {", ""),
    ("edit-wide", "wide characters take one column", D, "                if (cols >= 2 and p.col + w > cols)", "                if (cols >= 2 and p.col + 1 > cols)", ""),
    ("edit-clear", "what was drawn before is not cleared", D, "\"\\r\\x1b[J\"", "\"\\r\"", ""),
    ("job-group", "jobs stay in the shell's process group", S, "            sh.sys.setpgid(self, g.*) catch {};\n", "", "suspend pipeline interrupt"),
    ("job-terminal", "a job does not get the terminal", S, "            if (kind == .foreground and sh.tty >= 0) sh.sys.tcsetpgrp(sh.tty, g.*) catch {};\n", "            if (kind == .foreground and sh.tty > 1 << 20) sh.sys.tcsetpgrp(sh.tty, g.*) catch {};\n", "suspend pipeline interrupt"),
    ("job-back", "the shell does not take the terminal back", J, "        sh.sys.tcsetpgrp(sh.tty, sh.pgrp) catch {};\n        // One", "        // One", "suspend interrupt"),
    ("job-modes", "a killed job's terminal modes stay", J, "if (stopped or signal != null) sh.sys.restoreTty(sh.tty)", "if (stopped) sh.sys.restoreTty(sh.tty)", "modes"),
    ("job-orphan", "wait for ever for a terminal nobody owns", J, "    if (sh.tty >= 0) for (0..16) |_| {\n        const owner = sh.sys.tcgetpgrp(sh.tty) catch {\n            sh.sys.close(sh.tty);\n            sh.tty = -1;\n            break;\n        };\n        if (owner == sh.sys.getpgrp()) break;\n        // The owner may be gone, having left the terminal to nobody.\n        if (owner <= 1) break;\n        sh.sys.kill(-owner, 0) catch |e| if (e == error.Srch) break;\n", "    if (sh.tty >= 0) while (true) {\n        const owner = sh.sys.tcgetpgrp(sh.tty) catch {\n            sh.sys.close(sh.tty);\n            sh.tty = -1;\n            break;\n        };\n        if (owner == sh.sys.getpgrp()) break;\n", "dead_owner"),
    ("job-exit", "exit leaves stopped jobs without a word", "startup", "if (!sh.jobctl or !jobs.anyStopped(sh)) return false;", "if (!sh.jobctl or !jobs.anyStopped(sh) or sh.jobctl) return false;", "exit_stopped"),
    ("job-interrupt", "a loop goes on after Ctrl-C", J, "            if (sh.jobctl) return error.Interrupted;\n", "", "interrupt"),
]


def source(tree, f):
    return os.path.join(tree, "src", f + ".zig")


def tame():
    """A mutant may use all the memory there is."""
    resource.setrlimit(resource.RLIMIT_AS, (8 << 30, 8 << 30))


def run(cmd, cwd, limit):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True, preexec_fn=tame)
    try:
        out = p.communicate(timeout=limit)[0]
        return out, p.returncode
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return p.communicate()[0], "timeout"


def test(zig, tree, tty):
    """The names of what failed, or None when it did not compile."""
    out, code = run([zig, "build", "-j2", "-Dfuzz=300", "--summary", "all"], tree, 300)
    if code != 0:
        return None, out
    out, code = run([zig, "build", "-j2", "-Dfuzz=300", "test", "--summary", "all"], tree, 300)
    red = sorted(set(re.findall(r"error: '([^']+)'", out)))
    red += ["script " + s for s in re.findall(r"(?m)^FAILED (.+?)(?::.*)?$", out)]
    if code == "timeout":
        red.append("time limit")
    elif code != 0 and not red:
        if "compilation errors" in out:
            return None, out
        red.append("zig build test")
    if tty:
        out, code = run([sys.executable, "-I", "tools/pty-test.py", "zig-out/bin/sh", *tty.split()], tree, 200)
        red += ["pty " + n for n in re.findall(r"(?m)^FAILED (\w+)", out)]
        if code == "timeout":
            red.append("pty time limit")
    return red, out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("zig")
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--list", action="store_true")
    ap.add_argument("ids", nargs="*")
    o = ap.parse_args()
    zig = os.path.abspath(o.zig)
    todo = []
    for id, what, f, old, new, tty in M:
        with open(source(HERE, f)) as h:
            n = h.read().count(old)
        if n != 1:
            sys.exit(f"{id}: the snippet occurs {n} times in {f}.zig")
        if not o.ids or id in o.ids:
            todo.append((id, what, f, old, new, tty))
    if o.list:
        print("\n".join(t[0] for t in todo))
        return 0
    bad = 0
    with tempfile.TemporaryDirectory(prefix="mutate-", dir=os.environ.get("TMPDIR")) as tmp:
        trees = queue.Queue()
        for i in range(o.workers):
            t = os.path.join(tmp, str(i))
            shutil.copytree(HERE, t, ignore=shutil.ignore_patterns(".zig-cache", "zig-out", "rel"))
            trees.put(t)

        def base(t):
            return test(zig, t, " ".join(sorted({x for m in todo for x in m[5].split()})))

        for r, out in [base(trees.queue[0])]:
            if r != []:
                sys.exit(f"the tests fail without any mutation: {r}\n{out[-3000:]}")

        def one(m):
            id, what, f, old, new, tty = m
            tree = trees.get()
            path = source(tree, f)
            with open(path) as h:
                good = h.read()
            try:
                with open(path, "w") as h:
                    h.write(good.replace(old, new))
                return m, test(zig, tree, tty)
            finally:
                with open(path, "w") as h:
                    h.write(good)
                trees.put(tree)

        print("| mutation | file | what is wrong | noticed by |\n|---|---|---|---|", flush=True)
        with concurrent.futures.ThreadPoolExecutor(o.workers) as ex:
            for m, (red, out) in ex.map(one, todo):
                if red is None:
                    said = "**does not compile** " + "; ".join(re.findall(r"error: (.*)", out)[:2])
                elif not red:
                    said = "**survived**"
                else:
                    said = ", ".join(red[:3]) + (f" and {len(red) - 3} more" if len(red) > 3 else "")
                bad += not red
                print(f"| `{m[0]}` | {m[2]}.zig | {m[1]} | {said} |", flush=True)
    print(f"\n{len(todo)} mutations, {len(todo) - bad} noticed")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
