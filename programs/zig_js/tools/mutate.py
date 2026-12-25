#!/usr/bin/env python3
"""Break one rule at a time and check that a test notices.

    python3 -I tools/mutate.py <zig> <test262 dir> [name ...]

Each mutation edits one snippet, runs `zig build test`, then (if that stays green) the
test262 files named with it, and restores the source. The tree must be clean. Prints a
Markdown table for MUTATIONS.md; exits 1 if a mutation survives or does not compile.
"""
import os, resource, signal, subprocess, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(here)
zig, t262, only = sys.argv[1], sys.argv[2], sys.argv[3:]

def limits():
    # A mutant may remove the engine's own limits; the operating system's still hold.
    resource.setrlimit(resource.RLIMIT_AS, (12 << 30, 12 << 30))
    os.setsid()


def run(cmd, seconds):
    """(exit status, output); a mutant that never ends is killed with its children."""
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", preexec_fn=limits)
    try:
        out, _ = p.communicate(timeout=seconds)
        return p.returncode, out
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return None, p.communicate()[0]
    except BaseException:
        os.killpg(p.pid, signal.SIGKILL)
        raise


# name, file, old text, new text, what it breaks, test262 prefixes
M = [
    ("fuel", "src/runtime.zig", "            if (left.* < need) {", "            if (false and left.* < need) {", "the instruction budget never runs out", []),
    ("memory-limit", "src/heap.zig", "        if (len > h.limit or h.bytes > h.limit - len) return null;", "        if (h.bytes > 2 << 30) return null;", "the memory limit is 2 GiB whatever the host asked for", []),
    ("native-stack", "src/runtime.zig", "        if (@frameAddress() < rt.native_limit) return rt.stackOverflow();", "        _ = rt;", "native recursion is unchecked", []),
    ("frames", "src/vm.zig", "rt.nframes == rt.frames.len or rt.stack.len - rt.sp < need", "rt.stack.len - rt.sp < need", "no limit on nested calls", []),
    ("sp-restore", "src/vm.zig", "            errdefer rt.sp = sp;\n            try pushCall(rt, f, this, args);", "            errdefer rt.sp = sp - 1;\n            try pushCall(rt, f, this, args);", "a throwing nested call corrupts the stack", ["built-ins/Array/prototype/map/"]),
    ("cut", "src/vm.zig", "            .cut => rt.sp = f.base + f.locals + f.code.nlocals + f.code.readU32(arg),", "            .cut => {},", "operands survive a generator return", []),
    ("temps", "src/heap.zig", "        for (h.temps.items) |c| h.visit(c);\n", "", "values only native code holds are collected", []),
    ("weak-value", "src/trace.zig", "            if (m.data.weak_map.map.get(c)) |x| h.visitValue(x);", "            _ = m.data.weak_map.map.get(c);", "WeakMap values die while their key lives", ["built-ins/WeakMap/"]),
    ("tdz", "src/compiler.zig", "(use.captured or use.pos < x.init_pos or s.kind == .switch_block)) x.needs_tdz = true;", "(false and use.captured)) x.needs_tdz = true;", "uninitialized bindings read as undefined", ["language/statements/let/"]),
    ("redeclare", "src/parser.zig", "                    if (!both_functions) return p.redeclared(name, pos);", "                    _ = both_functions;", "let may be declared twice", ["language/block-scope/syntax/redeclaration/"]),
    ("strict-directive", "src/parser.zig", "                p.lx.strict = true;\n            }\n        }\n        f.kind.strict", "            }\n        }\n        f.kind.strict", "'use strict' in a function is ignored for its parameters", ["language/function-code/", "language/statements/function/"]),
    ("proxy-get", "src/builtins/proxy.zig", "!try rt.sameValue(r, c.value)) return broken(rt, \"get\", k);", "false) return broken(rt, \"get\", k);", "proxy get invariant unchecked", ["built-ins/Proxy/get/"]),
    ("iter-close", "src/vm.zig", "                if (!done) try closeIterator(rt, top(rt, 2).object);", "                _ = done;", "break does not close an iterator", ["language/statements/for-of/"]),
    ("private-brand", "src/vm.zig", "    if (cur != null) return twice(rt, s);", "", "private fields can be added twice", ["language/statements/class/elements/"]),
    ("regexp-empty", "src/regexp.zig", "                    if (pos == m.regs[c.pos_reg] and m.regs[c.reg] > c.min) break :blk false;", "                    _ = c;", "empty loop iterations repeat", []),
    ("regexp-atomic", "src/regexp.zig", "if (e == .restore) {\n                            m.stack.items[w] = e;", "if (e == .restore or w >= mark) {\n                            m.stack.items[w] = e;", "lookahead can be re-entered by backtracking", []),
    ("number-round", "src/number.zig", "        const up = d.digits[k] >= '5';", "        const up = d.digits[k] > '5';", "toFixed rounds halves down", ["built-ins/Number/prototype/toFixed/"]),
    ("array-length", "src/object.zig", "                    if (!o.flags.length_writable) return false;", "", "elements can pass a read-only length", ["built-ins/Array/length/", "built-ins/Object/defineProperty/"]),
    ("verify", "src/bytecode.zig", "            } else if (s.depths[pc] != depth) return error.BadBytecode;", "            }", "the verifier accepts inconsistent stack depths", []),
    ("job-order", "src/runtime.zig", "        const j = rt.jobs.items[rt.jobs_head];", "        std.mem.swap(Job, &rt.jobs.items[rt.jobs_head], &rt.jobs.items[rt.jobs.items.len - 1]);\n        const j = rt.jobs.items[rt.jobs_head];", "promise jobs run last-in first-out", ["built-ins/Promise/"]),
]

if subprocess.run(["git", "diff", "--quiet", "--", "."]).returncode:
    sys.exit("the tree has uncommitted changes")
bad = 0
print("| mutation | file | result | noticed by |\n|---|---|---|---|")
for name, path, old, new, what, tests in M:
    if only and name not in only:
        continue
    src = open(path).read()
    if src.count(old) != 1:
        print("| `%s` | `%s` | **snippet found %d times** | |" % (name, path, src.count(old)))
        bad += 1
        continue
    try:
        open(path, "w").write(src.replace(old, new))
        # Compile first, so a hang can only be the mutant's tests.
        rc, log = run([zig, "build", "worker", "-j2", "-Dllvm=false"], 600)
        if rc != 0:
            result, by = "**did not compile**", (log.split("error: ") + [""])[1].split("\n")[0]
        else:
            rc, log = run([zig, "build", "test", "-j2", "-Dllvm=false"], 240)
            if rc is None:
                result, by = "red", "unit: a test never ended"
            elif rc:
                reds = [l.split("'")[1].replace("tests.test.", "") for l in log.splitlines() if l.startswith("error: '")]
                result, by = "red", "unit: " + ("; ".join(reds) or "test process crashed")
            else:
                result, by = "**survived**", ""
                if tests:
                    rc, log = run([sys.executable, "-I", "tools/test262.py", t262, "zig-out/bin/test262-worker", "--jobs", "2"] + tests, 1200)
                    fails = int(log.split("fail ")[1].split()[0]) if "fail " in log else -1
                    if fails < 0:
                        result, by = "**no test262 summary**", log[-80:].replace("\n", " ")
                    elif fails:
                        result, by = "red", "test262: %d files under %s" % (fails, ", ".join(tests))
        bad += result != "red"
    finally:
        open(path, "w").write(src)
    print("| `%s`: %s | `%s` | %s | %s |" % (name, what, path, result, by), flush=True)
sys.exit(1 if bad else 0)
