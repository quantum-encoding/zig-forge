//! What a window tells its program. The conventions are zui's and zwp's: keys carry an XKB
//! keysym and the UTF-8 they produced, buttons are evdev codes, positions are logical pixels
//! from the top left corner of the content.

const std = @import("std");

pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    /// Command on macOS.
    super: bool = false,
    _: u4 = 0,

    /// The modifier of the platform's shortcuts (copy, paste, quit): Command on macOS, Control
    /// elsewhere.
    pub fn shortcut(m: Mods) bool {
        return if (@import("builtin").os.tag == .macos) m.super else m.ctrl;
    }
};

/// XKB keysyms. Keys that print carry the unshifted Unicode character itself ('a', '1', ' ').
pub const sym = struct {
    pub const none: u32 = 0;
    pub const space: u32 = 0x0020;
    pub const backspace: u32 = 0xff08;
    pub const tab: u32 = 0xff09;
    pub const @"return": u32 = 0xff0d;
    pub const escape: u32 = 0xff1b;
    pub const home: u32 = 0xff50;
    pub const left: u32 = 0xff51;
    pub const up: u32 = 0xff52;
    pub const right: u32 = 0xff53;
    pub const down: u32 = 0xff54;
    pub const page_up: u32 = 0xff55;
    pub const page_down: u32 = 0xff56;
    pub const end: u32 = 0xff57;
    pub const kp_enter: u32 = 0xff8d;
    pub const f1: u32 = 0xffbe;
    pub const shift_l: u32 = 0xffe1;
    pub const shift_r: u32 = 0xffe2;
    pub const control_l: u32 = 0xffe3;
    pub const control_r: u32 = 0xffe4;
    pub const caps_lock: u32 = 0xffe5;
    pub const alt_l: u32 = 0xffe9;
    pub const alt_r: u32 = 0xffea;
    pub const super_l: u32 = 0xffeb;
    pub const super_r: u32 = 0xffec;
    pub const delete: u32 = 0xffff;

    /// The keysym of a Unicode character: Latin-1 is itself, the rest has bit 24 set.
    pub fn fromChar(c: u21) u32 {
        return if (c < 0x100) c else 0x0100_0000 | @as(u32, c);
    }
};

/// Pointer buttons by evdev code.
pub const button_left: u16 = 0x110;
pub const button_right: u16 = 0x111;
pub const button_middle: u16 = 0x112;

pub const Key = struct {
    /// `sym.none` when text arrives without a key: dictation, the emoji panel, an input method.
    sym: u32,
    mods: Mods = .{},
    /// UTF-8 to insert; empty for releases, shortcuts and keys that produce none. Valid until
    /// the handler returns.
    text: []const u8 = "",
    pressed: bool = true,
    /// The key is held down and repeating.
    repeat: bool = false,
};

pub const Event = union(enum) {
    key: Key,
    /// Unfinished input-method text to show at the caret; empty when it ends.
    preedit: []const u8,
    motion: struct { x: f32, y: f32, mods: Mods = .{} },
    button: struct {
        x: f32,
        y: f32,
        button: u16 = button_left,
        pressed: bool,
        /// 1 for a click, 2 for a double click, and so on.
        clicks: u8 = 1,
        mods: Mods = .{},
    },
    /// Logical pixels; positive `dy` moves the view toward the content's end. A trackpad's
    /// momentum arrives as more of these.
    scroll: struct { x: f32, y: f32, dx: f32 = 0, dy: f32, mods: Mods = .{} },
    /// The pointer left the window.
    leave,
    /// The content's logical size, or its scale, changed. The next frame is `fresh`.
    resize: struct { width: f32, height: f32, scale: f32 },
    focus: bool,
    /// The user asked to close the window. It stays open until the program calls `Window.close`.
    close,
    /// `Window.wake` was called, from any thread. Several calls may give one event.
    wake,

    pub fn press(s: u32) Event {
        return .{ .key = .{ .sym = s } };
    }

    pub fn typed(text: []const u8) Event {
        const c = std.unicode.utf8Decode(text) catch return .{ .key = .{ .sym = 0, .text = text } };
        return .{ .key = .{ .sym = sym.fromChar(c), .text = text } };
    }
};
