#!/usr/bin/env python3
"""Break one thing at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [cache-dir] [mutation-id ...]

Run from programs/zig_tui with a clean tree. Each mutation replaces one exact snippet in
one source file (it must occur exactly once), runs `zig build test`, collects the names of
the goldens that differ and the tests that failed, and restores the file whatever happens.
Prints a Markdown table for MUTATIONS.md. Exit 1 if any mutation left the suite green.
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

MUTATIONS = [
    {
        "id": "width-wide-as-narrow",
        "what": "width: East Asian Wide/Fullwidth characters count as one column",
        "file": "src/core/width.zig",
        "find": "    return table.lookup(c);\n}",
        "replace": "    return @min(table.lookup(c), 1);\n}",
    },
    {
        "id": "width-marks-take-a-cell",
        "what": "width: combining marks take a column instead of none",
        "file": "src/core/width.zig",
        "find": "    return table.lookup(c);\n}",
        "replace": "    return @max(table.lookup(c), 1);\n}",
    },
    {
        "id": "diff-wide-advance",
        "what": "diff: cursor tracking advances one column after a wide character",
        "file": "src/render/renderer.zig",
        "find": "            self.cursor_x = x + cols;",
        "replace": "            self.cursor_x = x + 1;",
    },
    {
        "id": "diff-last-column",
        "what": "diff: changes in the last column are never sent",
        "file": "src/render/renderer.zig",
        "find": "            var x: u16 = 0;\n            while (x < w) {\n                const changed = blk: {",
        "replace": "            var x: u16 = 0;\n            while (x + 1 < w) {\n                const changed = blk: {",
    },
    {
        "id": "diff-erase-tail-style",
        "what": "diff: the erase-to-end-of-line keeps whatever background the terminal is in",
        "file": "src/render/renderer.zig",
        "find": "        try self.moveTo(x, y, w);\n        try self.applyStyle(.{});\n        try self.out(\"\\x1b[K\");",
        "replace": "        try self.moveTo(x, y, w);\n        try self.out(\"\\x1b[K\");",
    },
    {
        "id": "escape-never-resolves",
        "what": "escape timeout: a lone ESC is held forever (never the Escape key)",
        "file": "src/input/parser.zig",
        "find": "            .escape => return Event{ .key = KeyEvent.special(.escape) },\n            .csi_entry",
        "replace": "            .escape => return null,\n            .csi_entry",
    },
    {
        "id": "escape-timeout-zero",
        "what": "escape timeout: 0 ms, so an arrow key split across reads becomes Esc + text",
        "file": "src/input/parser.zig",
        "find": "pub const default_escape_timeout_ms: u32 = 50;",
        "replace": "pub const default_escape_timeout_ms: u32 = 0;",
    },
    {
        "id": "escape-sequence-as-alt",
        "what": "escape vs sequence: ESC [ is always Alt+[, never the start of a sequence",
        "file": "src/input/parser.zig",
        "find": "            '[' => {\n                self.state = .csi_entry;",
        "replace": "            '[' => {\n                self.state = .ground;\n                if (true) return Event{ .key = .{ .key = .{ .char = '[' }, .modifiers = .{ .alt = true } } };\n                self.state = .csi_entry;",
    },
    {
        "id": "splash-hole-filled",
        "what": "start screen: the hole in the Z's frame is filled",
        "file": "src/agent/splash.zig",
        "find": "wind += if (b[1] > a[1]) 1 else -1;",
        "replace": "wind += 1;",
    },
    {
        "id": "splash-never-rests",
        "what": "start screen: it keeps asking for frames after the light has crossed",
        "file": "src/agent/splash.zig",
        "find": "self.art == .scene and self.now_ms < sweep_ms",
        "replace": "self.art == .scene",
    },
    {
        "id": "splash-no-color-ignored",
        "what": "start screen: NO_COLOR is ignored",
        "file": "src/agent/splash.zig",
        "find": "    if (e.no_color.len > 0) return .blocks;\n",
        "replace": "",
    },
]


def run_suite(zig, cache):
    r = subprocess.run([zig, "build", "test", "--cache-dir", cache], cwd=HERE, capture_output=True, text=True)
    out = r.stderr + r.stdout
    goldens = sorted(set(re.findall(r"golden ([a-z0-9_]+) differs", out)))
    tests = sorted(set(re.findall(r"error: '([^']+)' (?:failed|terminated)", out)))
    return r.returncode, goldens, tests, out


def main():
    zig = sys.argv[1]
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zigix_agent-mutate-cache")
    only = set(sys.argv[3:])
    rc, goldens, tests, out = run_suite(zig, cache)
    if rc != 0:
        sys.stderr.write(out[-3000:])
        sys.exit("the suite is not green before mutating")
    rows = []
    survived = 0
    for m in MUTATIONS:
        if only and m["id"] not in only:
            continue
        path = os.path.join(HERE, m["file"])
        original = open(path, encoding="utf-8").read()
        if original.count(m["find"]) != 1:
            sys.exit(f"{m['id']}: snippet occurs {original.count(m['find'])} times in {m['file']}")
        try:
            open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
            rc, goldens, tests, out = run_suite(zig, cache)
        finally:
            open(path, "w", encoding="utf-8").write(original)
        red = rc != 0
        survived += not red
        print(f"{m['id']}: {'RED' if red else 'survived'}; goldens {goldens}; {len(tests)} tests", flush=True)
        test_names = [t.split(".test.")[-1] for t in tests]
        rows.append((m, red, goldens, test_names))
    rc, _, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.exit("the suite is not green after restoring")
    print()
    print("| mutation | file | result | goldens that differ | golden tests red | other tests red |")
    print("|---|---|---|---|---|---|")
    for m, red, goldens, tests in rows:
        golden_tests = [t[len("golden: "):] for t in tests if t.startswith("golden: ")]
        others = [t for t in tests if not t.startswith("golden: ")]
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {'red' if red else '**survived**'} | "
              f"{', '.join(goldens) or 'none'} | {len(golden_tests)}: {'; '.join(golden_tests) or '-'} | "
              f"{len(others)}: {'; '.join(others) or '-'} |")
    sys.exit(1 if survived else 0)


if __name__ == "__main__":
    main()
