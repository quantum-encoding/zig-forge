#!/usr/bin/env python3
"""Break one rule at a time and check that a test notices.

    python3 -I tools/mutate.py <zig> <test262 dir> [name ...]

Each mutation edits one snippet, runs `zig build test`, then (if that stays green) the
test262 files named with it, and restores the source. The tree must be clean. Prints a
Markdown table for MUTATIONS.md; exits 1 if a mutation survives or does not compile.
"""
import os, subprocess, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(here)
zig, t262, only = sys.argv[1], sys.argv[2], sys.argv[3:]

# name, file, old text, new text, what it breaks, test262 prefixes
M = [
    ("fuel", "src/runtime.zig", "            if (left.* < need) {", "            if (false and left.* < need) {", "the instruction budget never runs out", []),
    ("memory-limit", "src/heap.zig", "        if (len > h.limit or h.bytes > h.limit - len) return null;", "", "allocation ignores the memory limit", []),
    ("native-stack", "src/runtime.zig", "        if (@frameAddress() < rt.native_limit) return rt.stackOverflow();", "        _ = rt;", "native recursion is unchecked", []),
    ("frames", "src/vm.zig", "rt.nframes == rt.frames.len or rt.stack.len - rt.sp < need", "rt.stack.len - rt.sp < need", "no limit on nested calls", []),
    ("sp-restore", "src/vm.zig", "            errdefer rt.sp = sp;\n            try pushCall(rt, f, this, args);", "            errdefer rt.sp = sp - 1;\n            try pushCall(rt, f, this, args);", "a throwing nested call corrupts the stack", ["built-ins/Array/prototype/map/"]),
    ("cut", "src/vm.zig", "            .cut => rt.sp = f.base", "            .cut => if (false) {} else rt.sp = @max(rt.sp, f.base", "operands survive a generator return", []),
    ("temps", "src/heap.zig", "        h.temps.appendAssumeCapacity(&p.cell);\n        return p;", "        return p;", "new cells are not rooted", []),
    ("weak-value", "src/trace.zig", "            if (m.data.weak_map.map.get(c)) |x| h.visitValue(x);", "            _ = m;", "WeakMap values die while their key lives", ["built-ins/WeakMap/"]),
    ("tdz", "src/compiler.zig", "(use.captured or use.pos < x.init_pos or s.kind == .switch_block)) x.needs_tdz = true;", "(false and use.captured)) x.needs_tdz = true;", "uninitialized bindings read as undefined", ["language/statements/let/"]),
    ("redeclare", "src/parser.zig", "                    if (!both_functions) return p.redeclared(name, pos);", "                    _ = both_functions;", "let may be declared twice", ["language/block-scope/syntax/redeclaration/"]),
    ("strict-directive", "src/parser.zig", "                p.lx.strict = true;\n            }\n        }\n        f.kind.strict", "            }\n        }\n        f.kind.strict", "'use strict' in a function is ignored for its parameters", ["language/function-code/", "language/statements/function/"]),
    ("proxy-get", "src/builtins/proxy.zig", "!try rt.sameValue(r, c.value)) return broken(rt, \"get\", k);", "false) return broken(rt, \"get\", k);", "proxy get invariant unchecked", ["built-ins/Proxy/get/"]),
    ("iter-close", "src/vm.zig", "                if (!done) try closeIterator(rt, top(rt, 2).object);", "                _ = done;", "break does not close an iterator", ["language/statements/for-of/"]),
    ("private-brand", "src/vm.zig", "    if (cur != null) return twice(rt, s);", "", "private fields can be added twice", ["language/statements/class/elements/"]),
    ("regexp-empty", "src/regexp.zig", "                    if (pos == m.regs[c.pos_reg] and m.regs[c.reg] > c.min) break :blk false;", "                    _ = c;", "empty loop iterations repeat", []),
    ("regexp-atomic", "src/regexp.zig", "if (e == .restore) {\n                            m.stack.items[w] = e;", "if (e != .run) {\n                            m.stack.items[w] = e;", "lookahead can be re-entered by backtracking", ["built-ins/RegExp/"]),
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
        b = subprocess.run([zig, "build", "test", "worker", "-j2", "-Dllvm=false"], capture_output=True, text=True, timeout=900)
        log = b.stderr
        if "compilation errors" in log or ": error: " in log and "' failed" not in log:
            result, by = "**did not compile**", log.split("error: ")[1].split("\n")[0]
            bad += 1
        elif b.returncode:
            reds = [l.split("'")[1].replace("tests.test.", "") for l in log.splitlines() if l.startswith("error: '")]
            result, by = "red", "unit: " + ("; ".join(reds) or "test process crashed")
        else:
            result, by = "**survived**", ""
            if tests:
                r = subprocess.run([sys.executable, "-I", "tools/test262.py", t262, "zig-out/bin/test262-worker", "--jobs", "2"] + tests, capture_output=True, text=True)
                line = r.stdout.splitlines()[0]
                fails = int(line.split("fail ")[1].split()[0])
                if fails:
                    result, by = "red", "test262: %d files under %s" % (fails, ", ".join(tests))
            bad += result != "red"
    finally:
        open(path, "w").write(src)
    print("| `%s`: %s | `%s` | %s | %s |" % (name, what, path, result, by), flush=True)
sys.exit(1 if bad else 0)
