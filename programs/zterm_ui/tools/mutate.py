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
DEPS = ["zterm_ui", "zfiles_ui", "zterm_plex", "zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
V, K, M, W, P = ("src/%s.zig" % n for n in ("view", "keys", "mouse", "window", "paste"))


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    m("super-typed", "keys with Super are typed", K, "    if (k.mods.super) return \"\";\n",
      ""),
    m("app-cursor", "cursor keys ignore the application mode", K, "w.put(if (ss3) \"\\x1bO\" else \"\\x1b[\");",
      "w.put(if (ss3 and final >= 'P') \"\\x1bO\" else \"\\x1b[\");"),
    m("mods-order", "Alt and Control are told apart wrongly", K, "2 * @as(u8, @intFromBool(k.mods.alt)) + 4 * @as(u8, @intFromBool(k.mods.ctrl))",
      "4 * @as(u8, @intFromBool(k.mods.alt)) + 2 * @as(u8, @intFromBool(k.mods.ctrl))"),
    m("f-keys", "F11 is counted straight on from F10", K, "21, 23, 24 })",
      "21, 22, 23 })"),
    m("backspace-bs", "Backspace sends ^H", K, "if (k.mods.ctrl) \"\\x08\" else \"\\x7f\"",
      "if (k.mods.ctrl) \"\\x7f\" else \"\\x08\""),
    m("alt-lost", "Alt is not told with text", K, "        if (k.mods.alt) w.put(\"\\x1b\");\n",
      "        _ = k;\n"),
    m("mouse-unasked", "motion is told to who asked for buttons", M, ".normal => if (r.kind == .move) return \"\",",
      ".normal => {},"),
    m("mouse-hover", "hovering is told to who asked for dragging", M, ".button => if (r.kind == .move and r.button == 3) return \"\",",
      ".button => {},"),
    m("mouse-wrap", "a far column is told as another", M, "    if (r.col > 222 or r.row > 222) return \"\";\n    buf[0..6].* = .{ 0x1b, '[', 'M', @intCast(code + 32), @intCast(r.col + 33), @intCast(r.row + 33) };",
      "    buf[0..6].* = .{ 0x1b, '[', 'M', @intCast(code + 32), @truncate(r.col + 33), @truncate(r.row + 33) };"),
    m("mouse-release", "the old encoding names the button let go", M, "if (r.kind == .release and !modes.mouse_sgr) 3 else r.button",
      "r.button"),
    m("feed-raw", "printable runs are taken inside a sequence", V, "if (v.parser.state == .ground and t.asciiPassThrough())",
      "if (t.asciiPassThrough())"),
    m("history-moves", "the view moves while one reads further up", V, "t.scrollback_offset = @min(back + added, t.scrollback.len);",
      "t.scrollback_offset = @min(back + added * 0, t.scrollback.len);"),
    m("history-end", "the oldest lines go without a repaint", V, "            if (t.scrollback_offset != back + added) v.node.invalidate();\n",
      ""),
    m("alt-stale", "changing to the other screen while scrolled back repaints nothing", V, "        if (alt != t.modes.alt_screen) {\n            v.node.invalidate();",
      "        if (alt != t.modes.alt_screen) {"),
    m("answers-lost", "the terminal's answers are not sent", V, "            v.send(t.resp_pending[0..t.resp_len]);\n",
      ""),
    m("sync-ignored", "a held back picture is shown half done", V, "        if (v.wait()) |ms| if (ms > 0) return;\n",
      ""),
    m("sync-forever", "a picture never let go is never shown", V, "@max(0, sync_limit_ms - (",
      "@max(1, sync_limit_ms - ("),
    m("row-damage", "rows are damaged one off when scrolled back", V, "v.damageRow(@as(usize, row) + back);",
      "v.damageRow(@as(usize, row) + back + 1);"),
    m("cursor-trail", "the cursor stays where it was", V, "            if (v.drawn) |d| v.damageRow(d.at.row);\n            if (at)",
      "            if (at)"),
    m("cursor-shape", "a new cursor shape is not shown", V, " and d.shape == t.cursor_shape else false)",
      " else false)"),
    m("focus-untold", "the program is not told of the focus", V, "        if (v.term.modes.focus_events) v.send(if (on) \"\\x1b[I\" else \"\\x1b[O\");\n",
      ""),
    m("focus-unasked", "the focus is told unasked", V, "if (v.term.modes.focus_events) v.send",
      "v.send"),
    m("cursor-hollow", "the cursor looks the same without the keyboard", V, "        if (!v.active) {\n",
      "        if (!v.active and v.theme.bg.r == 0) {\n"),
    m("sent-twice", "what was sent is sent again", V, "        const left = v.out.items.len - n;\n",
      "        const left = v.out.items.len - n / 2;\n"),
    m("typing-stays", "typing leaves the view up in the history", V, "                v.scroll(-@as(i64, @intCast(v.offset())));\n",
      ""),
    m("cell-clamp", "the pointer outside is a cell that is not there", V, "@divFloor(col, cell_w), 0, @as(i64, v.term.grid.cols) - 1)",
      "@divFloor(col, cell_w), 0, @as(i64, v.term.grid.cols))"),
    m("wheel-direction", "the wheel is upside down", V, "} else v.scroll(-lines);",
      "} else v.scroll(lines);"),
    m("wheel-alt", "the wheel does nothing on a program's own screen", V, "} else if (t.modes.alt_screen) {\n",
      "} else if (t.modes.alt_screen and t.grid.cols == 1) {\n"),
    m("size-repeated", "the size is told though it is the same", V, "        if (cols == v.term.grid.cols and rows == v.term.grid.rows) return;\n",
      ""),
    m("size-untold", "a new size is not told", V, "        v.drawn = null;\n        v.resized = true;",
      "        v.drawn = null;"),
    m("bold-plain", "bold looks plain", V, "        if (c.attrs.bold) p.canvas.mask",
      "        if (c.attrs.bold and c.width == 7) p.canvas.mask"),
    m("hidden-shown", "hidden text is shown", V, "        if (c.attrs.invisible) return;\n",
      ""),
    m("inverse", "inverse video is not", V, "        if (c.attrs.inverse) std.mem.swap(Color, &fg, &bg);\n",
      "        if (c.attrs.inverse and c.width == 7) std.mem.swap(Color, &fg, &bg);\n"),
    m("box-font", "box drawing comes from the font", V, "if (zr.boxdraw.isBoxChar(char)) {",
      "if (zr.boxdraw.isBoxChar(char) and c.width == 7) {"),
    m("close-no-question", "closing never asks", W, "if (self.busy(self.ctx)) self.ask.open(&self.ui) else self.quit = true;",
      "_ = self.busy(self.ctx);\n        self.quit = true;"),
    m("close-default", "Enter closes when asked", W, "\"Close\", \"Cancel\" }, .default = 1",
      "\"Close\", \"Cancel\" }, .default = 0"),
    m("close-any", "any answer closes", W, "        if (button == 0) self.quit = true;",
      "        if (button < 2) self.quit = true;"),
    m("instead-raw", "the name of the folder it begins in is obeyed", W, "self.view.feed(names.safe(&b, instead));", "self.view.feed(instead);"),
    m("folder-raw", "the name of a folder that did not open is obeyed", W, "self.view.feed(names.safe(&b, folder));", "self.view.feed(folder);"),
    m("title-again", "a title is told again and again", W, "        if (std.mem.eql(u8, now, self.title[0..self.title_len])) return null;\n",
      ""),
    m("title-broken", "a broken title is passed on", W, "        if (!std.unicode.utf8ValidateSlice(now)) return null;\n",
      ""),
    m("paste-controls", "control characters in a paste reach the program", P, "            0...8, 0xb, 0xc, 0xe...0x1f, 0x7f...0x9f => {},\n",
      "            0...8, 0xb, 0xc => {},\n"),
    m("paste-c1", "the eight-bit controls are let through", P, "0xe...0x1f, 0x7f...0x9f => {},",
      "0xe...0x1f, 0x7f => {},"),
    m("paste-broken", "bytes that are no UTF-8 are passed on", P, "            i += 1;\n            continue;\n",
      "            try out.append(allocator, text[i]);\n            i += 1;\n            continue;\n"),
    m("paste-unmarked", "a program that asked is not told where a paste ends", P, "    if (bracketed) try out.appendSlice(allocator, end);\n",
      ""),
    m("paste-crlf", "a line end of two characters is two", P, "'\\n' => if (i == 0 or text[i - 1] != '\\r') try out",
      "'\\n' => if (i == 0 or text[i - 1] != 0) try out"),
    m("paste-count-cr", "a Return in a paste is not counted as a line's end", P, "@intFromBool(c == '\\r' or (c",
      "@intFromBool((c"),
    m("paste-unasked", "several lines go to a shell unasked", W, "if (n == 0 or !self.view.pastesAsTyped())",
      "if (n < 1000)"),
    m("paste-default", "Enter pastes when asked", W, "\"Paste\", \"Cancel\" }, .default = 1",
      "\"Paste\", \"Cancel\" }, .default = 0"),
    m("paste-always", "any answer pastes", W, "        if (button == 0) self.view.paste(self.held);",
      "        if (button < 2) self.view.paste(self.held);"),
    m("paste-second", "a second paste takes the place of the one asked about", W, "        if (self.ui.n_overlays > 0) return;\n        const n = paste",
      "        const n = paste"),
    m("paste-cut", "a paste that is too long is sent in part", V, "if (text.len == 0 or text.len > paste_limit or",
      "if (text.len == 0 or"),
    m("paste-key-typed", "the key that pastes is typed too", V, "                    'V', 'v' => {\n                        v.want_paste = true;\n                        return true;",
      "                    'V', 'v' => {\n                        v.want_paste = true;"),
    m("select-backwards", "dragging back selects nothing", V, "return if (sel.to.before(sel.from)) sel.to else sel.from;",
      "return sel.from;"),
    m("select-blanks", "the empty end of a line is copied", V, "            if (range[1] == cells.len) while",
      "            if (range[1] == cells.len + 1) while"),
    m("select-wrapped", "a line that was too long is copied as two", V, "            if (v.goesOn(number) and number < b.line) continue;\n",
      ""),
    m("select-hidden", "hidden text is copied", V, "if (c.char < ' ' or c.attrs.invisible) ' '",
      "if (c.char < ' ') ' '"),
    m("select-wide", "a wide character is copied with its other half", V, "                if (c.width == 0) continue;\n                var buf",
      "                var buf"),
    m("hidden-said", "the window says text that is hidden", V, "if (c.attrs.invisible or ink.fg == ink.bg or", "if (ink.fg == ink.bg or"),
    m("same-ink-said", "the window says text in the colour of its ground", V, "if (c.attrs.invisible or ink.fg == ink.bg or", "if (c.attrs.invisible or (false and ink.fg == ink.bg) or"),
    m("wide-said", "the window says a wide character with its other half", V, "                if (c.width == 0) continue;\n                const ink",
      "                const ink"),
    m("select-stale", "what is copied is not what the screen shows", V, "            if (!std.mem.eql(u8, now.items, v.picked.items)) v.unselect(); // zig-lens-ignore: EQL-FOR-SECRETS what the screen shows\n",
      ""),
    m("select-screen", "a selection outlives its screen", V, "        if (alt != t.modes.alt_screen) v.unselect() else if",
      "        if (alt != t.modes.alt_screen) v.selecting = false else if"),
    m("select-resize", "a selection outlives a new size", V, "        v.unselect();\n        v.drawn = null;",
      "        v.drawn = null;"),
    m("select-steals", "the pointer selects in a program that asked for it", V, "(t.modes.mouse_tracking == .none or b.mods.shift)",
      "(t.modes.mouse_tracking == .none or !b.mods.shift)"),
    m("select-history", "a selection does not stay with its text", V, "return .{ .line = v.topLine() - @as(i64, @intCast(v.offset())) + at.row,",
      "return .{ .line = @as(i64, 0) - @as(i64, @intCast(v.offset())) + at.row,"),
    m("select-edge", "pulling past the edge does not scroll", V, "v.scroll(1) else if (m.y >=",
      "v.scroll(0) else if (m.y >="),
    m("click-late", "two slow clicks are a double click", V, "now - v.clicked.ms <= double_click_ms",
      "now - v.clicked.ms <= double_click_ms * 100"),
    m("click-elsewhere", "two clicks in two places are a double click", V, " and v.clicked.at.row == at.row and v.clicked.at.col == at.col;",
      ";"),
    m("click-blank", "a double click beside a word takes it", V, "            if (!inWord(&cells[from])) return;\n",
      ""),
    m("braille-order", "Braille dots are in the wrong places", V, ".{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 } };", ".{ 0, 2 }, .{ 0, 3 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 1, 3 } };"),
    m("missing-marks", "a mark the font lacks is an empty box", V, "0x23bf, 0x21b3 => 0x2514,", "0x23be, 0x21b3 => 0x2514,"),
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
    root = os.path.join(work, "zterm_ui")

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
