//! What the mouse sends to a program that asked for it (DEC 9, 1000, 1002, 1003, with 1006's
//! encoding or the old one). As zterm_plex's `zterm_mouse`, without its session.

const std = @import("std");
const Modes = @import("engine").terminal.Modes;

pub const max = 40;

pub const Kind = enum { press, release, move };

pub const Report = struct {
    kind: Kind,
    /// 0 left, 1 middle, 2 right, 3 none held, 64 wheel up, 65 wheel down.
    button: u8,
    /// From 0.
    row: u16,
    col: u16,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

/// The bytes, or none if the program did not ask for this.
pub fn encode(buf: *[max]u8, modes: *const Modes, r: Report) []const u8 {
    switch (modes.mouse_tracking) {
        .none => return "",
        .x10 => if (r.kind != .press) return "",
        .normal => if (r.kind == .move) return "",
        .button => if (r.kind == .move and r.button == 3) return "",
        .any => {},
    }
    // The old encoding does not say which button was let go.
    var code: u16 = if (r.kind == .release and !modes.mouse_sgr) 3 else r.button;
    if (r.kind == .move) code += 32;
    if (modes.mouse_tracking != .x10) {
        if (r.shift) code += 4;
        if (r.alt) code += 8;
        if (r.ctrl) code += 16;
    }
    if (modes.mouse_sgr) {
        return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ code, @as(u32, r.col) + 1, @as(u32, r.row) + 1, @as(u8, if (r.kind == .release) 'm' else 'M') }) catch "";
    }
    // One byte each, from 33: past column 223 there is no way to say it.
    if (r.col > 222 or r.row > 222) return "";
    buf[0..6].* = .{ 0x1b, '[', 'M', @intCast(code + 32), @intCast(r.col + 33), @intCast(r.row + 33) };
    return buf[0..6];
}
