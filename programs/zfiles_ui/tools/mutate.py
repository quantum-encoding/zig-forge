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
DEPS = ["zfiles_ui", "zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
N, T, J, R, V, W, A = ("src/%s.zig" % n for n in ("names", "trash", "jobs", "rows", "reader", "window", "address"))


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    m("escape-shown", "control characters in a name are not spelled out", N, "0...0x1f, 0x7f...0x9f => true", "0x7f...0x9f => true"),
    m("bidi-shown", "direction overrides are shown as they are", N, "0x2028...0x202e, ", ""),
    m("two-alike", "a name with the letters \\x1B looks like one with the character", N, "std.mem.indexOf(u8, name, \"\\\\x\") == null and", "true and"),
    m("spelled-nul", "a path that is typed may have a NUL", N, "                if (c == 0) return null;\n"),
    m("spelled-loose", "a backslash that spells nothing is taken", N, "            else => return null,\n        }\n    }\n    return w", "            else => i += 1,\n        }\n    }\n    return w"),
    m("address-to-wrong", "a folder of the address goes to the whole of it", A, ".part => |end| self.cb.go(self.ctx, end)", ".part => self.cb.go(self.ctx, self.path.len)"),
    m("address-slides", "letting go on another folder goes there", A, "        if (!std.meta.eql(was, at)) return true;\n", "        if (was == .none) return true;\n"),
    m("address-no-fold", "folders that have no room are not folded", A, "        if (all <= self.room()) return 0;\n", "        if (all > 0) return 0;\n"),
    m("address-trash-path", "the trash is shown as the folders it is kept in", A, "if (names.within(p.path, t))", "if (false and names.within(p.path, t))"),
    m("address-climbs", "\"..\" is taken for a name", A, "            if (std.mem.eql(u8, c, \"..\")) {", "            if (false) {"),
    m("address-one-over", "a path may be one byte too long", A, "if (p.len + 1 + c.len >= max) return false;", "if (p.len + 1 + c.len > max) return false;"),
    m("address-trims", "a blank that is of the name is dropped", A, "if (from[0] == '/' or from[0] == '~') text = from;", "text = std.mem.trim(u8, from, \" \");"),
    m("address-raw-paste", "what does not show in a pasted path is dropped", W, "if (names.plain(line)) line else names.safe(buf, line)", "if (names.plain(line)) line else line"),
    m("address-leaks", "keys in the address get to the files", W, "                else => return false,\n            }\n            return true;\n        }\n        if (self.naming", "                else => {},\n            }\n        }\n        if (self.naming"),
    m("address-stays", "the field stays when one is there", W, "        of(ctx).endAddress();\n        of(ctx).count();\n", "        of(ctx).count();\n"),
    m("address-copies-files", "Ctrl+C in the address copies files", W, "if (k.mods.ctrl and letter == 'c') self.copyAddress()", "if (k.mods.ctrl and letter == 'c') self.do(.copy)"),
    m("dots-ok", "\"..\" will do as a name", N, " or std.mem.eql(u8, name, \"..\")", ""),
    m("slash-ok", "a name may have a slash", N, "    if (std.mem.indexOfScalar(u8, name, '/') != null) return .slash;\n"),
    m("hidden-ok", "a new name may have what does not show", N, "    if (!plain(name)) return .hidden;\n"),
    m("cut-letter", "a long name is cut in the middle of a character", N, "        while (stem.len > 0 and stem.ptr[stem.len] & 0xc0 == 0x80) stem.len -= 1;\n"),
    m("within-prefix", "/home/ab counts as inside /home/a", N, "(path.len == d.len or path[d.len] == '/')", "true"),
    m("folders-mixed", "folders do not come first", N, "    if (a_dir != b_dir) return a_dir;\n", "    if (a_dir and !b_dir and a.len == 0) return a_dir;\n"),
    m("record-raw", "a record's path is not escaped", T, "else => try w.print(\"%{X:0>2}\", .{c})", "else => try w.writeByte(c)"),
    m("record-climbs", "a record may lead out of where it says", T, " or std.mem.eql(u8, p, \"..\")", ""),
    m("record-relative", "a record of a relative path is followed", T, "if (n < 2 or path[0] != '/') return null;", "if (n < 2) return null;"),
    m("record-nul", "a NUL in a record's path is taken", T, "            if (buf[n] == 0) return null;\n"),
    m("into-itself", "a folder is copied into itself", J, "                if (names.within(item.to, item.from)) return error.IntoItself;\n"),
    m("no-flush", "a copy gets its name before it is on the disk", J, "        s.vt.flush(s.ctx, part) catch |e| {\n            r.undo(part);\n            return e;\n        };\n"),
    m("part-stays", "a copy that failed stays", J, "&r.said) catch |e| {\n            r.undo(part);\n", "&r.said) catch |e| {\n"),
    m("part-untold", "what has to go when stopped is not told", J, "        r.tell(.{ .unfinished = part });\n"),
    m("cp-follows", "cp may replace what has the name", J, "\"-a\", \"-T\", \"--update=none-fail\"", "\"-a\", \"-T\""),
    m("mv-replaces", "mv may replace what has the name", J, "r.tools.mv, \"-T\", \"--update=none-fail\"", "r.tools.mv, \"-T\""),
    m("old-lost", "what was to be replaced does not come back", J, "                    if (old) |name| r.bringBack(name, item.to) catch {};\n", "                    _ = &old;\n"),
    m("replace-early", "another is replaced though that was not asked for", J, "if (item.replace) r.discard", "if (true) r.discard"),
    m("trash-in-itself", "the trash can be put in the trash", J, "        if (names.within(dir, path)) return error.IntoItself;\n"),
    m("trash-open", "others can read the trash", J, "s.vt.makeDir(s.ctx, d, true)", "s.vt.makeDir(s.ctx, d, false)"),
    m("record-gone", "a file that arrived in the trash loses its record", J, "if (!s.vt.there(s.ctx, place)) s.vt", "s.vt"),
    m("record-litter", "a file that stayed leaves a record", J, "                if (!s.vt.there(s.ctx, place)) s.vt.remove(s.ctx, rec) catch {};\n"),
    m("full-no-trash", "a full disk is told as there being no trash", J, "error.DiskFull, error.DiskFailed, error.ReadOnly, error.OutOfMemory => e,", "error.DiskFailed, error.ReadOnly, error.OutOfMemory => e,"),
    m("erase-any", "what is not in the trash can go for good", J, "        if (!std.mem.eql(u8, names.parent(path), files)) return error.NotAllowed;\n", "        _ = files;\n"),
    m("erase-mounts", "removing goes on into other file systems", J, "\"-f\", \"--one-file-system\", \"--\", path }", "\"-f\", \"--\", path }"),
    m("stop-goes-on", "after a stop the next item is begun", J, "            if (r.sys.vt.stopping(r.sys.ctx)) return;\n"),
    m("stop-fails", "a stop is told as a failure", J, "                if (e == error.Stopped) return;\n"),
    m("record-first", "a record goes before its file", J, "        try s.vt.run(s.ctx, &.{ r.tools.rm,", "        s.vt.remove(s.ctx, try r.recordOf(name)) catch {};\n        try s.vt.run(s.ctx, &.{ r.tools.rm,"),
    m("one-stops-all", "an item that fails keeps the next from being done", J, ".why = explain(&b, e, r.said.slice()) } });\n", ".why = explain(&b, e, r.said.slice()) } });\n                return;\n"),
    m("said-raw", "a program's words are shown with what is in them", J, "return names.safe(buf, firstWords(said))", "return buf[0..(std.fmt.bufPrint(buf, \"{s}\", .{firstWords(said)}) catch return \"\").len]"),
    m("fault-anywhere", "a file's name can look like a fault", J, "std.mem.endsWith(u8, line, p[0]) and (line.len == p[0].len or std.mem.endsWith(u8, line[0 .. line.len - p[0].len], \": \"))", "std.mem.indexOf(u8, line, p[0]) != null"),
    m("shift-anchor", "a range with Shift forgets where it began", R, "        const a = @min(self.anchor, to);\n", "        const a = @min(self.cursor, to);\n"),
    m("menu-one", "the menu on a selected row is for that row alone", R, "if (!self.entries[i].selected) self.only(i);", "self.only(i);"),
    m("slow-double", "two slow clicks open", R, "now -| self.clicked.at <= double_click_ms", "true"),
    m("other-double", "clicks on two rows open", R, "self.clicked.row == i and ", ""),
    m("size-round", "999 999 bytes are 1000 kB", R, "tenths >= 10_000", "tenths > 10_000"),
    m("name-raw", "a name is drawn with what is in it", R, "fit(p.ui, names.safe(&safe_buf, e.name),", "fit(p.ui, std.fmt.bufPrint(&safe_buf, \"{s}\", .{e.name}) catch \"\","),
    m("name-told-raw", "a name is told with what is in it", R, "const name = names.safe(&safe_buf, e.name);", "const name = std.fmt.bufPrint(&safe_buf, \"{s}\", .{e.name}) catch \"\";"),
    m("address-raw", "a folder's name is drawn in the address with what is in it", "src/address.zig", "fit(p.ui, names.safe(&safe_buf, x.name),", "fit(p.ui, std.fmt.bufPrint(&safe_buf, \"{s}\", .{x.name}) catch \"\","),
    m("address-told-raw", "a folder's name is told in the address with what is in it", "src/address.zig", "const name = names.safe(&safe_buf, x.name);", "const name = std.fmt.bufPrint(&safe_buf, \"{s}\", .{x.name}) catch \"\";"),
    m("address-typed-raw", "the address to change has the path as it is", W, "setText(names.safe(buf, self.address.path));", "setText(self.address.path);"),
    m("text-told-raw", "a text is told with what is in it", "src/reader.zig", "shown(&out, self.text[at..@min(end, at + widest)]), @floatFromInt(r.x));", "std.fmt.bufPrint(&out, \"{s}\", .{self.text[at..@min(end, at + widest)]}) catch \"\", @floatFromInt(r.x));"),
    m("text-raw", "a text is drawn with what is in it", V, "const got = names.safe(out[n..], part);", "const got = out[n..][0..part.len];\n        @memcpy(got, part);"),
    m("binary-shown", "a file with NULs is shown as text", V, "    if (std.mem.indexOfScalar(u8, b, 0) != null) return false;\n"),
    m("edits-anything", "what is no text goes to the editor", W, "        if (!isText(got)) return self.tell(\"This cannot be shown\", e.name, \"It is not text.\");\n        const editing = self.host.vt.edit(self.host.ctx, path);\n", "        const editing = self.host.vt.edit(self.host.ctx, path);\n        if (editing != .opened and !isText(got)) return self.tell(\"This cannot be shown\", e.name, \"It is not text.\");\n"),
    m("reads-and-edits", "a text that is edited is shown here too", W, "        if (editing == .opened) return;\n"),
    m("device-read", "a device is read", W, "        if (e.kind == .other) return self.tell(\"This cannot be shown\", e.name, \"It is a device or a pipe, not a file.\");\n"),
    m("erase-unasked", "what is in the trash goes for good without a question", W, "                if (self.inTrash()) return self.askErase(false);\n", "                if (self.inTrash()) return self.selectedJob(.erase);\n"),
    m("erase-default", "Enter is yes to deleting for good", W, "&.{ \"Delete for good\", \"Cancel\" }, 1)", "&.{ \"Delete for good\", \"Cancel\" }, 0)"),
    m("erase-any-answer", "Cancel deletes too", W, ".erase => if (button == 0) self.selectedJob(.erase)", ".erase => self.selectedJob(.erase)"),
    m("replace-default", "Enter is yes to replacing", W, "\"Replace\", \"Skip\" }, 2)", "\"Replace\", \"Skip\" }, 1)"),
    m("folder-replaced", "a folder can be replaced", W, "            if (e.kind == .folder) {\n", "            if (e.kind == .folder and s.len == 0) {\n"),
    m("skip-copies", "what is skipped is copied", W, "            _ = self.job.orderedRemove(self.asked);\n", "            self.asked += 1;\n"),
    m("hidden-untold", "a hidden name that is taken is not asked about", W, "for (self.listing.entries.items) |*e| if (std.mem.eql(u8, e.name, item_name)) return e;", "for (self.list.entries) |*e| if (std.mem.eql(u8, e.name, item_name)) return e;"),
    m("trash-hides", "emptying the trash leaves hidden files, unsaid", W, "const all = self.show_hidden or self.inTrash();", "const all = self.show_hidden;"),
    m("two-jobs", "a second job begins while one runs", W, "const locked = self.busy or self.ui.n_overlays > 0;", "const locked = self.ui.n_overlays > 0;"),
    m("deep-trash", "what is deeper in the trash can be changed", W, "if (n > 0 and !self.underTrash()) self.hold", "if (n > 0) self.hold"),
    m("name-elsewhere", "a name being typed stays for another folder", W, "        // A name being typed is for something in the folder that was shown.\n        self.endNaming();\n"),
    m("terminal-here", "a terminal opens in the folder shown, not in the one it was asked for on", W, "return self.terminal(self.menu_folder);", "return self.terminal(null);"),
    m("terminal-trash", "a terminal opens in the trash", W, ".terminal => if (!self.underTrash()) self.terminal(null)", ".terminal => self.terminal(null)"),
    m("terminal-safe", "a terminal gets a folder's name as it is shown", W, "self.host.vt.terminal(self.host.ctx, path)", "self.host.vt.terminal(self.host.ctx, names.safe(self.read_buf, path))"),
    m("terminal-silent", "a terminal that does not open is not told of", W, "            self.tell(\"Terminal did not open\", path, if (e == error.NoTools) \"The terminal program is missing.\" else jobs.explain(&b, e, \"\"));\n", "            _ = &b;\n            if (e == error.OutOfMemory) return;\n"),
    m("terminal-file", "a file's menu offers a terminal", W, "n == 1 and isFolder(self.list.entries[i])", "n == 1 and i < self.list.entries.len"),
    m("menu-keeps", "what is selected stays so for a menu on the empty part", R, "                    } else self.none();\n                    self.cb.menu", "                    }\n                    self.cb.menu"),
    m("bad-name", "a name that will not do is used", W, "if (names.wrong(text)) |bad| return self.tell(\"That name will not do\", text, names.why(bad));", ""),
    m("bad-offered", "a name that cannot be typed is offered", W, "if (names.wrong(text) == null) text else \"\"", "text"),
    m("close-leaves", "closing the window leaves the job alone", W, "        if (self.busy) self.host.vt.stop(self.host.ctx);\n        self.quit", "        self.quit"),
    m("moved-twice", "what was cut can be pasted again", W, "        if (self.kind == .move) {\n", "        if (false) {\n"),
    m("failure-silent", "what went wrong is not told", W, "        if (self.failures == 0) return;\n", "        if (self.failures == 0 or self.failures > 0) return;\n"),
    m("failure-raw", "the name in a failure is not made safe", W, "names.safe(&s, text), 250, b)", "std.fmt.bufPrint(&s, \"{s}\", .{text}) catch \"\", 250, b)"),
    m("stale-reader", "scrolling a text repaints nothing", W, "        self.reader.node.ui = &self.ui;\n"),
    m("button-keeps", "a button that was clicked keeps the keys", W, "        if (self.ui.n_overlays == 0 and self.naming == .none and !self.typing_address) self.ui.setFocus(self.kids[1]);\n", "        _ = self;\n"),
    m("jumps-up", "what goes leaves the first selected", W, "const place = if (same) self.list.cursor else 0;", "const place = if (same) self.list.cursor * 0 else 0;"),
    m("stays-reading", "keys change files while a text is shown", W, "            if (k.sym != sym.escape and k.sym != sym.backspace) return false;\n            self.closeReader();\n            return true;\n", "            if (k.sym == sym.escape or k.sym == sym.backspace) {\n                self.closeReader();\n                return true;\n            }\n"),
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
    root = os.path.join(work, "zfiles_ui")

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
