//! What a key sends to the program in a terminal, as xterm does it: the sequences of its
//! terminfo entry (`xterm-256color`), which is what programs look keys up in.

const std = @import("std");
const Key = @import("zui").event.Key;

/// Longest sequence `encode` writes.
pub const max = 32;

pub const Modes = struct {
    /// DECCKM: the cursor keys, Home and End send SS3 instead of CSI.
    app_cursor: bool = false,
};

/// The bytes for a press of `k`, or none: a modifier alone, a combination with Super (the
/// desktop's), a key a terminal has no sequence for.
pub fn encode(buf: *[max]u8, k: Key, modes: Modes) []const u8 {
    if (k.mods.super) return "";
    var w: Writer = .{ .buf = buf };
    // xterm's number for the modifiers held.
    const mods: u8 = 1 + @as(u8, @intFromBool(k.mods.shift)) + 2 * @as(u8, @intFromBool(k.mods.alt)) + 4 * @as(u8, @intFromBool(k.mods.ctrl));
    switch (k.sym) {
        0xff52 => w.letter('A', mods, modes.app_cursor), // up
        0xff54 => w.letter('B', mods, modes.app_cursor), // down
        0xff53 => w.letter('C', mods, modes.app_cursor), // right
        0xff51 => w.letter('D', mods, modes.app_cursor), // left
        0xff50 => w.letter('H', mods, modes.app_cursor), // home
        0xff57 => w.letter('F', mods, modes.app_cursor), // end
        0xff63 => w.number(2, mods), // insert
        0xffff => w.number(3, mods), // delete
        0xff55 => w.number(5, mods), // page up
        0xff56 => w.number(6, mods), // page down
        0xffbe...0xffc1 => w.letter(@intCast('P' + (k.sym - 0xffbe)), mods, true), // F1..F4
        0xffc2...0xffc9 => w.number(([_]u8{ 15, 17, 18, 19, 20, 21, 23, 24 })[k.sym - 0xffc2], mods), // F5..F12
        0xff09 => w.plain(k, "\t"),
        0xfe20 => w.put("\x1b[Z"),
        0xff0d, 0xff8d => w.plain(k, "\r"),
        0xff1b => w.plain(k, "\x1b"),
        // DEL, which is what Backspace erases with; ^H with Control.
        0xff08 => w.plain(k, if (k.mods.ctrl) "\x08" else "\x7f"),
        else => if (k.text.len > 0 and k.text.len <= max - 1) w.plain(k, k.text),
    }
    return buf[0..w.n];
}

const Writer = struct {
    buf: *[max]u8,
    n: usize = 0,

    fn put(w: *Writer, s: []const u8) void {
        @memcpy(w.buf[w.n..][0..s.len], s);
        w.n += s.len;
    }

    /// `s`, after an ESC with Alt.
    fn plain(w: *Writer, k: Key, s: []const u8) void {
        if (k.mods.alt) w.put("\x1b");
        w.put(s);
    }

    /// A key named by a final letter: SS3 or CSI alone, CSI with the modifiers.
    fn letter(w: *Writer, final: u8, mods: u8, ss3: bool) void {
        if (mods == 1) {
            w.put(if (ss3) "\x1bO" else "\x1b[");
        } else {
            w.put("\x1b[1;");
            w.put(&.{'0' + mods});
        }
        w.put(&.{final});
    }

    /// A key named by a number: CSI number ~.
    fn number(w: *Writer, n: u8, mods: u8) void {
        w.put("\x1b[");
        if (n >= 10) w.put(&.{'0' + n / 10});
        w.put(&.{'0' + n % 10});
        if (mods != 1) w.put(&.{ ';', '0' + mods });
        w.put("~");
    }
};
