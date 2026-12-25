#!/usr/bin/env python3
"""Breaks one check at a time in copies of this program and runs its tests: each must fail.

    mutate.py [ZIG] [WORKERS] [WORD...]     only checks with a WORD in their name; from programs/zig_protobuf; prints the table of MUTATIONS.md
"""
import concurrent.futures, os, queue, shutil, subprocess, sys, tempfile

zig = sys.argv[1] if len(sys.argv) > 1 else "zig"
workers = int(sys.argv[2]) if len(sys.argv) > 2 else 4
words = sys.argv[3:]
R, C = "test-runtime", "test-compiler"
MUTANTS = [
    (R, "src/wire.zig", "if (n > c.buf.len - c.pos) return error.Truncated;", "if (n > c.buf.len) return error.Truncated;", "a length is held against what is left"),
    (R, "src/wire.zig", "return if (rest.len < 10) error.Truncated else error.InvalidVarint;", "return value;", "a varint ends within ten octets"),
    (R, "src/wire.zig", "if (number == 0) return error.InvalidTag;", "", "field number 0 is refused"),
    (R, "src/wire.zig", "raw > std.math.maxInt(u32) or c.pos - start > 5", "false and c.pos - start > 5", "a tag fits 32 bits"),
    (R, "src/wire.zig", "if (depth >= limit) return error.TooDeep;", "if (depth >= limit) return error.Truncated;", "unknown groups count towards the depth"),
    (R, "src/wire.zig", "depth == 0 or open[depth - 1] != at.number", "depth == 0", "a group ends with its own number"),
    (R, "src/binary.zig", "if (d.depth >= d.options.max_depth) return error.TooDeep;\n", "\n", "messages nest max_depth deep at most"),
    (R, "src/binary.zig", "if (kind == .string and utf8 and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;", "if (kind == .string and utf8 and s.len > 99) return error.InvalidUtf8;", "strings read are UTF-8"),
    (R, "src/binary.zig", "if (depth >= max_encode_depth) return error.TooDeep;", "", "the encoder's depth"),
    (R, "src/builder.zig", "if (size > b.left) return error.MemoryLimit;", "if (size > b.left) b.left = size;", "the memory budget"),
    (R, "src/builder.zig", "if (len <= room(E, old.len)) {", "if (len <= room(E, old.len) + 1) {", "a slice grows only into its own room"),
    (R, "src/builder.zig", "options.check_required) return error.MissingRequired;", "options.check_required) {}", "required fields"),
    (R, "src/builder.zig", "if (options.reject_duplicates and n != entries.len) return error.DuplicateKey;", "", "a key twice in a JSON object"),
    (R, "src/builder.zig", "entries[0..n], .sorted = true", "entries, .sorted = true", "the last entry of a key counts"),
    (R, "src/json.zig", "if (p.depth >= p.options.max_depth) return error.TooDeep;", "", "JSON nests max_depth deep at most"),
    (R, "src/json.zig", "if (seen[i]) return error.DuplicateField;", "", "a JSON member twice"),
    (R, "src/json.zig", "if (f.oneof) |o| if (@field(msg, o) != null) return error.DuplicateField;", "", "two members of a oneof in JSON"),
    (R, "src/json.zig", "if (!std.unicode.utf8ValidateSlice(raw.text)) return error.Syntax;", "", "JSON strings are UTF-8"),
    (R, "src/json.zig", "0...0x1f => return error.Syntax,", "", "control characters in JSON strings"),
    (R, "src/json.zig", "else return error.UnknownField;\n", "else try p.skip();\n", "unknown JSON members are refused"),
    (R, "src/json.zig", "_ = try unescape(raw.text, null);", "_ = try unescape(raw.text, try p.mem.arena.alloc(u8, raw.text.len));", "skipping JSON takes no memory"),
    (R, "src/time.zig", "seconds < -max_duration or seconds > max_duration", "false", "the range of Duration"),
    (R, "src/time.zig", "if (seconds < first_second or seconds > last_second) return null;", "", "the range of Timestamp, read"),
    (R, "src/time.zig", "if (seconds < first_second or seconds > last_second or nanos", "if (nanos", "the range of Timestamp, written"),
    (C, "src/compiler/parser.zig", "if (p.depth >= max_nesting)", "if (false)", "nesting of messages"),
    (C, "src/compiler/parser.zig", "if (depth > max_aggregate)", "if (false)", "nesting of option values"),
    (C, "src/compiler/link.zig", "if (std.mem.eql(u8, p, path)) return l.fail(\"import cycle", "if (p.len == 0) return l.fail(\"import cycle", "import cycles"),
    (C, "src/compiler/link.zig", "if (full.len > std.math.maxInt(u16))", "if (false)", "the length of names"),
    (C, "src/compiler/link.zig", "if (!goodPath(path))", "if (false)", "import paths stay below the roots"),
    (C, "src/compiler/check.zig", "n >= 19000 and", "n > 19000 and", "19000 to 19999 are reserved"),
    (C, "src/compiler/check.zig", "if (reserved.contains(x.name.?))", "if (false and reserved.contains(x.name.?))", "reserved names"),
    (C, "src/compiler/generate.zig", "g.import_names[file_index] = i;", "g.import_names[file_index] = file_index;", "imports are numbered per file"),
    (C, "src/compiler/strip.zig", "try one(l, &o.options, \"OneofOptions\")", "if (false) try one(l, &o.options, \"OneofOptions\")", "options in protoc's order"),
    (C, "src/compiler/float.zig", "return if (back == v) s else general(arena, v, 17);", "return if (back != 7) s else general(arena, v, 17);", "17 digits where 15 are not enough"),
]

if words:
    MUTANTS = [m for m in MUTANTS if any(w in m[4] for w in words)]
# The generator is not what is tested: one for all, or each mutant would build it again.
subprocess.run([zig, "build", "-Doptimize=ReleaseSafe"], check=True)
tool = "-Dzprotoc=" + os.path.abspath("zig-out/bin/zprotoc")
if subprocess.run([zig, "build", "test", tool]).returncode != 0:
    sys.exit("the tests fail before anything is changed")
spares = queue.Queue()


def run(mutant):
    suite, path, old, new, what = mutant
    at = spares.get()
    try:
        file = os.path.join(at, path)
        with open(file) as f:
            original = f.read()
        if original.count(old) < 1:
            return "NOT FOUND", ""
        with open(file, "w") as f:
            f.write(original.replace(old, new, 1))
        try:
            p = subprocess.run([zig, "build", suite, tool], cwd=at, capture_output=True, text=True, errors="replace", timeout=200)
            log, failed = p.stderr, p.returncode != 0
        except subprocess.TimeoutExpired:
            log, failed = "", True
        with open(file, "w") as f:
            f.write(original)
        if "compilation errors" in log:
            return "DOES NOT COMPILE", next(l for l in log.splitlines() if "error:" in l)
        names = [l.split(".test.", 1)[1].split("' ")[0] for l in log.splitlines() if l.startswith("error: '") and ".test." in l]
        return ("caught", "; ".join(names) or "the run ends (crash or no end)") if failed else ("SURVIVED", "")
    finally:
        spares.put(at)


with tempfile.TemporaryDirectory() as t:
    for i in range(workers):
        spares.put(shutil.copytree(".", os.path.join(t, str(i)), ignore=shutil.ignore_patterns(".zig-cache", "zig-out")))
    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        results = list(pool.map(run, MUTANTS))
print("| Check | File | Result | Failing tests |\n|---|---|---|---|")
for m, (what, by) in zip(MUTANTS, results):
    print(f"| {m[4]} | `{m[1]}` | {what} | {by} |")
sys.exit(any(r[0] != "caught" for r in results))
