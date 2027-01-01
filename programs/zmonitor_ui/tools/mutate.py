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
DEPS = ["zmonitor_ui", "zfiles_ui", "zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
P, A, R, T, V, W = ("src/%s.zig" % n for n in ("proc", "sample", "rank", "table", "view", "window"))


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    m("name-ends-early", "a name ends at its first parenthesis", P, "std.mem.lastIndexOfScalar(u8, text, ')')", "std.mem.indexOfScalar(u8, text, ')')"),
    m("system-time", "system time is left out", P, " +| (number(u64, f[11]) orelse return null)", ""),
    m("minus-taken", "what is no number is taken for one", P, "    for (s) |c| if (!std.ascii.isDigit(c)) return null;\n    return std.fmt.parseInt(T, s, 10) catch null;", "    return std.fmt.parseInt(T, s, 10) catch 0;"),
    m("wait-busy", "waiting for a disk counts as busy", P, "if (i != 3 and i != 4) c.busy +|= v;\n    }\n    return if", "if (i != 3) c.busy +|= v;\n    }\n    return if"),
    m("wait-busy-one", "waiting for a disk counts as busy for one processor", P, "if (i != 3 and i != 4) c.busy +|= v;\n    }\n    return .{", "if (i != 3) c.busy +|= v;\n    }\n    return .{"),
    m("uncounted-idle", "a system that does not count is shown idle", P, "return if (c.all == 0) null else c;", "return c;"),
    m("free-only", "memory for caches counts as used", P, "kilobytes(text, \"MemAvailable\") orelse ", ""),
    m("no-unit", "a size in another unit is taken for kB", P, "    if (!std.mem.eql(u8, it.next() orelse return null, \"kB\")) return null;\n"),
    m("effective-user", "the effective user is taken for the real one", P, "    return number(u32, it.next() orelse return null);\n}\n\npub const Cpu", "    _ = it.next();\n    return number(u32, it.next() orelse return null);\n}\n\npub const Cpu"),
    m("share-of-all", "a program's share is of all processors", A, "all, @max(1, s.cpus));", "all, 1);"),
    m("number-again", "a program is taken for the one that had its number", A, "return a.pid == b.pid and a.started == b.started;", "return a.pid == b.pid;"),
    m("new-unseen", "what a new program did is left out", A, "        } else 0;\n", "        } else p.ticks;\n"),
    m("going-back", "counters that went back give a share", A, "if (now.all <= then.all or now.busy < then.busy) return;", "if (now.all == then.all) return;"),
    m("selection-number", "the selection goes by number alone", T, "if (p.pid == s.pid and p.started == s.started) return i;", "if (p.pid == s.pid) return i;"),
    m("unstable", "equal ones change places", R, ".eq => std.math.order(a.pid, b.pid),\n            else => |x| x,", ".eq => std.math.Order.eq,\n            else => |x| if (x == .eq) x else std.math.Order.eq,"),
    m("least-first", "the busiest come last", R, "return c == .cpu or c == .memory;", "return c == .cpu and c == .memory;"),
    m("reserved-as-used", "reserved memory is headed as used", T, "if (c.column == .memory and !self.has_resident) \"Reserved\" else c.head;\n            self.word(", "c.head;\n            self.word("),
    m("reserved-as-used-said", "the window says that reserved memory is used", T, "if (c.column == .memory and !self.has_resident) \"Reserved\" else c.head;\n            const at", "c.head;\n            const at"),
    m("name-raw", "a name is drawn with what is in it", T, "names.safe(&safe, x.name), y,", "std.fmt.bufPrint(&safe, \"{s}\", .{x.name}) catch \"\", y,"),
    m("name-raw-said", "the window says a name with what is in it", T, "names.safe(&safe, x.name), @floatFromInt(", "std.fmt.bufPrint(&safe, \"{s}\", .{x.name}) catch \"\", @floatFromInt("),
    m("owner-raw", "an owner's name is drawn with what is in it", T, "names.safe(&safe, x.owner), y,", "std.fmt.bufPrint(&safe, \"{s}\", .{x.owner}) catch \"\", y,"),
    m("owner-raw-said", "the window says an owner's name with what is in it", T, "names.safe(&owner, x.owner)", "std.fmt.bufPrint(&owner, \"{s}\", .{x.owner}) catch \"\""),
    m("busiest-raw", "the busiest programs' names are drawn with what is in them", V, "names.safe(&safe, x.name), t.font_size", "std.fmt.bufPrint(&safe, \"{s}\", .{x.name}) catch \"\", t.font_size"),
    m("device-raw", "a device's name is drawn with what is in it", V, "self.pair(p, r, names.safe(&safe, d.name()),", "self.pair(p, r, std.fmt.bufPrint(&safe, \"{s}\", .{d.name()}) catch \"\","),
    m("disk-raw-said", "the window says a disk's name with what is in it", V, ".disk => names.safe(&safe, self.past.disks.all[x.i].name()),", ".disk => std.fmt.bufPrint(&safe, \"{s}\", .{self.past.disks.all[x.i].name()}) catch \"\","),
    m("card-raw-said", "the window says a network card's name with what is in it", V, ".card => names.safe(&safe, self.past.cards.all[x.i].name()),", ".card => std.fmt.bufPrint(&safe, \"{s}\", .{self.past.cards.all[x.i].name()}) catch \"\","),
    m("status-raw", "the line below has a program's name as it is", W, "{ names.safe(&safe, p.name), p.pid }", "{ p.name, p.pid }"),
    m("status-owner-raw", "the line below has an owner's name as it is", W, ".{names.safe(&safe, p.owner)}", ".{p.owner}"),
    m("anybodys", "others' programs can be ended", W, "self.host.uid == p.uid) and", "self.host.uid != p.uid + 1) and"),
    m("the-first", "the first program can be ended", W, " and p.pid != 1;", ";"),
    m("unasked", "a program is ended without a question", W, "and self.may(p)) self.ask(p, false);", "and self.may(p)) self.host.vt.end(self.host.ctx, p.pid, p.started, false) catch {};"),
    m("enter-ends", "Enter is yes", W, "        self.dialog.default = 1;\n", "        self.dialog.default = 0;\n"),
    m("cancel-ends", "Cancel ends it, too", W, "        if (button != 0) return;\n", "        if (button > 1) return;\n"),
    m("force-first", "a program gets no chance to save", W, "a.pid, a.started, a.force) catch |e|", "a.pid, a.started, true) catch |e|"),
    m("force-unasked", "one that does not end is made to without a question", W, "        self.asked = null;\n        self.ask(p, true);", "        self.asked = null;\n        self.host.vt.end(self.host.ctx, p.pid, p.started, true) catch {};"),
    m("impatient", "it is asked again at once", W, "const patience = 6;", "const patience = 1;"),
    m("desktop-unsaid", "that the desktop goes is not said", W, "std.mem.eql(u8, p.name, \"zcomp\") or", "false and std.mem.eql(u8, p.name, \"zcomp\") or"),
    m("question-raw", "the question has the name as it is", W, "const name = names.safe(&safe, p.name);", "const name = std.fmt.bufPrint(&safe, \"{s}\", .{p.name}) catch \"\";"),
    m("refusal-silent", "what the system refuses is not told", W, "            return self.dialog.open(&self.ui);\n", "            return;\n"),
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
    root = os.path.join(work, "zmonitor_ui")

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
