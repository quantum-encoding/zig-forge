#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <empty work dir> [mutation-id ...]

Works on a copy of this program and its path dependencies in the work dir, so the tree is
never touched. Each mutation replaces one exact snippet (it must occur exactly once), runs
`zig build test` and collects the tests that failed. A mutation that
does not compile is invalid, not caught. Prints a Markdown table for MUTATIONS.md. Exit 1 if
any mutation left the suite green or did not compile.
"""
import os
import re
import shutil
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEPS = ["zsettings_ui", "zmonitor_ui", "zfiles_ui", "zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
I, P, S, C, W = ("src/%s.zig" % n for n in ("info", "prefs", "sheet", "choice", "window"))


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    m("mount-twice", "a disk mounted in two places is two disks", I, " or seen(m.text[0..start], x.device)"),
    m("mount-all", "what is no disk is shown as one", I, "!std.mem.startsWith(u8, x.device, \"/dev/\") or ", ""),
    m("mount-spelled", "a folder's name stays spelled", I, "            buf[n] = c;\n            i += 4;\n            continue;\n", "            _ = c;\n"),
    m("version-any", "any text is taken for a version", I, "    if (!std.mem.eql(u8, it.next() orelse return null, \"version\")) return null;\n", "    _ = it.next() orelse return null;\n"),
    m("prefs-lost", "what else is in the file is lost", P, "            try out.print(a, \"{s}\\n\", .{l});\n"),
    m("prefs-twice", "a setting is added, not replaced", P, "        if (valueOf(l, name) == null) {", "        if (true) {"),
    m("noon-am", "noon is in the morning", P, "if (h < 12) \"AM\"", "if (h <= 12) \"AM\""),
    m("midnight-0", "midnight is 0:00 AM", P, "if (h % 12 == 0) 12 else h % 12", "h % 12"),
    m("full-calm", "a full disk looks as any", S, "if (s >= 900) t.danger else t.accent", "t.accent"),
    m("describe-below", "a line is said to be where the first one is", S, "            y += at.h;\n", "            y += 0 * at.h;\n"),
    m("describe-set", "all of a few are said to be set", C, ".chosen = i == self.at, .focused", ".chosen = true, .focused"),
    m("choice-again", "what is set can be chosen again", C, "if (i != self.at) if", "if"),
    m("saved-stale", "a setting is changed in the file as it was", W, "        self.look();\n        self.keep(", "        self.keep("),
    m("unsaved-silent", "a setting that was not saved is not told of", W, "catch |e| self.unsaved(e);", "catch {};"),
    m("unread-lost", "one setting is written over a file that could not be read", W, "self.facts.prefs orelse return error.Unread;", "self.facts.prefs orelse \"\";"),
    m("too-long", "the file grows until it cannot be read", W, "        if (text.len > prefs.max) return error.Failed;\n"),
    m("gate-down", "a route that is not in use is the gateway", I, "flags & 3 != 3", "flags & 2 != 2"),
    m("gate-net", "a network's own route is the gateway", I, "if (to != 0 or ", "if (to == 1 or "),
    m("gate-turned", "the gateway's numbers are the other way round", I, "std.mem.writeInt(u32, &a, by, .little);", "std.mem.writeInt(u32, &a, by, .big);"),
    m("mask-holes", "any mask is a length", I, "if (@popCount(m) == n) n else null", "@intCast(@popCount(m) + 0 * n)"),
    m("cable-out", "a card with no cable looks connected", W, "if (c.linked == false) {", "if (c.linked == false and c.address == null and c.mask != null) {"),
    m("sound-none", "a switch for sounds that nothing makes", W, "if (self.facts.sounds) self.with(self.sounds.widget()) else self.body_kids[0..2]", "self.with(self.sounds.widget())"),
    m("scale-silent", "nothing says that a scale is too large", W, "if (fits == wanted) return;", "if (fits <= wanted) return;"),
    m("other-screen", "the console's size is taken for another display's", I, '{ "gpu0", "firmware", "console" }) |want| if (!', '{ "gpu0", "firmware", "console" }) |want| if (!std.mem.eql(u8, want, "firmware") and !'),
    m("scale-any", "any number is a scale", P, "v[0] >= '1' and v[0] <= '3'", "v[0] >= '0' and v[0] <= '9'"),
    m("scale-narrow", "a scale leaves no room across", P, "width / s < 640 or ", "width > 1 << 30 or "),
    m("scale-low", "a scale leaves no room from top to bottom", P, " or height / s < 400", " or height > 1 << 30"),
    m("zone-west", "west of Greenwich is east", W, "if (f.ahead < 0) '-' else '+'", "'+'"),
    m("used-free", "the bar shows what is free", W, "@as(u128, room.total - free)", "@as(u128, free)"),
    m("ask-set", "what is set already is asked for", W, "        if (std.mem.eql(u8, p.items[i], self.current(what))) return;\n"),
    m("ask-twice", "it is asked for again before there is an answer", W, "        if (self.asked != null) return;\n"),
    m("ask-other", "the page of one asks for the other", W, "        of(ctx.?).ask(.keyboard);", "        of(ctx.?).ask(.zone);"),
    m("answer-stray", "an answer that nobody waits for is shown", W, "const what = self.asked orelse return;", "const what = self.asked orelse .zone;"),
    m("answer-ends", "after an answer nothing can be asked for", W, "        self.asked = null;\n        self.tick();", "        self.tick();"),
    m("pick-lost", "after a no the one that was wanted is not selected any more", W, "        if (a == .done) {\n            self.pick(what);", "        if (a != .busy) {\n            self.pick(what);"),
    m("pick-hidden", "what is selected is out of sight, or the first are", W, "if (p.selected) |i| p.select(&self.ui, i);", "p.top = p.selected orelse 0;"),
    m("new-stale", "the page says another one is the new one", W, "            if (self.told == self.picks[@backingInt(what)].selected) return false;", "            if (self.told != null or what == .zone or what == .keyboard) return false;"),
    m("low-window", "the button is out of a low window", W, "            self.heights[2] = .{ .flex = 1 };\n"),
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


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    skip = shutil.ignore_patterns(".zig-cache*", "zig-out", "zig-pkg")
    for d in DEPS:
        shutil.copytree(os.path.join(os.path.dirname(HERE), d), os.path.join(work, d), ignore=skip, dirs_exist_ok=True)
    root = os.path.join(work, "zsettings_ui")

    def run():
        code, out, hung = limited([zig, "build", "test", "-j2"], root, 1200)
        if hung:
            return code, out, ["(hangs)"]
        return code, out, sorted(set(re.findall(r"error: '(?:[\w.]*\.)?test\.(.+?)' (?:failed|terminated|leaked|logged|timed)", out)))

    code, out, _ = run()
    if code != 0:
        sys.exit("the suite is red before any mutation:\n" + out[-3000:])
    print("| mutation | what breaks | tests that turned red |\n|---|---|---|", flush=True)
    bad = n = 0
    for mu in MUTATIONS:
        if only and mu["id"] not in only:
            continue
        n += 1
        path = os.path.join(root, mu["file"])
        src = open(path).read()
        if src.count(mu["find"]) != 1:
            print("| `%s` | %s | **INVALID: snippet occurs %d times** |" % (mu["id"], mu["what"], src.count(mu["find"])), flush=True)
            bad += 1
            continue
        try:
            open(path, "w").write(src.replace(mu["find"], mu["replace"]))
            try:
                code, out, red = run()
            except subprocess.TimeoutExpired:
                code, out, red = 1, "", ["(the suite hung)"]
        finally:
            open(path, "w").write(src)
        if "compilation error" in out:
            err = re.search(r"error: .*", out)
            verdict = "**INVALID: does not compile** " + (err.group(0) if err else "")
            bad += 1
        elif code == 0:
            verdict = "**NONE: survived**"
            bad += 1
        else:
            verdict = "; ".join(red[:3]) + (" (+%d)" % (len(red) - 3) if len(red) > 3 else "") if red else "(crashed)"
        print("| `%s` | %s | %s |" % (mu["id"], mu["what"], verdict), flush=True)
    print("\n%d of %d mutations red" % (n - bad, n))
    sys.exit(1 if bad else 0)


main()
