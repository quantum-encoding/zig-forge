//! Input as a zui window receives it. Keys carry an XKB keysym and the text the compositor
//! resolved for them (zwp's `key` event); pointer positions are logical pixels.

pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    /// Caps Lock is on. Of keys alone: nobody tells it with the pointer.
    caps: bool = false,
    _: u3 = 0,
};

/// XKB keysyms zui acts on.
pub const sym = struct {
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
    pub const iso_left_tab: u32 = 0xfe20;
    pub const delete: u32 = 0xffff;
    pub const space: u32 = 0x0020;
};

pub const Key = struct {
    sym: u32,
    mods: Mods = .{},
    /// UTF-8 the key produces; empty for keys that produce none.
    text: []const u8 = "",
};

/// Pointer buttons by evdev code.
pub const button_left: u16 = 0x110;
pub const button_right: u16 = 0x111;

pub const Event = union(enum) {
    key: Key,
    motion: struct { x: f32, y: f32 },
    button: struct { x: f32, y: f32, button: u16 = button_left, pressed: bool, mods: Mods = .{} },
    /// Positive `dy` scrolls the content up (toward its end).
    scroll: struct { x: f32, y: f32, dy: f32 },
    leave,

    pub fn keyPress(s: u32) Event {
        return .{ .key = .{ .sym = s } };
    }

    pub fn typed(text: []const u8) Event {
        return .{ .key = .{ .sym = if (text.len == 1) text[0] else 0, .text = text } };
    }
};
