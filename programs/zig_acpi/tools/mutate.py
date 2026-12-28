#!/usr/bin/env python3
"""Break one rule at a time and see which test notices.

    python3 -I tools/mutate.py [-j N] ZIG [id ...]   # from programs/zig_acpi

Works on a copy in $TMPDIR (with its build cache, left there), so the tree is never
touched. Each mutation replaces one snippet
that must occur exactly once, runs the suite named with it (`zig build test-<suite>`), and must
turn at least one test red. A mutation that does not compile is an error of this list, not a
catch. Prints the table for MUTATIONS.md; exit 1 if any survived or did not compile.
"""
import os, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
M = [
    # id, what is broken, file, find, replace, suite
    ("checksum", "a table with a wrong checksum is taken", "table.zig", "if (sum != 0) return error.BadChecksum;", "", "load"),
    ("signature", "any table is taken for bytecode", "table.zig", "} else return error.NotBytecode;", "}", "load"),
    ("table-short", "a table may be shorter than its header", "table.zig", "if (len < HEADER) return error.BadLength;", "if (len < 9) return error.BadLength;", "load"),
    ("table-long", "a table may be longer than its bytes", "table.zig", "if (len > bytes.len) return error.Truncated;", "if (len > bytes.len + 1) return error.Truncated;", "load"),
    ("read-end", "a number may lie past the end", "code.zig", "if (n > r.end - r.at) return error.Truncated;", "if (n > r.code.len - r.at) return error.Truncated;", "hostile load"),
    ("package-end", "a length may reach past what it lies in", "code.zig", "if (n > r.end - start) return error.Truncated;", "", "hostile"),
    ("package-back", "a length may end before itself", "code.zig", "if (start + n < r.at) return error.BadLength;", "", "hostile"),
    ("search-up", "a plain name is not looked for upwards", "namespace.zig", "if (name.isSimple()) {", "if (name.isSimple() and from.parent == null) {", "load"),
    ("search-path", "a name with a path is looked for upwards", "code.zig", "return !n.from_root and n.up == 0 and n.count() == 1;", "return !n.from_root and n.count() == 1;", "load"),
    ("twice", "a name may be given twice", "namespace.zig", "if (s.child(parent, name) != null) return error.Exists;", "", "load"),
    ("limit-names", "names without end", "namespace.zig", "if (s.count >= s.limit) return error.TooMany;", "", "hostile"),
    ("limit-depth", "depth without end", "interpreter.zig", "if (i.frames.items.len >= i.limits.depth) return error.TooDeep;", "", "hostile"),
    ("limit-steps", "steps without end", "interpreter.zig", "if (i.steps +| i.space.looked / 16 > i.limits.steps) return error.TooLong;", "", "hostile"),
    ("limit-search", "searching costs nothing", "interpreter.zig", "i.steps +| i.space.looked / 16 >", "i.steps >", "hostile"),
    ("limit-buffer", "a big buffer costs nothing", "interpreter.zig", "i.steps += says / 64;", "", "hostile"),
    ("limit-package", "a big package costs nothing", "interpreter.zig", "i.steps += says / 4;", "", "hostile"),
    ("limit-memory", "memory without end", "memory.zig", "return new <= old or new - old <= m.limit - m.used;", "return new <= old or m.limit != 1;", "hostile"),
    ("width-any", "any table says how wide numbers are", "interpreter.zig", "if (std.mem.eql(u8, &t.signature, \"DSDT\")) i.wide", "i.wide", "load"),
    ("width-cut", "numbers of 32 bits are not cut", "interpreter.zig", "return if (i.wide) x else x & 0xFFFF_FFFF;", "return if (i.wide) x else x;", "load"),
    ("else-taken", "the Else of a taken If runs, too", "interpreter.zig", "if (was.skip_else) _ = try i.otherwise();", "", "load"),
    ("part-outside", "a part may lie outside its buffer", "interpreter.zig", "if (len == 0 or at > all or len > all - at) return error.OutOfRange;", "if (len > all +| at) return error.OutOfRange;", "load"),
    ("extra-elements", "elements past the end of a package are kept", "interpreter.zig", "if (n < items.len) items[n] = v else v.drop(i.gpa);", "if (n < items.len) items[n] = v;", "hostile"),
    ("leave-out", "after a broken term nothing is loaded", "interpreter.zig", "if (outermost) next = if (p.sized) i.r.end else if (whole) i.r.at else p.outer_end;", "if (outermost) next = if (whole) i.r.at else p.outer_end;", "load"),
]


def main():
    args = sys.argv[1:]
    if args[0] == "-j":  # N workers, each with a copy and a cache of its own
        n, zig = int(args[1]), args[2]
        names = args[3:] or [m[0] for m in M]
        print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)
        workers = [subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), zig] + names[i::n], stdout=subprocess.PIPE, text=True) for i in range(n) if names[i::n]]
        rows = [w.communicate()[0].splitlines()[2:] for w in workers]
        print("\n".join(sorted(sum(rows, []), key=lambda r: names.index(r.split("`")[1]))))
        sys.exit(max(w.returncode for w in workers))
    zig, only = os.path.abspath(args[0]), set(args[1:])
    work = tempfile.mkdtemp(prefix="zacpi-mut-")
    copy = work + "/p"
    shutil.copytree(HERE, copy, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    for name, what, file, find, replace, suite in M:
        if only and name not in only:
            continue
        path = "%s/src/%s" % (copy, file)
        text = open(path).read()
        if text.count(find) != 1:
            bad += 1
            print("| `%s`: %s | `src/%s` | **snippet found %d times** | |" % (name, what, file, text.count(find)), flush=True)
            continue
        open(path, "w").write(text.replace(find, replace))
        try:
            r = subprocess.run([zig, "build", *("test-" + x for x in suite.split()), "-j2", "--cache-dir", work + "/cache"], cwd=copy, capture_output=True, text=True, timeout=600)
            out, code = r.stderr + r.stdout, r.returncode
        except subprocess.TimeoutExpired:
            out, code = "error: 'hang.test.(the suite did not end)' failed", 1
        finally:
            open(path, "w").write(text)
        if re.search(r"DiskQuota|NoSpaceLeft|quota exceeded", out):
            sys.exit("out of disk space in %s; results from here on would mean nothing" % work)
        red = sorted(set(re.findall(r"error: '[\w.]*?\.test\.(.*?)' (?:failed|leaked|terminated|crashed|logged)", out)))
        if not red and code and re.search(r"panic|terminated|signal|crash", out):
            red = ["(the suite crashed)"]
        if code and not red:
            result = "**does not compile**"
            sys.stderr.write(out[:1500] + "\n")
        else:
            result = "red" if red else "**survived**"
        bad += not result == "red"
        shown = "; ".join(red[:3]) + ("; and %d more" % (len(red) - 3) if len(red) > 3 else "")
        print("| `%s`: %s | `src/%s` | %s | %d: %s |" % (name, what, file, result, len(red), shown), flush=True)
    sys.exit(1 if bad else 0)


main()
