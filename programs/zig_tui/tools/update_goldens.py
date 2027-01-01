#!/usr/bin/env python3
"""Rewrite src/agent/goldens/*.txt from what the suite renders now.

    python3 -I tools/update_goldens.py <zig> [cache-dir]

Run from programs/zig_tui. Creates an empty file for every golden the suite names (so
@embedFile compiles), runs `zig build test -Dgolden-dump=true`, and writes each printed
screen. Review the diff before committing: a golden is only as good as the look you gave it.
"""
import os
import re
import subprocess
import sys
import textwrap

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GOLDENS = os.path.join(HERE, "src", "agent", "goldens")
SOURCE = os.path.join(HERE, "src", "agent", "golden_test.zig")


def main():
    zig = sys.argv[1]
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zigix_agent-goldens-cache")
    names = re.findall(r'expectGolden\("([a-z0-9_]+)"\)', open(SOURCE, encoding="utf-8").read())
    os.makedirs(GOLDENS, exist_ok=True)
    for n in names:
        p = os.path.join(GOLDENS, n + ".txt")
        if not os.path.exists(p):
            open(p, "w").close()
    r = subprocess.run([zig, "build", "test", "-Dgolden-dump=true", "--cache-dir", cache],
                       cwd=HERE, capture_output=True, text=True)
    out = r.stderr + r.stdout
    # The build runner indents a test's stderr; golden lines never start with a space.
    found = [(n, textwrap.dedent(b)) for n, b in
             re.findall(r"=== GOLDEN ([a-z0-9_]+) ===\n(.*?)^\s*=== END ===\n", out, re.S | re.M)]
    if not found:
        sys.stderr.write(out[-4000:])
        sys.exit("no goldens printed")
    for name, body in found:
        with open(os.path.join(GOLDENS, name + ".txt"), "w", encoding="utf-8") as f:
            f.write(body)
    missing = sorted(set(names) - {n for n, _ in found})
    print(f"wrote {len(found)} goldens" + (f"; not printed: {', '.join(missing)}" if missing else ""))
    if r.returncode != 0:
        sys.stderr.write(out[-4000:])
        sys.exit(r.returncode)


if __name__ == "__main__":
    main()
