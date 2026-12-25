#!/usr/bin/env python3
"""mutate_example.py ZIG WORKDIR: whether the comparison with zfirewall notices mistakes in
examples/xdp_rules.zig. Prints a table."""
import concurrent.futures as cf, os, shutil, subprocess, sys

zig, work = sys.argv[1], sys.argv[2]
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MUTATIONS = [
    ("tmp, 0x12)", "tmp, 0x02)"),
    ("tab.default(.in) == .accept", "tab.default(.in) == .drop"),
    ("b.jump32(reg, .le, p.last, inside)", "b.jump32(reg, .lt, p.last, inside)"),
    ("b.jump32(reg, .lt, p.first, below)", "b.jump32(reg, .le, p.first, below)"),
    ("if (s.negated) .never else .always", "if (s.negated) .always else .never"),
    ("if (s.negated) .always else .never", "if (s.negated) .never else .always"),
    ("if (side == .src) 8 else 24", "if (side == .src) 24 else 8"),
    ("if (side == .src) v4_src else v4_dst", "if (side == .src) v4_dst else v4_src"),
    ("if (m != -1) b", "if (false) b"),
    ("b.alu32(.lsh, tmp, 2);", ""),
    ("std.mem.nativeToBig(u16, 0x3fff)", "std.mem.nativeToBig(u16, 0x1fff)"),
    ("r.direction == .in and ", ""),
    ("r.iface.eql(o.interface)", "(r.iface.eql(o.interface) or !r.iface.isAny())"),
    ("if (tab.skipsIface(o.interface)) return b.ret(pass);", ""),
    ("(r.family == null or r.family == f)", "(r.family == null or r.family == f or r.family != f)"),
    ("b.mov32(icmp, 256)", "b.mov32(icmp, 0)"),
    ("&.{ 8, 13, 5, 9, 10 }", "&.{ 8, 13, 5, 9 }"),
    ("&.{ 8, 13, 5, 9, 10 }", "&.{ 8, 13, 5, 9, 10, 0 }"),
    ("[_]i32{ 0, 43, 44, 51, 60, 59 }", "[_]i32{ 43, 44, 51, 60, 59 }"),
    ("if (s.negated) {", "if (!s.negated) {"),
    ("if (always) return;", "if (always and o.all and !o.all) return;"),
]
text = open(os.path.join(here, "examples", "xdp_rules.zig")).read()


def run(n):
    d = os.path.join(work, f"x{n}")
    shutil.rmtree(d, ignore_errors=True)
    shutil.copytree(os.path.join(here, "examples"), d)
    new = text
    if n:
        old, by = MUTATIONS[n - 1]
        assert text.count(old) == 1, (old, text.count(old))
        new = text.replace(old, by)
    open(os.path.join(d, "xdp_rules.zig"), "w").write(new)
    fw = os.path.join(here, "..", "zfirewall", "src", "root.zig")
    r = subprocess.run([zig, "test", "-fllvm", "--dep", "zig_ebpf", "--dep", "zfirewall", f"-Mroot={d}/comparison.zig",
                        f"-Mzig_ebpf={here}/src/root.zig", f"-Mzfirewall={fw}", "--cache-dir", d + "/cache"], capture_output=True, text=True, cwd=d)
    shutil.rmtree(d)
    return "**nothing**" if r.returncode == 0 else "does not compile" if ": error: " in r.stderr else "the comparison"


os.makedirs(work, exist_ok=True)
assert run(0) == "**nothing**", "the comparison fails as it is"
with cf.ThreadPoolExecutor(4) as pool:
    results = list(pool.map(run, range(1, len(MUTATIONS) + 1)))
print("| Mutation in `examples/xdp_rules.zig` | Noticed by |\n|---|---|")
for (old, new), r in zip(MUTATIONS, results):
    print(f"| `{old}` -> `{new}` | {r} |")
