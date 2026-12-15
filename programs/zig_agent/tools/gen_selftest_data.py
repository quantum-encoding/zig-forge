#!/usr/bin/env python3
"""Write conformance/selftest_data.zig: the scenarios zig-agent-selftest embeds."""
import os
import sys

NAMES = ["plain_text", "tool_call_one", "provider_retry", "quantum_tool_call", "gemini_tool_call", "session_resume"]


def main() -> int:
    here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "conformance")
    os.chdir(here)
    out = [
        "//! The scenarios `zig-agent-selftest` carries, embedded byte for byte from",
        "//! `scenarios/` (regenerate with `tools/gen_selftest_data.py` when the set changes).",
        "",
        "pub const File = struct { path: []const u8, bytes: []const u8 };",
        "",
        "pub const names = [_][]const u8{ " + ", ".join('"%s"' % n for n in NAMES) + " };",
        "",
        "pub const files = [_]File{",
    ]
    for name in NAMES:
        for dirpath, dirnames, filenames in sorted(os.walk(os.path.join("scenarios", name))):
            dirnames.sort()
            for f in sorted(filenames):
                if f.startswith("stderr"):
                    continue
                rel = os.path.relpath(os.path.join(dirpath, f), "scenarios")
                out.append('    .{ .path = "%s", .bytes = @embedFile("scenarios/%s") },' % (rel, rel))
    out.append("};")
    with open("selftest_data.zig", "w") as fh:
        fh.write("\n".join(out) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
