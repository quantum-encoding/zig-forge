#!/usr/bin/env python3
"""Run generated scripts in this shell, dash and bash --posix, and compare what they do.

    differential.py --shell SH --dash DASH --bash BASH [--count 5000] [--seed 1] [--jobs 8]

A script's result is its standard output, its exit status (every failure of the shell itself
counts as one value) and the files it leaves. Where dash and bash agree, the shell must agree with them;
where they differ, it must agree with one of them. The generator is deterministic: a seed
names a script, and `--show N` prints it.
"""
import argparse, concurrent.futures as cf, difflib, os, random, re, shutil, subprocess, sys, tempfile

ERRORS = re.compile(rb"<(1|2|127)>")
NAMES = ["a", "b", "c", "xy", "n1"]
FILES = ["f1", "f2.c", "g.c", ".hid", "d1/x", "d1/y.c", "a b", "[z]"]


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.depth = 0
        self.loops = 0
        self.vars = 0
        self.funcs = []

    def pick(self, *xs):
        return self.r.choice(xs)

    def chance(self, p):
        return self.r.random() < p

    # ---- words ----

    def lit(self):
        return self.pick("x", "foo", "a.c", "1", "0", "7", "ab", "-n", "x=y", "a:b", "%", "+", "z", "aXbXc", "12")

    def pattern(self):
        return self.pick("*", "?", "a*", "*c", "[ab]*", "[!a]", "*.c", "X*", "*X", "f?", "'*'", "\\*", "[[:digit:]]", "a|b"[0:1], "\"$a\"", "$b", "?*b", "[a-f]*", "''")

    def name(self):
        return self.r.choice(NAMES)

    def param(self, quoted):
        n = self.pick(self.name(), self.name(), self.name(), "1", "2", "#", "?", "@", "*")
        k = self.r.randrange(12)
        if k < 5:
            return "$" + n if self.chance(.5) else "${" + n + "}"
        if n in "@*#?":
            return "$" + n
        if k == 5:
            return "${#" + n + "}"
        if k in (6, 7):
            # A quoted pattern's inner quotes are where dash and bash read differently.
            op = self.pick("#", "##", "%", "%%")
            return "${" + n + op + self.pick("*X", "X*", "?", "a", "*b", "*.", ".*", "[a-c]", "*") + "}"
        op = self.pick("-", ":-", "+", ":+")
        if n in NAMES and self.chance(.25):
            op = self.pick("=", ":=")
        self.depth += 1
        w = self.word(in_dq=quoted, brace=True) if self.depth < 6 else "w"
        self.depth -= 1
        return "${" + n + op + w + "}"

    def arith(self, d=0):
        k = self.r.randrange(10)
        if d > 3 or k < 4:
            return self.pick("1", "2", "3", "0", "010", "0x1f", "$n1", "n1", "zz", "17")
        x, y = self.arith(d + 1), self.arith(d + 1)
        if k < 8:
            op = self.pick("+", "-", "*", "<", ">", "<=", ">=", "==", "!=", "&", "|", "^", "&&", "||")
            return f"{x} {op} {y}"
        if k == 8:
            return f"({x} {self.pick('/', '%')} {self.pick('3', '7', '-2')})"
        return self.pick(f"({x} ? {y} : 5)", f"!({x})", f"~({x})", f"-({x})", f"({x}) << {self.pick('1', '3')}", f"({x}) >> 1", f"(zz = {x})", f"(zz += {x})")

    def subst(self, quoted):
        self.depth += 1
        c = self.simple() if self.depth < 5 else "echo deep"
        self.depth -= 1
        if self.chance(.2) and "`" not in c and "\\" not in c and "$" not in c and "\n" not in c and '"' not in c:
            return "`" + c + "`"
        if "\n" in c or c.startswith("("):
            c += "\n"
            return "$( " + c + ")"
        return "$(" + c + ")"

    def dq(self):
        s = '"'
        for _ in range(self.r.randrange(4)):
            k = self.r.randrange(8)
            if k < 3:
                s += self.pick("a", " ", "  b", "'", "*", "x y", "\\\\", "\\$", "\\x", "~", "#")
            elif k < 6:
                s += self.param(True)
            elif k == 6:
                s += "$((" + self.arith() + "))"
            else:
                s += self.subst(True)
        return s + '"'

    def word(self, in_dq=False, brace=False):
        s = ""
        for _ in range(1 + self.r.randrange(3)):
            k = self.r.randrange(14)
            if k < 4:
                s += self.lit()
            elif k < 7:
                s += self.param(in_dq)
            elif k < 9 and not in_dq:
                s += self.dq()
            elif k == 9 and not in_dq:
                s += self.pick("'a b'", "'$a'", "''", "'\"'", "'\\'", "'*'")
            elif k == 10 and not in_dq:
                s += self.pick("\\ ", "\\$", "\\*", "\\a", "\\\\", "\\'")
            elif k == 11:
                s += "$((" + self.arith() + "))"
            elif k == 12 and self.depth < 4:
                s += self.subst(in_dq)
            elif k == 13 and not brace and not in_dq:
                s += self.pick("*", "*.c", "d1/*", "?1", "[fg]*", ".h*", "nomatch*")
            else:
                s += self.pick("a", "bc")
        return s

    def words(self, most=4):
        return " ".join(self.word() for _ in range(1 + self.r.randrange(most)))

    # ---- commands ----

    def simple(self):
        k = self.r.randrange(24)
        if k < 7:
            return "p " + self.words()
        if k < 10:
            return self.name() + "=" + self.word()
        if k == 10:
            return self.pick("true", "false", ":", "(exit 3)", "! true", "! false")
        if k == 11:
            return "set -- " + self.words()
        if k == 12:
            return "[ $# -gt 0 ] && shift"
        if k == 13:
            return self.name() + "=" + self.word() + " p " + self.words(2)
        if k == 14:
            return f"[ {self.dq()} {self.pick('=', '!=')} {self.dq()} ]"
        if k == 15:
            return "unset " + self.name()
        if k == 16:
            return "eval " + self.pick("'p \"$a\" $b'", "'a=1; p $a'", "\"p \\$b\"", "p '$b'")
        if k == 17:
            return "IFS=" + self.pick("X", "': '", "''", "' '", "'\n'", "Xa", "\" X\"") + "; p " + self.param(False) + self.param(False) + "; IFS=' \t\n'"
        if k == 18:
            n = " ".join(self.r.sample(NAMES, 1 + self.r.randrange(3)))
            tag, dash = self.pick("E", "'E'", "\\E"), self.pick("", "-")
            body = "".join(self.pick("\t", "", "") + self.pick("a b  c d", " x\\ y z ", "$a ${b-q}", "aXbXc", "'q' \"r\"", "$((1+2))", "\\$a \\\\ \\x") + "\n" for _ in range(1 + self.r.randrange(2)))
            how = self.pick(f"read {n}", f"read -r {n}", "cat")
            if self.chance(.3) and how != "cat":
                how = "IFS=" + self.pick("X", "' X'", "''") + " " + how
            return f"{how} <<{dash}{tag}\n{body}E\n" + (f"p {' '.join('"${' + x + '-}"' for x in n.split())}")
        if k == 19:
            return "p " + self.word() + " >" + self.pick("o1", "o2", "&1", "&2 2>&1", ">o1", "/dev/null") + self.pick("", "", "; cat o1 2>/dev/null")
        if k == 20:
            return "printf '%s,%d,%3s|%-4s|%x\\n' " + self.pick("a", '"$a"', "'x y'") + " " + self.pick("5", "-3", "010", "0x10") + " u v " + self.pick("255", "8")
        if k == 21 and self.funcs:
            return self.r.choice(self.funcs) + " " + self.words(2)
        if k == 22 and self.loops:
            return self.pick("break", "continue", "break 2", "continue 2") if self.loops > 1 else self.pick("break", "continue")
        if k == 23:
            return "OPTIND=1; while getopts ab:c o " + self.pick("-a -b x y", "-abfoo z", "-ca -- -b", "-b", "-x", "q -a", "-cb1 -a", "") + " 2>/dev/null; do p $o ${OPTARG-none} $OPTIND; done"
        return "p " + self.dq()

    def block(self, most=3):
        return "\n".join(self.command() for _ in range(1 + self.r.randrange(most)))

    def command(self):
        self.depth += 1
        try:
            if self.depth > 4:
                return self.simple()
            k = self.r.randrange(30)
            if k < 14:
                return self.simple()
            if k < 16:
                s = f"if {self.simple()}\nthen {self.block()}\n"
                if self.chance(.3):
                    s += f"elif {self.simple()}\nthen {self.block()}\n"
                if self.chance(.5):
                    s += f"else {self.block()}\n"
                return s + "fi"
            if k < 18:
                self.loops += 1
                s = f"for {self.name()} in {self.words()}; do\n{self.block()}\ndone"
                self.loops -= 1
                return s
            if k == 18:
                self.vars += 1
                v = f"i{self.vars}"
                self.loops += 1
                s = f"{v}=0\n{self.pick('while [ $' + v + ' -lt 3 ]', 'until [ $' + v + ' -ge 2 ]')}; do {v}=$(({v}+1))\n{self.block()}\ndone"
                self.loops -= 1
                return s
            if k < 21:
                s = f"case {self.word()} in\n"
                for _ in range(1 + self.r.randrange(3)):
                    ps = "|".join(self.pattern() for _ in range(1 + self.r.randrange(2)))
                    s += self.pick("", "(") + f"{ps}) {self.block(2)}\n;;\n"
                return s + "esac"
            if k == 21:
                loops, self.loops = self.loops, 0
                s = f"( {self.block()}\n)"
                self.loops = loops
                return s + self.pick("", " >o1", " | cat", " 2>/dev/null")
            if k == 22:
                return "{ " + self.block() + "\n}" + self.pick("", " >o2", " | cat")
            if k in (23, 24):
                f = f"fn{len(self.funcs)}"
                loops, self.loops = self.loops, 0
                outer, self.funcs = self.funcs, []
                s = f"{f}() {{\n{self.block()}\n{self.pick('', 'return 4', 'return')}\n}}"
                self.loops, self.funcs = loops, outer
                # Known only where it was surely defined.
                if self.depth == 1:
                    self.funcs.append(f)
                return s
            if k < 27:
                return self.simple1() + self.pick(" && ", " || ") + self.simple1()
            if k == 27:
                loops, self.loops = self.loops, 0
                s = self.simple1() + " | " + self.pick("cat", "{ cat; false; }", "wc -l | tr -d ' '", "while read -r l; do p \"$l\"; done")
                self.loops = loops
                return s
            if k == 28:
                return self.pick("set -f", "set +f", "set -e", "set +e", "set -u", "set +u")
            return "p $?"
        finally:
            self.depth -= 1

    def simple1(self):
        s = self.simple()
        return s if "\n" not in s and ";" not in s and "&&" not in s else "p one"

    def script(self):
        s = "p() { printf '<%s>' \"$@\"; echo; }\n"
        if self.chance(.1):
            s += "trap 'p bye $?' EXIT\n"
        if self.chance(.5):
            s += "a='x  y' b=aXbXc c= n1=4\nset -- one 'two  three' ''\n"
        for _ in range(3 + self.r.randrange(6)):
            s += self.command() + "\np \"$?\"\n"
        return s + 'p "$a" "${b-unset}" "$c" "$#"\n'


def run(argv, script):
    d = tempfile.mkdtemp(prefix="diff-")
    try:
        w = os.path.join(d, "w")
        os.makedirs(os.path.join(w, "d1"))
        for f in FILES:
            open(os.path.join(w, f), "w").close()
        path = os.path.join(d, "s")
        with open(path, "w") as f:
            f.write(script)
        env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": "/home/u"}
        try:
            p = subprocess.run(argv + [path], cwd=w, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        except subprocess.TimeoutExpired:
            return ("timeout", b"", ())
        left = []
        for root, _, names in os.walk(w):
            for n in sorted(names):
                with open(os.path.join(root, n), "rb") as f:
                    left.append((os.path.relpath(os.path.join(root, n), w), f.read().replace(path.encode(), b"SCRIPT")))
        status = "crash" if p.returncode in (-6, -11, 134, 139) else p.returncode
        return (status, p.stdout, tuple(sorted(left)), p.stderr)
    finally:
        shutil.rmtree(d, ignore_errors=True)


def same(x, y):
    if x[0] == "crash" or x[0] == "timeout" or y[0] == "timeout":
        return x[0] == y[0]
    if x[:3] == y[:3]:
        return True
    # A shell's own errors have the status it likes: dash 2, bash 1 or 127.
    if x[3] == b"" or y[3] == b"" or not (x[0] == y[0] or x[0] in (1, 2, 127) and y[0] in (1, 2, 127)):
        return False
    return ERRORS.sub(b"<E>", repr(x[1:3]).encode()) == ERRORS.sub(b"<E>", repr(y[1:3]).encode())


def one(job):
    seed, shells = job
    s = Gen(seed).script()
    ours, dash, bash = (run(a, s) for a in shells)
    if "timeout" in (dash[0], bash[0]):
        return seed, "endless", ours[0] != "crash", ours[0]
    if same(dash, bash):
        return seed, "agree", same(ours, dash), ours[0]
    return seed, "differ", same(ours, dash) or same(ours, bash), ours[0]


def goldens(o, shells):
    """Records of `=== seed status`, script, `--- stdout`, output; only for scripts whose
    whole result is their output, and in which no shell complained."""
    n = 0
    with open(o.goldens, "w") as f:
        f.write(f"dash 0.5.13.6 and bash 5.3.20 --posix; tools/differential.py --goldens, seeds from {o.seed}\n")
        for seed in range(o.seed, o.seed + 100 * o.count):
            s = Gen(seed).script()
            if len(s) > 1500 or "2>" in s or ">&2" in s:
                continue
            dash, bash = run(shells[1], s), run(shells[2], s)
            if dash != bash or dash[0] == "timeout" or dash[3] or any(y[1] for y in dash[2]) or b"\n===" in dash[1] or b"\n---" in dash[1]:
                continue
            if not dash[1].isascii() or b"\r" in dash[1] or b"\0" in dash[1]:
                continue
            f.write(f"=== {seed} {dash[0]}\n{s}--- stdout\n{dash[1].decode()}")
            n += 1
            if n == o.count:
                break
    print(n, "goldens")
    return 0


def record(o, shells):
    text = open(o.record).read()
    head, *blocks = re.split(r"(?m)^=== ", text)
    differ = 0
    out = head
    for b in blocks:
        title, script = b.split("\n", 1)
        name = re.sub(r" \d+$", "", title)
        script = re.split(r"(?m)^--- stdout\n", script)[0]
        dash, bash = run(shells[1], script), run(shells[2], script)
        if dash[:2] != bash[:2]:
            differ += 1
            print(f"##### {name}: dash {dash[0]}, bash {bash[0]}", *difflib.unified_diff(dash[1].decode().split("\n"), bash[1].decode().split("\n"), "dash", "bash", lineterm="", n=1), dash[3].decode(), bash[3].decode(), sep="\n")
            continue
        out += f"=== {name} {dash[0]}\n{script}--- stdout\n{dash[1].decode()}"
    if differ:
        print(f"{differ} scripts have two answers; nothing written")
        return 1
    with open(o.record, "w") as f:
        f.write(out)
    print(len(blocks), "recorded")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shell", required=True)
    ap.add_argument("--dash", required=True)
    ap.add_argument("--bash", required=True)
    ap.add_argument("--count", type=int, default=5000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--show", type=int)
    ap.add_argument("--record", help="run the scripts in this file again and write down their results")
    ap.add_argument("--goldens", help="write the scripts dash and bash agree on, with their results, to this file")
    o = ap.parse_args()
    shells = [[os.path.abspath(o.shell)], [os.path.abspath(o.dash)], [o.bash, "--posix"]]
    if o.show is not None:
        s = Gen(o.show).script()
        print(s)
        for n, a in zip(("ours", "dash", "bash"), shells):
            x = run(a, s)
            print(f"==== {n}: {x[0]}\n{x[1].decode(errors='replace')}{x[2] and [y for y in x[2] if y[1]]}\n{x[3].decode(errors='replace') if len(x) > 3 else ''}")
        return 0
    if o.record:
        return record(o, shells)
    if o.goldens:
        return goldens(o, shells)
    n = {"agree": [0, 0], "differ": [0, 0], "endless": [0, 0]}
    bad = []
    with cf.ProcessPoolExecutor(o.jobs) as ex:
        for seed, kind, ok, status in ex.map(one, ((i, shells) for i in range(o.seed, o.seed + o.count)), chunksize=8):
            n[kind][0] += 1
            n[kind][1] += ok
            if not ok:
                bad.append((seed, kind, status))
    print(f"{o.count} scripts from seed {o.seed}")
    print(f"dash and bash agree: {n['agree'][0]}, this shell the same in {n['agree'][1]}")
    print(f"dash and bash differ: {n['differ'][0]}, this shell like one of them in {n['differ'][1]}")
    if n["endless"][0]:
        print(f"not compared, for dash or bash did not end: {n['endless'][0]}")
    for b in bad[:60]:
        print("  seed", *b)
    return 1 if any(b[1] != "differ" for b in bad) else 0


if __name__ == "__main__":
    sys.exit(main())
