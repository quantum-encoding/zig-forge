//! Tier-1 externally-anchored VT conformance tests.
//!
//! Golden-rule compliance (repo CLAUDE.md): inputs AND expected outputs come
//! from sources we didn't write —
//!   [esctest]  George Nachman's esctest suite (github.com/gnachman/esctest),
//!              the de-facto xterm-conformance harness (iTerm2/xterm CI).
//!              Test names cited per case.
//!   [ctlseqs]  xterm's ctlseqs.txt (Thomas Dickey), the normative description
//!              of DECAWM deferred wrap, DECSC/DECRC state, and 1049 alt
//!              screen semantics.
//!   [ECMA-48]  §8.3.64/8.3.26/8.3.41 for ICH/DCH/ECH cell arithmetic.
//!
//! Every case drives bytes through the REAL parser (Pane.processOutput) —
//! no direct Terminal method calls — so the parser dispatch is under test too.

const std = @import("std");
const session = @import("session.zig");

const Harness = struct {
    sess: *session.Session,

    fn init(rows: u16, cols: u16) !Harness {
        const rect = session.Rect{ .x = 0, .y = 0, .width = cols, .height = rows };
        return .{ .sess = try session.Session.init(std.testing.allocator, "vt", rect, 100) };
    }
    fn deinit(self: *Harness) void {
        self.sess.deinit();
    }
    fn feed(self: *Harness, bytes: []const u8) void {
        self.sess.getActiveWindow().getActivePane().processOutput(bytes);
    }
    fn term(self: *Harness) *session.Pane {
        return self.sess.getActiveWindow().getActivePane();
    }
    fn charAt(self: *Harness, row: u16, col: u16) u21 {
        return self.term().terminal.grid.getCellConst(row, col).char;
    }
    fn cursor(self: *Harness) struct { row: u16, col: u16 } {
        const c = self.term().terminal.cursor;
        return .{ .row = c.row, .col = c.col };
    }
    /// The reply queue the emulator owes the app, read-and-clear (what the
    /// host drains via zterm_take_responses).
    fn takeResp(self: *Harness) []const u8 {
        const t = &self.term().terminal;
        const out = t.resp_pending[0..t.resp_len];
        t.resp_len = 0;
        return out;
    }
    /// A row's text with trailing blanks trimmed (esctest's screen comparison).
    fn rowText(self: *Harness, row: u16, buf: []u8) []const u8 {
        const grid = &self.term().terminal.grid;
        var len: usize = 0;
        var col: u16 = 0;
        while (col < grid.cols) : (col += 1) {
            const ch = grid.getCellConst(row, col).char;
            if (ch == 0) continue;
            buf[len] = if (ch < 0x80) @intCast(ch) else '?';
            len += 1;
        }
        while (len > 0 and buf[len - 1] == ' ') len -= 1;
        return buf[0..len];
    }
};

// ── DECAWM deferred wrap ────────────────────────────────────────────────────

test "esctest DECAWM: printing the last column leaves the cursor ON it (deferred wrap)" {
    // esctest: test_DECAWM_OnRespectsLeftRightMargin / wrap tests — after
    // filling the line, CPR reports the LAST column, not column 1 of the next
    // row; the wrap is pending, not taken.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij"); // exactly 10 = full row
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row);
    try std.testing.expectEqual(@as(u16, 9), h.cursor().col);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("abcdefghij", h.rowText(0, &buf));
}

test "esctest DECAWM: the NEXT printable takes the deferred wrap" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghijK");
    try std.testing.expectEqual(@as(u16, 1), h.cursor().row);
    try std.testing.expectEqual(@as(u16, 1), h.cursor().col);
    try std.testing.expectEqual(@as(u21, 'K'), h.charAt(1, 0));
    try std.testing.expectEqual(@as(u21, 'j'), h.charAt(0, 9)); // row 0 intact
}

test "esctest DECAWM: CR after filling the line stays on the SAME row" {
    // esctest test_DECAWM_NoLineWrapOnTabWithLeftRightMargin family: control
    // characters cancel the pending wrap instead of taking it.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij\rX");
    try std.testing.expectEqual(@as(u21, 'X'), h.charAt(0, 0)); // overwrote 'a'
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Xbcdefghij", h.rowText(0, &buf));
}

test "esctest DECAWM: CUP cancels the pending wrap" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij"); // pending
    h.feed("\x1b[1;10H"); // CUP to the same last column
    h.feed("Z"); // must OVERWRITE column 10, not wrap
    try std.testing.expectEqual(@as(u21, 'Z'), h.charAt(0, 9));
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row);
}

test "ctlseqs DECAWM off: printables overwrite the last column in place" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("\x1b[?7l"); // DECAWM off
    h.feed("abcdefghijKLM"); // K,L,M all land on the last cell
    try std.testing.expectEqual(@as(u21, 'M'), h.charAt(0, 9));
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row);
    h.feed("\x1b[?7h");
}

test "esctest DECSC/DECRC: restore brings back the pending-wrap state" {
    // esctest test_DECRC_ResetsPendingWrap-adjacent: xterm's saved cursor
    // includes the wrap flag.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij"); // pending wrap armed
    h.feed("\x1b7"); // DECSC
    h.feed("\x1b[3;1Hxyz"); // move away, print
    h.feed("\x1b8"); // DECRC → last column, wrap pending again
    h.feed("Q"); // takes the wrap
    try std.testing.expectEqual(@as(u21, 'Q'), h.charAt(1, 0));
}

// ── wide characters ─────────────────────────────────────────────────────────

test "esctest wide char at the last column wraps whole (never split)" {
    // esctest: DoubleWidth tests — a CJK glyph with one column left moves to
    // the next line; the abandoned last cell is blanked.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghi"); // cursor on col 9 (last), 9 cells used
    h.feed("\u{4E2D}"); // 中 needs 2 columns
    try std.testing.expectEqual(@as(u21, ' '), h.charAt(0, 9)); // spacer
    try std.testing.expectEqual(@as(u21, 0x4E2D), h.charAt(1, 0));
    try std.testing.expectEqual(@as(u2, 2), h.term().terminal.grid.getCellConst(1, 0).width);
    try std.testing.expectEqual(@as(u2, 0), h.term().terminal.grid.getCellConst(1, 1).width);
}

test "UAX-11: emoji are width 2 (renderers and the shell's wcwidth must agree)" {
    // Unicode 15 EastAsianWidth.txt lists U+1F680 (rocket) and U+231A (watch)
    // as `W`. Width-1 emoji made the Metal consumers overlap the glyph with
    // the next cell and drift the cursor vs the shell.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("\u{1F680}\u{231A}x");
    try std.testing.expectEqual(@as(u2, 2), h.term().terminal.grid.getCellConst(0, 0).width);
    try std.testing.expectEqual(@as(u2, 0), h.term().terminal.grid.getCellConst(0, 1).width);
    try std.testing.expectEqual(@as(u2, 2), h.term().terminal.grid.getCellConst(0, 2).width);
    try std.testing.expectEqual(@as(u21, 'x'), h.charAt(0, 4));
    try std.testing.expectEqual(@as(u16, 5), h.cursor().col);
}

test "combining characters do not advance the cursor" {
    // esctest: combining-mark tests — U+0301 after 'e' must not move the
    // cursor (we drop the mark; composing is out of scope, mis-advancing is a bug).
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("e\u{0301}x");
    try std.testing.expectEqual(@as(u21, 'e'), h.charAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'x'), h.charAt(0, 1));
    try std.testing.expectEqual(@as(u16, 2), h.cursor().col);
}

// ── alternate screen (DECSET 1049) ──────────────────────────────────────────

test "ctlseqs 1049: primary content is restored byte-exact on exit" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("primary line\r\nsecond");
    h.feed("\x1b[?1049h"); // save cursor + alt screen
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("", h.rowText(0, &buf)); // alt starts blank
    // 1049 does NOT home the cursor (it stays where the primary left it);
    // real fullscreen apps CUP themselves — do the same before writing.
    h.feed("\x1b[H");
    h.feed("ALT CONTENT");
    try std.testing.expectEqualStrings("ALT CONTENT", h.rowText(0, &buf));
    h.feed("\x1b[?1049l"); // back to primary + restore cursor
    try std.testing.expectEqualStrings("primary line", h.rowText(0, &buf));
    try std.testing.expectEqualStrings("second", h.rowText(1, &buf));
}

test "ctlseqs 1049: cursor position is saved on enter and restored on exit" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[2;7H"); // row 1, col 6 (0-based)
    h.feed("\x1b[?1049h");
    h.feed("\x1b[5;1Hxxxxx"); // move around in alt
    h.feed("\x1b[?1049l");
    try std.testing.expectEqual(@as(u16, 1), h.cursor().row);
    try std.testing.expectEqual(@as(u16, 6), h.cursor().col);
}

// ctlseqs DECSET/DECRST: "47 → Use Alternate Screen Buffer" / "Use Normal
// Screen Buffer"; "1047 → Use Alternate Screen Buffer" / "Use Normal Screen
// Buffer ... Clear the screen first if in the Alternate Screen Buffer";
// "1049 → Save cursor as in DECSC ... switch to the Alternate Screen Buffer,
// clearing it first". xterm has ONE alternate buffer: 47 never clears it.

test "ctlseqs 47: a plain switch — primary restored, no cursor save, alt buffer kept" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    h.feed("primary\x1b[3;5H"); // cursor row 2, col 4
    h.feed("\x1b[?47h");
    try std.testing.expect(h.term().terminal.modes.alt_screen);
    try std.testing.expectEqualStrings("", h.rowText(0, &buf)); // nothing drawn here yet
    h.feed("\x1b[1;1HALT47"); // cursor ends row 0, col 5
    h.feed("\x1b[?47l");
    try std.testing.expect(!h.term().terminal.modes.alt_screen);
    try std.testing.expectEqualStrings("primary", h.rowText(0, &buf));
    // No DECRC: the cursor is where the alternate screen left it.
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row);
    try std.testing.expectEqual(@as(u16, 5), h.cursor().col);
    // The alternate buffer still holds what was drawn on it.
    h.feed("\x1b[?47h");
    try std.testing.expectEqualStrings("ALT47", h.rowText(0, &buf));
    h.feed("\x1b[?47l");
    try std.testing.expectEqualStrings("primary", h.rowText(0, &buf));
}

test "ctlseqs 1047: the alternate buffer is cleared on the way out, not the way in" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    h.feed("primary");
    h.feed("\x1b[?47h\x1b[HKEPT\x1b[?47l"); // leave content in the alt buffer
    h.feed("\x1b[?1047h");
    try std.testing.expectEqualStrings("KEPT", h.rowText(0, &buf)); // 1047h does not clear
    h.feed("\x1b[HDRAWN");
    h.feed("\x1b[?1047l");
    try std.testing.expectEqualStrings("primary", h.rowText(0, &buf));
    h.feed("\x1b[?47h"); // what 1047l left behind: nothing
    try std.testing.expectEqualStrings("", h.rowText(0, &buf));
    h.feed("\x1b[?47l");
}

test "ctlseqs 1049 clears the alternate buffer a 47 exit kept" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    h.feed("\x1b[?47h\x1b[HKEPT\x1b[?47l");
    h.feed("\x1b[?1049h");
    try std.testing.expectEqualStrings("", h.rowText(0, &buf));
    h.feed("\x1b[?1049l");
}

test "RIS inside the alternate screen returns to the primary and frees the alternate" {
    // std.testing.allocator fails this test on a leak: an RIS that reset only
    // the mode flag would leave the alternate grid on screen as "primary",
    // and the next 1049h would stash it over the real primary, leaking it.
    var h = try Harness.init(5, 20);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    h.feed("\x1b[?47h\x1b[HKEPT\x1b[?47l"); // a kept alternate buffer too
    h.feed("\x1b[?1049h\x1b[HALT");
    h.feed("\x1bc"); // RIS
    try std.testing.expect(!h.term().terminal.modes.alt_screen);
    try std.testing.expect(h.term().terminal.alt_grid == null);
    try std.testing.expect(h.term().terminal.kept_alt == null);
    try std.testing.expectEqualStrings("", h.rowText(0, &buf));
    h.feed("main\x1b[?1049h\x1b[?1049l");
    try std.testing.expectEqualStrings("main", h.rowText(0, &buf));
}

test "a kept alternate buffer follows a resize" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    h.feed("\x1b[?47h\x1b[HKEPT\x1b[?47l");
    try h.term().resize(.{ .x = 0, .y = 0, .width = 30, .height = 8 });
    h.feed("\x1b[?47h");
    try std.testing.expectEqual(@as(u16, 8), h.term().terminal.grid.rows);
    try std.testing.expectEqual(@as(u16, 30), h.term().terminal.grid.cols);
    try std.testing.expectEqualStrings("KEPT", h.rowText(0, &buf));
    h.feed("\x1b[8;30HZ"); // the last cell exists
    try std.testing.expectEqual(@as(u21, 'Z'), h.charAt(7, 29));
}

test "alt screen writes never leak into primary scrollback" {
    var h = try Harness.init(3, 10);
    defer h.deinit();
    const before = h.term().terminal.scrollback.len;
    h.feed("\x1b[?1049h");
    h.feed("l1\r\nl2\r\nl3\r\nl4\r\nl5\r\n"); // scrolls the ALT screen
    h.feed("\x1b[?1049l");
    try std.testing.expectEqual(before, h.term().terminal.scrollback.len);
}

// ── ECMA-48 editing functions ───────────────────────────────────────────────

test "ECMA-48 ICH: inserted blanks shift the tail right, last cells fall off" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij\x1b[1;3H\x1b[2@"); // ICH 2 at col 3
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ab  cdefgh", h.rowText(0, &buf));
}

test "ECMA-48 DCH: deleted cells pull the tail left, blanks fill the end" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij\x1b[1;3H\x1b[2P"); // DCH 2 at col 3
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("abefghij", h.rowText(0, &buf));
}

test "ECMA-48 ECH: erases N cells in place without moving the tail" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcdefghij\x1b[1;3H\x1b[2X"); // ECH 2 at col 3
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ab  efghij", h.rowText(0, &buf));
}

// ── OSC / string terminators ────────────────────────────────────────────────

test "ctlseqs OSC terminated by ST (ESC backslash) sets the title and prints NOTHING" {
    // xterm ctlseqs: OSC strings end with BEL or ST (ESC \). The old parser
    // returned to ground on the ESC, so the trailing '\' printed into the
    // grid after every tmux/iTerm2-style title write.
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b]0;mytitle\x1b\\X");
    const t = &h.term().terminal;
    try std.testing.expectEqualStrings("mytitle", t.title[0..t.title_len]);
    try std.testing.expectEqual(@as(u21, 'X'), h.charAt(0, 0)); // no stray backslash
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("X", h.rowText(0, &buf));
}

test "ctlseqs OSC terminated by BEL behaves identically" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b]0;beltitle\x07Y");
    const t = &h.term().terminal;
    try std.testing.expectEqualStrings("beltitle", t.title[0..t.title_len]);
    try std.testing.expectEqual(@as(u21, 'Y'), h.charAt(0, 0));
}

// ── CSI parameter grammar ───────────────────────────────────────────────────

test "ECMA-48 CUP with a leading empty parameter: ESC[;5H is row-default col-5" {
    // esctest CUP default-parameter cases: an empty first param means default
    // (row 1), and the 5 belongs to the SECOND parameter (column).
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[3;3H"); // park somewhere first
    h.feed("\x1b[;5H");
    try std.testing.expectEqual(@as(u16, 0), h.cursor().row); // default row 1
    try std.testing.expectEqual(@as(u16, 4), h.cursor().col); // column 5
}

test "ECMA-48 colon sub-parameters do not corrupt following params" {
    // SGR 4:3 (curly underline) and 38:2::r:g:b use ':' SUB-parameters
    // (ECMA-48 §5.4.2). Promoting them to top-level params made everything
    // after them mis-parse: sub-params belong to their parameter, and the
    // params AFTER the colon-carrying one must still land correctly.
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[4:3;1mZ"); // underline(with subparam) ; bold
    const cell = h.term().terminal.grid.getCellConst(0, 0);
    try std.testing.expectEqual(@as(u21, 'Z'), cell.char);
    try std.testing.expect(cell.attrs.bold); // the ;1 survived the 4:3
}

// ── SGR extended colour (xterm ctlseqs "SGR", ITU T.416) ────────────────────

const terminal = @import("terminal.zig");

/// The cell `text` lands in after `sgr` is applied on a fresh 3x30 screen.
fn sgrCell(sgr: []const u8) !terminal.Cell {
    var h = try Harness.init(3, 30);
    defer h.deinit();
    h.feed(sgr);
    h.feed("Z");
    return h.term().terminal.grid.getCellConst(0, 0).*;
}

fn expectRgb(c: terminal.CellColor, r: u8, g: u8, b: u8) !void {
    switch (c) {
        .rgb => |v| {
            try std.testing.expectEqual(r, v.r);
            try std.testing.expectEqual(g, v.g);
            try std.testing.expectEqual(b, v.b);
        },
        else => return error.NotRgb,
    }
}

fn expectIndexed(c: terminal.CellColor, n: u8) !void {
    switch (c) {
        .indexed => |v| try std.testing.expectEqual(n, v),
        else => return error.NotIndexed,
    }
}

test "ctlseqs SGR 38/48: colon form, with and without the colour-space id" {
    // ctlseqs: "38:2:Pi:Pr:Pg:Pb Set foreground color using RGB values ...
    // The color space identifier Pi is ignored"; "38:5:Ps ... indexed color".
    // `38:2::r:g:b` (empty Pi) is what kitty/foot-style apps emit; `38:2:r:g:b`
    // (no Pi) is the other spelling in the wild.
    try expectRgb((try sgrCell("\x1b[38:2::10:20:30m")).fg, 10, 20, 30);
    try expectRgb((try sgrCell("\x1b[38:2:0:10:20:30m")).fg, 10, 20, 30);
    try expectRgb((try sgrCell("\x1b[38:2:10:20:30m")).fg, 10, 20, 30);
    try expectRgb((try sgrCell("\x1b[48:2::1:2:3m")).bg, 1, 2, 3);
    try expectIndexed((try sgrCell("\x1b[38:5:123m")).fg, 123);
    try expectIndexed((try sgrCell("\x1b[48:5:7m")).bg, 7);
    // The konsole-compatible semicolon form still works.
    try expectRgb((try sgrCell("\x1b[38;2;10;20;30m")).fg, 10, 20, 30);
    try expectIndexed((try sgrCell("\x1b[48;5;200m")).bg, 200);
}

test "ctlseqs SGR: a colon-form colour leaves the parameters after it alone" {
    // The sub-parameters are the colour's own; the `;1` / `;4` that follow
    // are ordinary SGR parameters (the semicolon form, by contrast, eats the
    // parameters after it, so a `;1` there would be read as a component).
    const a = try sgrCell("\x1b[38:2::1:2:3;1m");
    try expectRgb(a.fg, 1, 2, 3);
    try std.testing.expect(a.attrs.bold);
    const b = try sgrCell("\x1b[38:5:9;48:2::4:5:6;4m");
    try expectIndexed(b.fg, 9);
    try expectRgb(b.bg, 4, 5, 6);
    try std.testing.expect(b.attrs.underline);
}

test "ctlseqs SGR: each sequence's sub-parameters are its own" {
    // The parser keeps one sub-parameter table; a sequence must never see
    // the sub-parameters a previous one left in it.
    try expectRgb((try sgrCell("\x1b[38:5:9m\x1b[38:2::1:2:3m")).fg, 1, 2, 3);
    try expectIndexed((try sgrCell("\x1b[48:2::1:2:3m\x1b[48:5:7m")).bg, 7);
    try std.testing.expect(!(try sgrCell("\x1b[4:3m\x1b[4:0m")).attrs.underline);
}

test "kitty underline styles: 4:n is an underline, 4:0 turns it off" {
    // kitty's "Colored and styled underlines": 4:0 none, 4:1 straight,
    // 4:2 double, 4:3 curly, 4:4 dotted, 4:5 dashed.
    try std.testing.expect((try sgrCell("\x1b[4:3m")).attrs.underline);
    try std.testing.expect((try sgrCell("\x1b[4:1m")).attrs.underline);
    try std.testing.expect((try sgrCell("\x1b[4m")).attrs.underline);
    try std.testing.expect(!(try sgrCell("\x1b[4m\x1b[4:0m")).attrs.underline);
}

test "SGR 58 (underline colour) consumes its arguments in either form" {
    // `58;2;255;0;0` read as separate SGR codes would be dim (2) and then a
    // full reset (0), dropping the bold before it.
    try std.testing.expect((try sgrCell("\x1b[1;58;2;255;0;0m")).attrs.bold);
    try std.testing.expect(!(try sgrCell("\x1b[1;58;2;255;0;0m")).attrs.dim);
    try std.testing.expect((try sgrCell("\x1b[1;58:2::255:0:0m")).attrs.bold);
}

test "out-of-range SGR colours and ED/EL modes are ignored, never a crash" {
    // A component past 255 names no colour (xterm ignores it). Narrowing the
    // u16 param to u8 with @intCast is a safety panic in Debug/ReleaseSafe:
    // any program in a pane could take the whole server down with one printf.
    try std.testing.expect((try sgrCell("\x1b[38;5;300m")).fg == .default);
    try std.testing.expect((try sgrCell("\x1b[38;2;300;0;0m")).fg == .default);
    try std.testing.expect((try sgrCell("\x1b[48:2::0:999:0m")).bg == .default);
    try std.testing.expect((try sgrCell("\x1b[38:5:65535m")).fg == .default);
    // The semicolon form still consumes its arguments: the 1 after is bold.
    try std.testing.expect((try sgrCell("\x1b[38;5;300;1m")).attrs.bold);
    var h = try Harness.init(3, 10);
    defer h.deinit();
    h.feed("abc\x1b[256J\x1b[300K\x1b[65535J");
    try std.testing.expectEqual(@as(u21, 'a'), h.charAt(0, 0)); // nothing erased
}

// ── erase display / scrollback ──────────────────────────────────────────────

test "ctlseqs ED 3 clears scrollback, ED 2 does not" {
    var h = try Harness.init(3, 10);
    defer h.deinit();
    h.feed("a\r\nb\r\nc\r\nd\r\ne\r\n"); // force scrollback
    try std.testing.expect(h.term().terminal.scrollback.len > 0);
    h.feed("\x1b[2J");
    try std.testing.expect(h.term().terminal.scrollback.len > 0);
    h.feed("\x1b[3J");
    try std.testing.expectEqual(@as(usize, 0), h.term().terminal.scrollback.len);
}

// ── scroll region ───────────────────────────────────────────────────────────

test "ctlseqs DECSTBM: LF at region bottom scrolls only the region" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("top\x1b[5;1Hbottom"); // rows 0 and 4 as sentinels
    h.feed("\x1b[2;4r"); // region rows 2-4 (1-based) = 1..3
    h.feed("\x1b[4;1Hline3\n"); // LF at region bottom → region scrolls
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("top", h.rowText(0, &buf)); // untouched
    try std.testing.expectEqualStrings("bottom", h.rowText(4, &buf)); // untouched
    try std.testing.expectEqualStrings("line3", h.rowText(2, &buf)); // moved up
    h.feed("\x1b[r");
}

test "esctest DECOM: CUP is relative to the scroll region and clamps to it" {
    // esctest DECSETTests.test_DECSET_DECOM: with DECOM (DECSET 6) set, CUP
    // row 1 addresses the TOP of the DECSTBM region (not the screen top), and
    // a row beyond the region bottom clamps to the region bottom. Resetting
    // DECOM makes CUP absolute again. Anchors the origin-mode offset in
    // setCursorPos (terminal.zig) that the already-anchored DECSTBM case does
    // not exercise.
    var h = try Harness.init(8, 10);
    defer h.deinit();
    h.feed("\x1b[3;6r"); // DECSTBM region 1-based rows 3..6 → 0-based 2..5
    h.feed("\x1b[?6h"); // DECOM on

    // CUP 1;1 lands at the region top (0-based row 2), NOT the screen top.
    h.feed("\x1b[1;1HA");
    try std.testing.expectEqual(@as(u21, 'A'), h.charAt(2, 0));
    try std.testing.expect(h.charAt(0, 0) != 'A'); // screen top is NOT the origin

    // CUP to a row past the region bottom clamps to the region bottom (row 5).
    h.feed("\x1b[10;1HB");
    try std.testing.expectEqual(@as(u21, 'B'), h.charAt(5, 0));

    // DECOM off → CUP is absolute again: row 1 is the screen top.
    h.feed("\x1b[?6l");
    h.feed("\x1b[1;1HC");
    try std.testing.expectEqual(@as(u21, 'C'), h.charAt(0, 0));
    h.feed("\x1b[r");
}


// ── device reports: DA / DSR / CPR ──────────────────────────────────────────
//
// [ctlseqs] "CSI Ps n — Device Status Report (DSR). Ps = 6 → Report Cursor
// Position (CPR) [row;column] as CSI r ; c R" — rows and columns are 1-based.
// [ctlseqs] DECOM: "the cursor position is relative to the scrolling region",
// which is what makes the origin-mode case below a different answer, not just
// a different clamp. esctest covers these as test_DSR_CPR* / test_DECOM*.
//
// NOTE ON ANCHORING: the CPR/DSR *format and values* are spec-derived above.
// The DA identity strings are this terminal's own declaration of capability —
// no external source can say what WE are — so those cases are DRIFT LOCKS on
// the emitted bytes, not external anchors. Labelled here so the distinction
// does not get lost (repo CLAUDE.md, golden rule §1).

test "ctlseqs DSR-CPR: ESC[6n answers CSI row;col R, 1-based" {
    var h = try Harness.init(10, 40);
    defer h.deinit();
    h.feed("\x1b[3;7H"); // row 3, col 7 (1-based on the wire)
    h.feed("\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[3;7R", h.takeResp());
}

test "ctlseqs DSR-CPR under DECOM: the row is RELATIVE to the scroll region" {
    var h = try Harness.init(10, 40);
    defer h.deinit();
    h.feed("\x1b[3;8r"); // DECSTBM: region = absolute rows 3..8
    h.feed("\x1b[?6h"); // DECOM on — CUP and CPR both become region-relative
    h.feed("\x1b[2;5H"); // 2nd row OF THE REGION = absolute row 4
    try std.testing.expectEqual(@as(u16, 3), h.cursor().row); // 0-based absolute
    h.feed("\x1b[6n");
    // Must report 2, not 4: the app's next CUP uses the same origin.
    try std.testing.expectEqualStrings("\x1b[2;5R", h.takeResp());
}

test "DSR-CPR clamps a cursor parked outside the origin-mode region" {
    // Region set AFTER the cursor was parked below it: DECOM must not report a
    // row that underflows past the region top (row 1 is the region's first).
    var h = try Harness.init(10, 40);
    defer h.deinit();
    h.feed("\x1b[1;1H"); // absolute row 0
    h.feed("\x1b[5;8r\x1b[?6h"); // region rows 5..8, then origin mode on
    h.term().terminal.cursor.row = 0; // force the out-of-region parking
    h.feed("\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;1R", h.takeResp());
}

test "ctlseqs DSR 5 answers CSI 0 n (no malfunction)" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[5n");
    try std.testing.expectEqualStrings("\x1b[0n", h.takeResp());
}

test "ctlseqs DECXCPR: ESC[?6n answers CSI ? row ; col ; page R" {
    var h = try Harness.init(10, 40);
    defer h.deinit();
    h.feed("\x1b[4;2H\x1b[?6n");
    try std.testing.expectEqualStrings("\x1b[?4;2;1R", h.takeResp());
}

test "drift lock — DA1 (ESC[c) and DA2 (ESC[>c) answer with our identity" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[c");
    try std.testing.expectEqualStrings("\x1b[?62;22c", h.takeResp());
    h.feed("\x1b[0c"); // explicit Ps=0 is the same request
    try std.testing.expectEqualStrings("\x1b[?62;22c", h.takeResp());
    h.feed("\x1b[>c");
    try std.testing.expectEqualStrings("\x1b[>0;277;0c", h.takeResp());
}

test "ctlseqs DA: a non-zero Ps and DA3 are not requests — stay silent" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[1c"); // not a DA request per ctlseqs
    h.feed("\x1b[=c"); // DA3 reports a unit id we do not have
    h.feed("\x1b[7n"); // undefined DSR
    try std.testing.expectEqual(@as(usize, 0), h.takeResp().len);
}

test "OSC 10/11 '?' answer the themed fg/bg as 16-bit rgb:" {
    const config = @import("config.zig");
    const saved = config.active_theme;
    defer config.active_theme = saved;
    config.active_theme.fg = .{ .r = 0xD9, .g = 0xDB, .b = 0xE0 };
    config.active_theme.bg = .{ .r = 0x12, .g = 0x12, .b = 0x17 };

    var h = try Harness.init(5, 20);
    defer h.deinit();
    // xterm answers colour queries with 16-bit-per-channel components; the
    // 8-bit value is widened by repetition (0xD9 -> 0xD9D9).
    h.feed("\x1b]10;?\x1b\\");
    try std.testing.expectEqualStrings("\x1b]10;rgb:d9d9/dbdb/e0e0\x1b\\", h.takeResp());
    h.feed("\x1b]11;?\x1b\\");
    try std.testing.expectEqualStrings("\x1b]11;rgb:1212/1212/1717\x1b\\", h.takeResp());
    // A SET (non-"?") must not answer.
    h.feed("\x1b]11;#000000\x1b\\");
    try std.testing.expectEqual(@as(usize, 0), h.takeResp().len);
}

test "the reply queue is bounded: a query burst drops whole replies, never partial ones" {
    var h = try Harness.init(10, 40);
    defer h.deinit();
    // Each DA1 reply is 9 bytes; 64 bytes of capacity holds 7 with 1 left over,
    // so the 8th must be dropped ENTIRELY rather than truncated to 1 byte.
    var i: usize = 0;
    while (i < 20) : (i += 1) h.feed("\x1b[c");
    const queued = h.takeResp();
    try std.testing.expect(queued.len <= terminal.RESP_CAPACITY);
    try std.testing.expectEqual(@as(usize, 0), queued.len % 9); // no partial reply
    try std.testing.expectEqual(@as(usize, 63), queued.len);
}

test "RIS voids replies owed to the pre-reset app" {
    var h = try Harness.init(5, 20);
    defer h.deinit();
    h.feed("\x1b[6n");
    try std.testing.expect(h.term().terminal.resp_len > 0);
    h.feed("\x1bc"); // RIS
    try std.testing.expectEqual(@as(usize, 0), h.takeResp().len);
}

// ── OSC strings: command numbers, OSC 52 clipboard ──────────────────────────

test "ctlseqs OSC: the command number ends at the first ';' — digits after it are data" {
    // "OSC Ps ; Pt ST": Pt is text. Digits after the ';' read into Ps would
    // make a title that starts with a number set nothing at all.
    var h = try Harness.init(3, 20);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed("\x1b]0;2024 report\x07");
    try std.testing.expectEqualStrings("2024 report", t.title[0..t.title_len]);
    h.feed("\x1b]2;;x\x1b\\"); // an empty first field is still text
    try std.testing.expectEqualStrings(";x", t.title[0..t.title_len]);
    h.feed("\x1b]52;0;aGk=\x07"); // Pc is cut buffer 0, not part of Ps
    try std.testing.expectEqualStrings("0;aGk=", t.pendingClipboard());
}

/// "\x1b]52;c;" ++ `n` base64 characters ++ BEL.
fn osc52(alloc: std.mem.Allocator, n: usize) ![]u8 {
    const out = try alloc.alloc(u8, 7 + n + 1);
    @memcpy(out[0..7], "\x1b]52;c;");
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (out[7 .. 7 + n], 0..) |*ch, i| ch.* = alphabet[(i * 7) % alphabet.len];
    out[out.len - 1] = 0x07;
    return out;
}

test "OSC 52: a ~100 KB payload arrives whole, BEL- or ST-terminated" {
    // A real copy is far larger than the parser's 2 KiB OSC buffer. Cut
    // mid-base64, the host's decode fails and the copy is silently lost.
    const alloc = std.testing.allocator;
    var h = try Harness.init(3, 20);
    defer h.deinit();
    const t = &h.term().terminal;
    const seq = try osc52(alloc, 100_000);
    defer alloc.free(seq);
    h.feed(seq);
    try std.testing.expectEqualStrings(seq[5 .. seq.len - 1], t.pendingClipboard());
    t.clearClipboard();
    // ST instead of BEL, delivered in the small pieces a PTY read gives.
    var off: usize = 0;
    while (off < seq.len - 1) : (off += 4093) h.feed(seq[off..@min(off + 4093, seq.len - 1)]);
    h.feed("\x1b\\after");
    try std.testing.expectEqualStrings(seq[5 .. seq.len - 1], t.pendingClipboard());
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("after", h.rowText(0, &buf)); // ST's '\' not printed
}

test "OSC 52: a payload over the cap is dropped whole, never truncated" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(3, 20);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed("\x1b]52;c;aGk=\x07");
    const big = try osc52(alloc, terminal.CLIPBOARD_CAP); // "c;" + this > cap
    defer alloc.free(big);
    h.feed(big);
    try std.testing.expectEqualStrings("c;aGk=", t.pendingClipboard()); // the earlier one stands
    // Exactly at the cap is still whole.
    const fits = try osc52(alloc, terminal.CLIPBOARD_CAP - 2);
    defer alloc.free(fits);
    h.feed(fits);
    try std.testing.expectEqual(terminal.CLIPBOARD_CAP, t.pendingClipboard().len);
}

test "OSC 52 '?' (read the clipboard) is refused with an empty reply, never the contents" {
    var h = try Harness.init(3, 20);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed("\x1b]52;c;c2VjcmV0\x07"); // something the host has pending
    h.feed("\x1b]52;c;?\x07");
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", h.takeResp());
    try std.testing.expectEqualStrings("c;c2VjcmV0", t.pendingClipboard()); // the query replaced nothing
    h.feed("\x1b]52;x\x7f;?\x1b\\"); // a selection xterm does not define is not echoed
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", h.takeResp());
}

// ── Parameters larger than the screen ───────────────────────────────────────
//
// ctlseqs: a cursor movement stops at the margin however large its count, and
// an editing count larger than what is there affects what is there. The
// expected positions below are computed in i64, where nothing can wrap.

const huge_params = [_][]const u8{
    "0", "1", "2", "9", "255", "256", "32767", "32768", "65434", "65500", "65533",
    "65534", "65535", "65536", "65537", "65574", "131071", "4294967295", "4294967296",
    "18446744073709551616", "99999999999999999999999999",
};

/// A parameter's value as the emulator holds it: past u16 it stays at the
/// top, never wrapping back to a small number.
fn heldValue(text: []const u8) i64 {
    var v: i64 = 0;
    for (text) |ch| v = @min(v * 10 + (ch - '0'), 65535);
    return v;
}

test "ctlseqs CUU/CUD/CUF/CUB/CNL/CPL/CHA/VPA/CUP: any count stops at the margin" {
    const rows = 10;
    const cols = 20;
    var h = try Harness.init(rows, cols);
    defer h.deinit();
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |origin| {
        const top: i64 = if (origin) 2 else 0; // region rows 3..8
        const bottom: i64 = if (origin) 7 else rows - 1;
        for ([_][2]u16{ .{ 0, 0 }, .{ 3, 7 }, .{ 5, 19 } }) |start| {
            for (huge_params) |ps| {
                const held = heldValue(ps);
                const n = @max(held, 1); // an omitted or zero count is 1
                for ("ABCDEFGdH") |final| {
                    h.feed("\x1bc");
                    if (origin) h.feed("\x1b[3;8r\x1b[?6h");
                    h.feed(try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ start[0] + 1, start[1] + 1 }));
                    const r: i64 = @min(top + start[0], bottom);
                    const c: i64 = start[1];
                    var want_r = r;
                    var want_c = c;
                    switch (final) {
                        'A', 'F' => want_r = @max(r - n, top),
                        'B', 'E' => want_r = @min(r + n, bottom),
                        'C' => want_c = @min(c + n, cols - 1),
                        'D' => want_c = @max(c - n, 0),
                        'G' => want_c = @min(n - 1, cols - 1),
                        // VPA here is absolute whatever the origin mode.
                        'd' => want_r = @min(n - 1, rows - 1),
                        'H' => {
                            want_r = @min(top + n - 1, bottom);
                            want_c = @min(n - 1, cols - 1);
                        },
                        else => unreachable,
                    }
                    if (final == 'E' or final == 'F') want_c = 0;
                    h.feed(if (final == 'H')
                        try std.fmt.bufPrint(&buf, "\x1b[{s};{s}H", .{ ps, ps })
                    else
                        try std.fmt.bufPrint(&buf, "\x1b[{s}{c}", .{ ps, final }));
                    errdefer std.debug.print("CSI {s} {c}, origin {}, from {d},{d}\n", .{ ps, final, origin, start[0], start[1] });
                    try std.testing.expectEqual(want_r, @as(i64, h.cursor().row));
                    try std.testing.expectEqual(want_c, @as(i64, h.cursor().col));
                }
            }
        }
    }
}

test "ctlseqs ICH/DCH/ECH: a count past the margin affects the rest of the row, no more" {
    var h = try Harness.init(3, 10);
    defer h.deinit();
    var buf: [64]u8 = undefined;
    var row: [16]u8 = undefined;
    for (huge_params) |ps| {
        const n: usize = @intCast(@max(heldValue(ps), 1));
        for ("@PX") |final| {
            h.feed("\x1bc0123456789\r\nabcdefghij\r\nABCDEFGHIJ\x1b[2;4H");
            h.feed(try std.fmt.bufPrint(&buf, "\x1b[{s}{c}", .{ ps, final }));
            var want = "abcdefghij".*;
            const k: usize = @min(n, 7); // columns 4..10
            switch (final) {
                '@' => {
                    std.mem.copyBackwards(u8, want[3 + k ..], want[3 .. 10 - k]);
                    @memset(want[3 .. 3 + k], ' ');
                },
                'P' => {
                    std.mem.copyForwards(u8, want[3 .. 10 - k], want[3 + k ..]);
                    @memset(want[10 - k ..], ' ');
                },
                else => @memset(want[3 .. 3 + k], ' '),
            }
            errdefer std.debug.print("CSI {s} {c}\n", .{ ps, final });
            try std.testing.expectEqualStrings(std.mem.trimEnd(u8, &want, " "), h.rowText(1, &row));
            try std.testing.expectEqualStrings("0123456789", h.rowText(0, &row));
            try std.testing.expectEqualStrings("ABCDEFGHIJ", h.rowText(2, &row));
        }
    }
}

test "SGR: a parameter past u16 selects nothing, not the attribute it would wrap to" {
    var h = try Harness.init(2, 10);
    defer h.deinit();
    // 65537 = 1 (bold), 65567 = 31 (red), 65540 = 4 (underline), modulo 65536.
    h.feed("\x1b[65537;65567;65540mX");
    const cell = h.term().terminal.grid.getCellConst(0, 0);
    try std.testing.expect(!cell.attrs.bold and !cell.attrs.underline);
    try std.testing.expect(cell.fg == .default);
}

test "no control sequence, with any parameters, moves the cursor off the grid" {
    var buf: [256]u8 = undefined;
    const prefixes = [_][]const u8{ "", "?", ">", "=", "<" };
    const setups = [_][]const u8{
        "", // home
        "\x1b[999;999H", // the last cell
        "\x1b[2;3r\x1b[?6h\x1b[2;1H", // origin mode in a region
        "\x1b[?1049h\x1b[999;999H", // alternate screen
        "\x1b[999;999Hx", // wrap pending
    };
    for ([_][2]u16{ .{ 1, 1 }, .{ 1, 7 }, .{ 7, 1 }, .{ 5, 9 } }) |dims| {
        var h = try Harness.init(dims[0], dims[1]);
        defer h.deinit();
        for (setups) |setup| for (prefixes) |prefix| for (huge_params) |a| for ([_][]const u8{ "1", "2", "65535", a }) |b| {
            var final: u8 = 0x40;
            while (final <= 0x7E) : (final += 1) {
                h.feed("\x1bc");
                h.feed(setup);
                h.feed(try std.fmt.bufPrint(&buf, "\x1b[{s}{s};{s};{s}{c}", .{ prefix, a, b, a, final }));
                h.feed("\x1b[3@\x1b[2Lab\t\r\n\x1b[65535b");
                const t = &h.term().terminal;
                errdefer std.debug.print("{d}x{d}: CSI {s}{s};{s} {c} after {x}\n", .{ dims[0], dims[1], prefix, a, b, final, setup });
                try std.testing.expect(t.cursor.row < t.grid.rows and t.cursor.col < t.grid.cols);
                try std.testing.expect(t.scroll_region.top <= t.scroll_region.bottom and t.scroll_region.bottom < t.grid.rows);
            }
        };
    }
}

// ── insert / delete line ────────────────────────────────────────────────────
//
// Sources: DEC VT510 Programmer Information, "IL" and "DL" (vt100.net); the
// esctest cases named per test (ThomasDickey/esctest2, tests/il.py, tests/dl.py);
// xterm util.c InsertLine/DeleteLine for the cursor column and history. tmux
// 3.6a, fed the same bytes, moves the same cells. (It keeps the column and acts
// outside the region; DEC, esctest and xterm agree against it there.)

fn expectRows(h: *Harness, want: []const []const u8) !void {
    var buf: [64]u8 = undefined;
    for (want, 0..) |w, r| try std.testing.expectEqualStrings(w, h.rowText(@intCast(r), &buf));
}

const FIVE_LINES = "\x1b[Habcde\r\nfghij\r\nklmno\r\npqrst\r\nuvwxy";

test "esctest IL: DefaultParam, ExplicitParam — only the cursor's line and below move" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("abcde\r\nfghij\r\nklmno\x1b[3;2H\x1b[L");
    try expectRows(&h, &.{ "abcde", "fghij", "", "klmno", "" });
    try std.testing.expectEqual(@as(u16, 2), h.cursor().row);
    try std.testing.expectEqual(@as(u16, 0), h.cursor().col); // xterm: to the left margin
    h.feed("\x1b[2J\x1b[Habcde\r\nfghij\r\nklmno\x1b[3;2H\x1b[2L");
    try expectRows(&h, &.{ "abcde", "fghij", "", "", "klmno" });
    // Nothing scrolled off the top: no history, and line numbers stand.
    try std.testing.expectEqual(@as(usize, 0), h.term().terminal.scrollback.len);
    try std.testing.expectEqual(@as(i64, 0), h.term().terminal.graphics.epoch);
}

test "esctest IL: ScrollsOffBottom, at the bottom row, and a count past the end" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("0001\x1b[2H0002\x1b[3H0003\x1b[4H0004\x1b[5H0005\x1b[2;1H\x1b[L");
    try expectRows(&h, &.{ "0001", "", "0002", "0003", "0004" });
    h.feed("\x1b[5;3H\x1b[L");
    try expectRows(&h, &.{ "0001", "", "0002", "0003", "" });
    h.feed("\x1b[2;1H\x1b[99L");
    try expectRows(&h, &.{ "0001", "", "", "", "" });
}

test "esctest DL: inside a scroll region, and VT510 IL/DL outside it do nothing" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    // test_DL_InScrollRegion
    h.feed(FIVE_LINES ++ "\x1b[2;4r\x1b[2;3H\x1b[M");
    try expectRows(&h, &.{ "abcde", "klmno", "pqrst", "", "uvwxy" });
    // IL inside a region: lines pushed past its bottom are lost.
    h.feed("\x1b[r" ++ FIVE_LINES ++ "\x1b[2;4r\x1b[3;2H\x1b[L");
    try expectRows(&h, &.{ "abcde", "fghij", "", "klmno", "uvwxy" });
    // test_DL_OutsideScrollRegion, above and below; and IL there.
    h.feed("\x1b[r" ++ FIVE_LINES ++ "\x1b[2;4r\x1b[1;3H\x1b[M\x1b[L\x1b[5;3H\x1b[M\x1b[L");
    try expectRows(&h, &.{ "abcde", "fghij", "klmno", "pqrst", "uvwxy" });
    try std.testing.expectEqual(@as(usize, 0), h.term().terminal.scrollback.len);
    try std.testing.expectEqual(@as(i64, 0), h.term().terminal.graphics.epoch);
}

test "xterm DeleteLine: only lines deleted from the primary's top row reach history" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed(FIVE_LINES ++ "\x1b[3;1H\x1b[M");
    try expectRows(&h, &.{ "abcde", "fghij", "pqrst", "uvwxy", "" });
    try std.testing.expectEqual(@as(usize, 0), t.scrollback.len);
    h.feed("\x1b[1;1H\x1b[2M");
    try expectRows(&h, &.{ "pqrst", "uvwxy", "", "", "" });
    try std.testing.expectEqual(@as(usize, 2), t.scrollback.len);
    try std.testing.expectEqual(@as(u21, 'a'), t.scrollback.line(0)[0].char);
    // A count past the end deletes, and numbers, only the lines there are.
    h.feed("\x1b[500M");
    try std.testing.expectEqual(@as(usize, 7), t.scrollback.len);
    try std.testing.expectEqual(@as(i64, 7), t.graphics.epoch);
}

test "IL and DL fill with the current background and end the soft wraps they cut" {
    var h = try Harness.init(4, 5);
    defer h.deinit();
    const g = &h.term().terminal.grid;
    h.feed("abcdefgh"); // row 0 soft-wraps onto row 1
    try std.testing.expect(g.isRowWrapped(0));
    h.feed("\x1b[44m\x1b[2;1H\x1b[L");
    try std.testing.expect(!g.isRowWrapped(0));
    try std.testing.expectEqual(@as(u8, 4), g.getCellConst(1, 3).bg.indexed);
    h.feed("\x1b[41m\x1b[M");
    try std.testing.expectEqual(@as(u8, 1), g.getCellConst(3, 0).bg.indexed);
}

// ── deferred wrap and the controls that end it ──────────────────────────────
//
// Sources: xterm cursor.c — CursorSet (CHA, VPA), CursorDown (IND) and CursorUp
// (RI) each call ResetWrap — and util.c InsertLine/DeleteLine. Recorded from
// tmux 3.6a: CHA, IND, RIS, and widening the window (0123456789X on one row).

test "xterm ResetWrap: CHA, VPA, IND, RI, IL and DL end a pending wrap" {
    const cases = [_]struct { seq: []const u8, row: u16, col: u16 }{
        .{ .seq = "\x1b[G", .row = 1, .col = 0 },
        .{ .seq = "\x1b[4G", .row = 1, .col = 3 },
        .{ .seq = "\x1b[4d", .row = 3, .col = 9 },
        .{ .seq = "\x1bD", .row = 2, .col = 9 },
        .{ .seq = "\x1bM", .row = 0, .col = 9 },
        .{ .seq = "\x1b[L", .row = 1, .col = 0 },
        .{ .seq = "\x1b[M", .row = 1, .col = 0 },
    };
    for (cases) |c| {
        var h = try Harness.init(5, 10);
        defer h.deinit();
        h.feed("\x1b[2;1H0123456789");
        try std.testing.expect(h.term().terminal.pending_wrap);
        h.feed(c.seq);
        h.feed("X");
        errdefer std.debug.print("after ESC{s}: cursor {any}\n", .{ c.seq[1..], h.cursor() });
        try std.testing.expectEqual(@as(u21, 'X'), h.charAt(c.row, c.col));
    }
}

test "RIS ends a pending wrap: the next character lands at the top left" {
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed("0123456789\x1bcX");
    try expectRows(&h, &.{ "X", "", "", "", "" });
}

test "widening the screen lets a full line continue on its own row" {
    var h = try Harness.init(3, 10);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed("0123456789\x1b7");
    try t.resize(3, 20);
    h.feed("X");
    try expectRows(&h, &.{ "0123456789X", "", "" });
    h.feed("\x1b8Y"); // the saved cursor had the same pending wrap
    try expectRows(&h, &.{ "0123456789Y", "", "" });
    // Narrowing keeps a wrap that is still due.
    h.feed("\x1b[2;1H01234567890123456789");
    try t.resize(3, 10);
    h.feed("Z");
    try std.testing.expectEqual(@as(u21, 'Z'), h.charAt(2, 0));
}

// ── C1 controls ─────────────────────────────────────────────────────────────

test "xterm UTF-8 mode: C1 controls decoded from UTF-8 are ignored, text around them is not" {
    // xterm charproc.c doparsing: in utf8_mode a code point 128..159 becomes
    // CASE_IGNORE. ctlseqs, "Control Bytes": it is not reprocessed as a control.
    var h = try Harness.init(2, 20);
    defer h.deinit();
    var c: u21 = 0x80;
    while (c < 0xA0) : (c += 1) {
        var b: [4]u8 = undefined;
        h.feed(b[0..try std.unicode.utf8Encode(c, &b)]);
    }
    try std.testing.expectEqual(@as(u16, 0), h.cursor().col);
    // U+00A0 up is text, and so are characters whose UTF-8 has bytes 80..9F.
    h.feed("\u{A0}\u{E9}\u{DB}\u{2500}\u{1F600}");
    for ([_]u21{ 0xA0, 0xE9, 0xDB, 0x2500, 0x1F600 }, 0..) |want, col| {
        try std.testing.expectEqual(want, h.charAt(0, @intCast(col)));
    }
}

test "titles hold text only: no C0, DEL or C1, and no cut or broken characters" {
    var h = try Harness.init(2, 20);
    defer h.deinit();
    const t = &h.term().terminal;
    h.feed("\x1b]2;a\nb\x01\x7fc\u{9D}d\u{9C}\u{80}\u{9F}\u{A0}caf\u{E9} \u{65E5}\x07");
    try std.testing.expectEqualStrings("abcd\u{A0}caf\u{E9} \u{65E5}", t.title[0..t.title_len]);
    h.feed("\x1b]2;x\x9by\xc3\x07"); // bytes that are not UTF-8
    try std.testing.expectEqualStrings("xy", t.title[0..t.title_len]);
    h.feed("\x1b]2;");
    for (0..255) |_| h.feed("a");
    h.feed("\u{E9}z\x07"); // 256 bytes hold 255 + half of the last character
    try std.testing.expectEqual(@as(usize, 255), t.title_len);
}

test "VT510 RI, IND, NEL, SD, CPL: scroll at the margins, move otherwise" {
    // DEC VT510 Programmer Information, one page per control: RI at the top
    // margin scrolls down, IND/NEL at the bottom margin scroll up; NEL and CPL
    // go to the first column; SD moves the region's lines down.
    var h = try Harness.init(5, 10);
    defer h.deinit();
    h.feed(FIVE_LINES ++ "\x1b[2;4r\x1b[2;3H\x1bMX");
    try expectRows(&h, &.{ "abcde", "  X", "fghij", "klmno", "uvwxy" });
    h.feed("\x1b[3;3H\x1bMY"); // not at the margin: up one row, same column
    try expectRows(&h, &.{ "abcde", "  Y", "fghij", "klmno", "uvwxy" });
    h.feed("\x1b[4;3H\x1bDZ");
    try expectRows(&h, &.{ "abcde", "fghij", "klmno", "  Z", "uvwxy" });
    h.feed("\x1b[4;3H\x1bEW");
    try expectRows(&h, &.{ "abcde", "klmno", "  Z", "W", "uvwxy" });
    h.feed("\x1b[T");
    try expectRows(&h, &.{ "abcde", "", "klmno", "  Z", "uvwxy" });
    h.feed("\x1b[4;3H\x1b[2FV");
    try expectRows(&h, &.{ "abcde", "V", "klmno", "  Z", "uvwxy" });
}
