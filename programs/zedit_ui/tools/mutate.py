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
DEPS = ["zedit_ui", "zsettings_ui", "zedit", "zfiles_ui", "zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
L, A, F, W = ("src/%s.zig" % n for n in ("lines", "area", "file", "window"))


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    m("segment-empty", "a row begins at the end of a line", L, "(row.start > at or row.start == row.line_end)", "(row.start > at)"),
    m("segment-letter", "a line is cut inside a character", L, "            if (b & 0xc0 != 0x80) break;\n", "            if (b != 0) break;\n"),
    m("blank-breaks", "a blank past the edge begins a row", L, "if (!blank and c.cols > 0 and", "if (c.cols > 0 and"),
    m("words-cut", "words are cut at the edge", L, "return fits orelse c.off;", "return c.off;"),
    m("return-shown", "the return before a line's end is part of the line", L, "if (next_line != null and end > from and", "if (next_line != null and end < from and"),
    m("mark-shown", "a byte order mark is shown", L, "if (line == 0) l.origin else", "if (line == 0) 0 else"),
    m("inside-letter", "a click goes between a letter and its mark", L, "return l.inRow(row, l.whole(off, row));", "return l.inRow(row, off);"),
    m("row-end-next", "End goes to the next row", L, "if (off < row.end or row.last()) return off;", "if (off <= row.end or row.last()) return off;"),
    m("goal-forgotten", "going through a short line forgets the cell", A, "        self.goal = goal;\n"),
    m("mark-erased", "a byte order mark can be erased", A, "const other = @max(where(self.doc, at), self.origin);", "const other = where(self.doc, at);"),
    m("left-of-selection", "Left goes on from the cursor, not from what is selected", A, "if (!extend and !self.sel.isEmpty()) return", "if (extend and !self.sel.isEmpty()) return"),
    m("paste-raw", "what is pasted keeps its ends of lines", A, "const stop = std.mem.indexOfAnyPos(u8, text, i, \"\\r\\n\") orelse text.len;", "const stop = text.len;"),
    m("paste-binary", "anything can be pasted", A, "if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return self.refuse(.not_text);"),
    m("read-only-typed", "a file that is read only can be typed into", A, "        if (self.read_only) return self.refuse(.read_only);\n        if (self.doc.len() - (to", "        if (self.doc.len() - (to"),
    m("too-large-typed", "a text may grow past the limit", A, " > self.limit and with.len > to - from) return", " > self.limit and with.len < 0 + to - from) return"),
    m("enter-bare", "a new line does not keep the blanks", A, "while (n < nl.len + got and", "while (n + got < nl.len and"),
    m("indent-reached", "a line that is only reached is indented", A, "t.lineStart(last).? == self.sel.to()) last -= 1;", "t.lineStart(last).? > self.sel.to()) last -= 1;"),
    m("row-stale", "a row that is another is not drawn again", A, "            if (sum != self.drawn[i]) if", "            if (sum != self.drawn[i] and i != 3) if"),
    m("cursor-stale", "the cursor's going is not drawn", A, "            if (self.hasCursor(row)) self.sel.head - row.start + 1 else 0,\n", "            0,\n"),
    m("bar-stale", "the scroll bar is not drawn again", A, "        if (bars != self.drawn[max_rows]) if", "        if (bars == 1) if"),
    m("triple", "three clicks are two", A, "self.clicked.times % 3 + 1", "self.clicked.times % 2 + 1"),
    m("menu-moves", "the menu on what is selected unselects it", A, "if (off < self.sel.from() or off > self.sel.to()) self.move", "if (off <= self.doc.len()) self.move"),
    m("pull-on", "the view goes on by itself after the button is let go", A, "        if (!pressed) {\n            self.held = .nothing;\n", "        if (!pressed) {\n"),
    m("raw-told", "a text is told with what is in it", A, "const t = c.spell(&s);", "const t = std.fmt.bufPrint(&s, \"{u}\", .{c.unit.cp}) catch \"\";"),
    m("nul-opened", "a file with NULs is opened", F, "        if (std.mem.indexOfScalar(u8, part, 0) != null) return false;\n"),
    m("cut-refused", "a character between two parts is taken for damage", F, "            return if (n > k) k else 0;", "            return if (n > k + 9) k else 0;"),
    m("pipe-opened", "a pipe is opened", F, "        if (now.kind != .file) return", "        if (now.kind == .dir) return"),
    m("unwritable", "a file one may not write to is opened to edit", F, ".read_only = !self.writable(path) }", ".read_only = false }"),
    m("other-key", "a link and its file have two journals", F, "return Journal.keyFor(fs_mod.resolve(self.env.fs, path, &b) catch path);", "_ = &b;\n        _ = self;\n        return Journal.keyFor(path);"),
    m("kept-late", "unsaved text is kept only after a pause", F, "return @min(self.last_edit + quiet_ms, f + latest_ms) -| now;", "return self.last_edit + quiet_ms -| now + f - f;"),
    m("kept-not", "unsaved text is not kept", F, "        self.first_unkept = null;\n        self.journal.flush(&self.doc);\n", "        self.first_unkept = null;\n"),
    m("forget-not", "text that was not wanted is offered again", F, "    pub fn forget(self: *File) void {\n        self.journal.clear();\n", "    pub fn forget(self: *File) void {\n"),
    m("theirs-gone", "a file that somebody changed is written over", F, "            .overwrite = how.over,", "            .overwrite = true,"),
    m("end-silent", "a program that is told to end keeps nothing", F, "        if (self.unsaved()) self.journal.flush(&self.doc);\n", "        if (self.unsaved() and self.read_only) self.journal.flush(&self.doc);\n"),
    m("close-unasked", "closing loses what is unsaved", W, "        if (!self.file.unsaved()) {\n", "        if (!self.file.unsaved() or self.file.path != null) {\n"),
    m("close-default", "Enter is no to saving", W, "&.{ \"Save\", \"Don't save\", \"Cancel\" }, 0)", "&.{ \"Save\", \"Don't save\", \"Cancel\" }, 1)"),
    m("close-failed", "the window closes though it was not saved", W, "            self.closes = false;\n            self.dropTarget();\n            return self.relabel();", "            if (self.closes) self.quit = true;\n            self.dropTarget();\n            return self.relabel();"),
    m("close-later", "a window that was not closed closes by a later saving", W, "        if (k.sym == sym.escape) {\n            self.closes = false;\n", "        if (k.sym == sym.escape) {\n"),
    m("theirs-default", "Enter is yes to writing over somebody's changes", W, "\"Load theirs\", \"Cancel\" }, 2)", "\"Load theirs\", \"Cancel\" }, 0)"),
    m("replace-default", "Enter is yes to replacing a file", W, "&.{ \"Replace\", \"Cancel\" }, 1)", "&.{ \"Replace\", \"Cancel\" }, 0)"),
    m("replace-unasked", "a name that is taken is not asked about", F, "            .expect = if (other) null else self.identity,\n            .overwrite = how.over,", "            .expect = self.identity,\n            .overwrite = how.over or other,"),
    m("failure-silent", "what went wrong with saving is not told", W, "self.askAbout(.told, \"Not saved\"", "if (e == error.Loop) self.askAbout(.told, \"Not saved\""),
    m("name-raw", "a name is shown with what is in it", W, "const safe = names.safe(&s, rest);", "const safe = std.fmt.bufPrint(&s, \"{s}\", .{rest}) catch \"\";"),
    m("title-raw", "the title has a name with what is in it", W, "names.safe(&b, self.called()), if", "std.fmt.bufPrint(&b, \"{s}\", .{self.called()}) catch \"\", if"),
    m("search-stale", "a search goes on in a text that has changed", W, "        // A search goes by a text that stays as it is.\n        self.endFind();\n"),
    m("search-hangs", "Esc does not end a search", W, "            if (self.finder != null or self.replacer != null) {\n                self.endFind();\n                self.area.moved();\n                self.say(\"Stopped.\", .{});\n            } else if", "            if"),
    m("state-naming", "a text that still needs a name counts as kept", W, "self.ui.n_overlays > 0 or naming) .asking", "self.ui.n_overlays > 0 or (naming and self.quit)) .asking"),
    m("state-menu", "an open menu keeps the window from asking", W, "        if (self.ui.isOpen(self.menu.widget())) self.menu.close(&self.ui);\n        if (self.ui.n_overlays > 0) return;\n", "        if (self.ui.n_overlays > 0) return;\n"),
    m("replace-other", "what was selected by hand is replaced", W, "std.meta.eql(m, self.area.sel) and !m.isEmpty()", "!self.area.sel.isEmpty() and !m.isEmpty()"),
    m("replace-memory", "a replacement may take any amount of memory", W, "return @min(search_slice, file_mod.largest / @max(1, with) * query + 1);", "return if (with + query > 0) search_slice else 1;"),
    m("replace-huge", "replacing makes a text past the limit", W, "        if (d.len() > file_mod.largest) {\n", "        if (d.len() > 64 * file_mod.largest) {\n"),
    m("replace-half", "a replacing that is stopped leaves what it did", W, "            r.cancel(&self.file.doc);\n"),
    m("replace-read-only", "what is read only is replaced in", W, "    fn replaceEvery(self: *Window) void {\n        if (self.file.read_only) return refused(self, .read_only);\n", "    fn replaceEvery(self: *Window) void {\n"),
    m("view-damaged", "any size in the settings is taken", "src/view.zig", "size[0] < '1' + sizes.len", "size[0] < 255"),
    m("view-others", "the other lines of the settings are lost", "src/view.zig", "const one = try prefs.withValue(a, text, ", "const one = try prefs.withValue(a, text[text.len..], "),
    m("view-silent", "a choice that is not kept is not told", W, "if (!self.host.vt.remember(self.host.ctx, text)) self.say", "if (!self.host.vt.remember(self.host.ctx, text) and self.quit) self.say"),
    m("later-lost", "\"Later\" throws the text away", W, "                        self.file.leave();\n", "                        self.file.discard();\n"),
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
    root = os.path.join(work, "zedit_ui")

    def run():
        code, out, hung = limited([zig, "build", "test", "-j2"], root, 400)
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
