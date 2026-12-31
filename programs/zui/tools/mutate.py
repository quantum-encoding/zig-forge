#!/usr/bin/env python3
"""Break one thing at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [cache-dir] [mutation-id ...]
    python3 -I tools/mutate.py --check     # every snippet occurs exactly once

Ported from programs/zig_tui/tools/mutate.py. Run from programs/zui with a clean tree.
Each mutation replaces one exact snippet in one source file (it must occur exactly once),
runs `zig build test`, collects the goldens that differ and the tests that failed, and
restores the file whatever happens. Prints a Markdown table for MUTATIONS.md. Exit 1 if any
mutation left the suite green.
"""
import os
import re
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

MUTATIONS = [
    {"id": "describe-password", "what": "a password that is typed is told", "file": "src/widgets.zig",
     "find": "const secret = self.password or self.secret;", "replace": "const secret = self.secret;"},
    {"id": "describe-secret", "what": "a secret that is shown for a while is told", "file": "src/widgets.zig",
     "find": "const secret = self.password or self.secret;", "replace": "const secret = self.password;"},
    {"id": "layout-no-remainder", "what": "the flex remainder is dropped", "file": "src/layout.zig",
     "find": "            o.* += 1;\n            rem -= 1;", "replace": "            o.* += 0;\n            rem -= 1;"},
    {"id": "layout-fixed-uncut", "what": "a fixed child keeps its size when space runs out", "file": "src/layout.zig",
     "find": "            o.* = @intCast(@min(f, left));", "replace": "            o.* = @intCast(f);"},
    {"id": "edit-wipe-removed", "what": "text taken out stays in the buffer", "file": "src/edit.zig",
     "find": "        std.crypto.secureZero(u8, self.buf[self.len..][0..n]);\n", "replace": ""},
    {"id": "edit-wipe-cleared", "what": "a cleared field keeps its text in the buffer", "file": "src/edit.zig",
     "find": "        std.crypto.secureZero(u8, &self.buf);\n", "replace": ""},
    {"id": "edit-controls", "what": "control characters enter the buffer", "file": "src/edit.zig",
     "find": "            if (isControl(cp)) continue;\n", "replace": "            _ = cp;\n"},
    {"id": "edit-backspace-byte", "what": "backspace removes one byte, not one code point", "file": "src/edit.zig",
     "find": "        const n = self.before(self.cursor);", "replace": "        const n: usize = 1;"},
    {"id": "edit-capacity", "what": "insert writes one byte past the buffer", "file": "src/edit.zig",
     "find": "            if (self.len + n > capacity) break;", "replace": "            if (self.len + n > capacity + 1) break;"},
    {"id": "theme-alpha-truncates", "what": "rgba() alpha truncates instead of rounding", "file": "src/theme.zig",
     "find": "    return color.premultiply(ch[0], ch[1], ch[2], @intFromFloat(@floor(a * 255 + 0.5)));",
     "replace": "    return color.premultiply(ch[0], ch[1], ch[2], @intFromFloat(@floor(a * 255)));"},
    {"id": "theme-scale-zero", "what": "a theme may set scale 0", "file": "src/theme.zig",
     "find": "            if (d.get(\"scale\")) |v| t.scale = try intIn(v, 1, 8);", "replace": "            if (d.get(\"scale\")) |v| t.scale = try intIn(v, 0, 8);"},
    {"id": "late-unattached", "what": "a widget that comes into the tree after init never draws its changes", "file": "src/ui.zig",
     "find": "        self.attach(self.root);\n", "replace": ""},
    {"id": "late-overlay", "what": "nor does one that comes into an overlay", "file": "src/ui.zig",
     "find": "        for (self.overlays[0..self.n_overlays]) |o| self.attach(o);\n", "replace": ""},
    {"id": "held-under-menu", "what": "a button stays pressed under the menu that opened over it", "file": "src/ui.zig",
     "find": "            _ = c.event(self, .leave);\n", "replace": "            _ = c;\n"},
    {"id": "held-still-armed", "what": "and a release there later clicks it", "file": "src/widgets.zig",
     "find": "            .leave => {\n                self.armed = false;\n", "replace": "            .leave => {\n"},
    {"id": "focus-back-forward", "what": "Shift+Tab moves forward", "file": "src/ui.zig",
     "find": "            (if (backwards) (i + n - 1) % n else (i + 1) % n)", "replace": "            (if (backwards) (i + 1) % n else (i + 1) % n)"},
    {"id": "focus-old-not-damaged", "what": "losing focus does not repaint the widget", "file": "src/ui.zig",
     "find": "            old.node().focused = false;\n            old.node().invalidate();", "replace": "            old.node().focused = false;"},
    {"id": "no-capture", "what": "a press does not capture the pointer", "file": "src/ui.zig",
     "find": "                self.capture = path[n - 1];", "replace": "                self.capture = null;"},
    {"id": "overlay-not-modal", "what": "input is not confined to the top overlay", "file": "src/ui.zig",
     "find": "        return if (self.n_overlays > 0) self.overlays[self.n_overlays - 1] else self.root;", "replace": "        return self.root;"},
    {"id": "overlay-focus-lost", "what": "closing an overlay does not restore focus", "file": "src/ui.zig",
     "find": "        if (self.focus) |f| if (contains(w, f)) self.setFocus(restore);", "replace": "        if (self.focus) |f| if (contains(w, f)) self.setFocus(if (false) restore else null);"},
    {"id": "children-unclipped", "what": "children are not clipped to their parent", "file": "src/ui.zig",
     "find": "    var inner = p.clipped(w.node().bounds);", "replace": "    var inner = p.*;"},
    {"id": "hover-damages-all", "what": "hover repaints widgets that do not show it", "file": "src/ui.zig",
     "find": "            n.node().hovered = true;\n            if (n.focusable()) n.node().invalidate();", "replace": "            n.node().hovered = true;\n            n.node().invalidate();"},
    {"id": "overflow-ignored", "what": "damage leaves out shadows and focus rings", "file": "src/widget.zig",
     "find": "        return n.bounds.inset(-@as(i32, n.overflow));", "replace": "        return n.bounds.inset(0 * @as(i32, n.overflow));"},
    {"id": "button-release-anywhere", "what": "a release anywhere after a press clicks", "file": "src/widgets.zig",
     "find": "                if (was and inside(&self.node, b.x, b.y)) self.click(ui);", "replace": "                if (was) self.click(ui);"},
    {"id": "field-eats-tab", "what": "a text field swallows Tab", "file": "src/widgets.zig",
     "find": "                if (k.sym == sym.tab or k.sym == sym.iso_left_tab or k.sym == sym.escape) return false;\n", "replace": ""},
    {"id": "field-click-kerning", "what": "a click measures each character alone", "file": "src/widgets.zig",
     "find": "            before = cs;\n", "replace": "            before = cs[0..0];\n"},
    {"id": "field-long-unseen", "what": "a field draws only the start of a long text", "file": "src/widgets.zig",
     "find": "            while (it.i < s.len and x <", "replace": "            while (it.i == 0 and s.len > 0 and x <"},
    {"id": "field-all-kept", "what": "typing over what is selected adds to it", "file": "src/widgets.zig",
     "find": "        if (self.all) _ = self.edit.clear();\n", "replace": ""},
    {"id": "field-all-stays", "what": "moving the cursor leaves all selected", "file": "src/widgets.zig",
     "find": "                self.all = false;\n                if (before[0]", "replace": "                if (before[0]"},
    {"id": "password-shown", "what": "a password field shows its text", "file": "src/widgets.zig",
     "find": "        if (!self.password) return self.edit.text();", "replace": "        if (true) return self.edit.text();"},
    {"id": "list-scroll-into-view", "what": "the selection scrolls one row short", "file": "src/widgets.zig",
     "find": "        const top = if (j < self.top) j else if (j >= self.top + vis) j + 1 - vis else self.top;",
     "replace": "        const top = if (j < self.top) j else if (j >= self.top + vis) j - vis else self.top;"},
    {"id": "list-wheel-unclamped", "what": "the list wheel scrolls past the last row", "file": "src/widgets.zig",
     "find": "    fn maxTop(self: *const List, ui: *const Ui) usize {\n        return self.items.len -| self.visibleRows(ui);",
     "replace": "    fn maxTop(self: *const List, ui: *const Ui) usize {\n        return self.items.len + 0 * self.visibleRows(ui);"},
    {"id": "scroll-unclamped", "what": "a scroll view scrolls past its content", "file": "src/widgets.zig",
     "find": "        const next: u32 = @intFromFloat(std.math.clamp(@round(want), 0, @as(f64, @floatFromInt(self.maxOffset()))));",
     "replace": "        const next: u32 = @intFromFloat(std.math.clamp(@round(want), 0, 1e6));"},
    {"id": "menu-disabled-reachable", "what": "arrows stop on disabled menu items", "file": "src/widgets.zig",
     "find": "            if (self.items[i].enabled) return i;", "replace": "            return i;"},
    {"id": "menu-outside-stays", "what": "a click outside leaves the menu open", "file": "src/widgets.zig",
     "find": "                    if (b.pressed) self.close(ui);", "replace": "                    if (b.pressed and false) self.close(ui);"},
    {"id": "dialog-escape-first", "what": "Escape answers with the first button", "file": "src/widgets.zig",
     "find": "                sym.escape => if (self.buttons.len > 0) self.answer(ui, self.buttons.len - 1),",
     "replace": "                sym.escape => if (self.buttons.len > 0) self.answer(ui, 0),"},
    {"id": "dialog-fills-first", "what": "the first button is filled, whichever Enter presses", "file": "src/widgets.zig",
     "find": "            const primary = i == self.focused_button;", "replace": "            const primary = i == 0;"},
    {"id": "dialog-default-ignored", "what": "a dialog opens on its first button", "file": "src/widgets.zig",
     "find": "        self.focused_button = @min(self.default, self.buttons.len -| 1);", "replace": "        self.focused_button = 0;"},
    {"id": "baseline-off-pixel", "what": "text baselines move a device pixel", "file": "src/painter.zig",
     "find": "        const by = baseline * @as(i32, ui.scale);", "replace": "        const by = baseline * @as(i32, ui.scale) + 1;"},
    {"id": "box-no-padding", "what": "a box ignores its padding", "file": "src/widgets.zig",
     "find": "        const inner = r.inset(@intCast(self.padding));", "replace": "        const inner = r.inset(0 * @as(i32, @intCast(self.padding)));"},
]


def limited(cmd, cwd, seconds):
    """Run `cmd`: its exit status, its output, and whether it took too long. Then all of it is
    stopped: `zig build` alone would leave the test it started running for ever."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=seconds)[0]
        return p.returncode, out, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, p.communicate()[0], True


def run_suite(zig, cache):
    # A failing test may print the bytes a mutant corrupted: decode them leniently.
    rc, out, hung = limited([zig, "build", "test", "--cache-dir", cache], HERE, 600)
    if hung:
        return rc, [], ["(hangs)"], False, out
    goldens = sorted(set(re.findall(r"golden ([A-Za-z0-9_@.]+) differs", out)))
    tests = sorted(set(re.findall(r"error: '([^']+)' (?:failed|terminated)", out)))
    compile_err = "compilation error" in out
    return rc, goldens, tests, compile_err, out


def check_snippets():
    bad = 0
    for m in MUTATIONS:
        n = open(os.path.join(HERE, m["file"]), encoding="utf-8").read().count(m["find"])
        if n != 1:
            print(f"{m['id']}: snippet occurs {n} times in {m['file']}")
            bad += 1
    print(f"{len(MUTATIONS)} mutations, {bad} bad snippets")
    return bad


def main():
    if sys.argv[1:] == ["--check"]:
        sys.exit(1 if check_snippets() else 0)
    zig = sys.argv[1]
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zui-mutate-cache")
    only = set(sys.argv[3:])
    if check_snippets():
        sys.exit("fix the snippets first")
    rc, goldens, tests, _, out = run_suite(zig, cache)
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
        try:
            open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
            rc, goldens, tests, compile_err, out = run_suite(zig, cache)
        finally:
            open(path, "w", encoding="utf-8").write(original)
        if compile_err:
            sys.stderr.write(out[-2000:])
            sys.exit(f"{m['id']}: the mutant does not compile; fix the mutation")
        red = rc != 0
        survived += not red
        print(f"{m['id']}: {'RED' if red else 'survived'}; goldens {goldens}; {len(tests)} tests", flush=True)
        rows.append((m, red, goldens, [t.split(".test.")[-1] for t in tests]))
    rc, _, _, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.exit("the suite is not green after restoring")
    print()
    print("| mutation | file | result | goldens that differ | tests red |")
    print("|---|---|---|---|---|")
    for m, red, goldens, tests in rows:
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {'red' if red else '**survived**'} | "
              f"{', '.join(goldens) or 'none'} | {len(tests)}: {'; '.join(tests) or '-'} |")
    sys.exit(1 if survived else 0)


if __name__ == "__main__":
    main()
