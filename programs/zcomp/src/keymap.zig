//! The keyboard layout zcomp owns (GUI_SPEC §3.2): evdev key codes to XKB keysyms and the text
//! a key types, for the "us" layout. Agrees with libxkbcommon for every key code below 128
//! under Shift, Caps Lock, Control and Num Lock (`testdata/xkb-us.txt`). Whoever runs zcomp may
//! give another layout (`Layout`).

const std = @import("std");
const zwp = @import("zwp");
const Modifiers = zwp.protocol.Modifiers;

pub const name = "us";

pub const key = struct {
    pub const escape: u16 = 1;
    pub const tab: u16 = 15;
    pub const up: u16 = 103;
    pub const left: u16 = 105;
    pub const right: u16 = 106;
    pub const down: u16 = 108;
    pub const left_ctrl: u16 = 29;
    pub const left_shift: u16 = 42;
    pub const right_shift: u16 = 54;
    pub const left_alt: u16 = 56;
    pub const caps_lock: u16 = 58;
    pub const num_lock: u16 = 69;
    pub const right_ctrl: u16 = 97;
    pub const right_alt: u16 = 100;
    pub const left_meta: u16 = 125;
    pub const right_meta: u16 = 126;
};

/// Codes at and above BTN_MISC are buttons, not keys, up to KEY_OK.
pub const btn_first: u16 = 0x100;
pub const btn_last: u16 = 0x15f;

pub fn isButton(code: u16) bool {
    return code >= btn_first and code <= btn_last;
}

/// Another layout than "us", from whoever runs zcomp (`Options.layout`).
pub const Layout = struct {
    name: []const u8,
    /// The right Alt chooses among a key's symbols, and is no Alt.
    altgr: bool,
    /// What `code` gives; null for a key that is the same as in "us". Called for every key that is no
    /// modifier, and for a release too, so that a layout with dead keys knows what came between.
    type: *const fn (code: u16, state: zwp.protocol.KeyState, held: Held) ?Typed,

    pub const Held = struct { shift: bool, caps: bool, altgr: bool, ctrl: bool, alt: bool, super: bool };
    pub const Typed = struct {
        keysym: u32,
        /// The characters it types, without Control's effect: none for a dead key, two for an accent
        /// and a letter that do not go together.
        chars: [2]u21 = @splat(0),
        len: u2 = 0,
    };
};

pub const Resolved = struct {
    /// 0 when the layout has no symbol for the key.
    keysym: u32 = 0,
    utf8: [8]u8 = undefined,
    len: u8 = 0,

    pub fn text(r: *const Resolved) []const u8 {
        return r.utf8[0..r.len];
    }
};

/// What each side's modifier keys and the locks are doing.
pub const State = struct {
    held: u8 = 0,
    caps: bool = false,
    num: bool = false,
    /// The right Alt is AltGr.
    altgr: bool = false,

    fn bit(code: u16) u8 {
        return switch (code) {
            key.left_shift => 1 << 0,
            key.right_shift => 1 << 1,
            key.left_ctrl => 1 << 2,
            key.right_ctrl => 1 << 3,
            key.left_alt => 1 << 4,
            key.right_alt => 1 << 5,
            key.left_meta => 1 << 6,
            key.right_meta => 1 << 7,
            else => 0,
        };
    }

    pub fn isModifier(code: u16) bool {
        return bit(code) != 0 or code == key.caps_lock or code == key.num_lock;
    }

    /// The key that, pressed and let go by itself, is for the panel's menu.
    pub fn isMenuKey(code: u16) bool {
        return code == key.left_meta or code == key.right_meta;
    }

    /// Follow a press or release. A lock toggles on its press.
    pub fn update(s: *State, code: u16, pressed: bool) void {
        const b = bit(code);
        if (pressed) s.held |= b else s.held &= ~b;
        if (pressed and code == key.caps_lock) s.caps = !s.caps;
        if (pressed and code == key.num_lock) s.num = !s.num;
    }

    pub fn modifiers(s: State) Modifiers {
        return .{
            .shift = s.held & 0b11 != 0,
            .ctrl = s.held & 0b1100 != 0,
            .alt = s.held & @as(u8, if (s.altgr) 0b01_0000 else 0b11_0000) != 0,
            .super = s.held & 0b1100_0000 != 0,
            .caps_lock = s.caps,
            .num_lock = s.num,
        };
    }
};

const plain = "\x001234567890-=\x00\x00qwertyuiop[]\x00\x00asdfghjkl;'`\x00\\zxcvbnm,./";
const shifted = "\x00!@#$%^&*()_+\x00\x00QWERTYUIOP{}\x00\x00ASDFGHJKL:\"~\x00|ZXCVBNM<>?";
/// `plain[0]` and `shifted[0]` are key code 1.
const first_code: u16 = 1;

/// Keypad 7..9, -, 4..6, +, 1..3, 0, decimal: key codes 71..83.
const keypad_nav = [13]u32{ 0xff95, 0xff97, 0xff9a, 0xffad, 0xff96, 0xff9d, 0xff98, 0xffab, 0xff9c, 0xff99, 0xff9b, 0xff9e, 0xff9f };
const keypad_num = [13]u32{ 0xffb7, 0xffb8, 0xffb9, 0xffad, 0xffb4, 0xffb5, 0xffb6, 0xffab, 0xffb1, 0xffb2, 0xffb3, 0xffb0, 0xffae };

fn keysymOf(code: u16, m: Modifiers) u32 {
    if (code >= first_code and code - first_code < plain.len) {
        const i = code - first_code;
        const c = plain[i];
        if (c != 0) {
            const letter = c >= 'a' and c <= 'z';
            return if (m.shift != (letter and m.caps_lock)) shifted[i] else c;
        }
    }
    return switch (code) {
        1 => 0xff1b, // Escape
        14 => 0xff08, // BackSpace
        15 => if (m.shift) 0xfe20 else 0xff09, // ISO_Left_Tab, Tab
        28 => 0xff0d, // Return
        29 => 0xffe3, // Control_L
        42 => 0xffe1, // Shift_L
        54 => 0xffe2, // Shift_R
        55 => 0xffaa, // KP_Multiply
        56 => 0xffe9, // Alt_L
        57 => ' ',
        58 => 0xffe5, // Caps_Lock
        59...68 => 0xffbe + @as(u32, code - 59), // F1..F10
        69 => 0xff7f, // Num_Lock
        70 => 0xff14, // Scroll_Lock
        71...83 => if (m.num_lock) keypad_num[code - 71] else keypad_nav[code - 71],
        84 => 0xfe03, // ISO_Level3_Shift
        85 => 0xffd5, // the Zenkaku_Hankaku key's symbol in the pc105 us layout
        86 => if (m.shift) '>' else '<', // the 102nd key
        87 => 0xffc8, // F11
        88 => 0xffc9, // F12
        90 => 0xff26, // Katakana
        91 => 0xff25, // Hiragana
        92 => 0xff23, // Henkan_Mode
        93 => 0xff27, // Hiragana_Katakana
        94 => 0xff22, // Muhenkan
        96 => 0xff8d, // KP_Enter
        97 => 0xffe4, // Control_R
        98 => 0xffaf, // KP_Divide
        99 => 0xff61, // Print
        100 => 0xffea, // Alt_R
        101 => 0xff0a, // Linefeed
        102 => 0xff50, // Home
        103 => 0xff52, // Up
        104 => 0xff55, // Page_Up
        105 => 0xff51, // Left
        106 => 0xff53, // Right
        107 => 0xff57, // End
        108 => 0xff54, // Down
        109 => 0xff56, // Page_Down
        110 => 0xff63, // Insert
        111 => 0xffff, // Delete
        113 => 0x1008ff12, // XF86AudioMute
        114 => 0x1008ff11, // XF86AudioLowerVolume
        115 => 0x1008ff13, // XF86AudioRaiseVolume
        116 => 0x1008ff2a, // XF86PowerOff
        117 => 0xffbd, // KP_Equal
        118 => 0xb1, // plusminus
        119 => if (m.ctrl) 0xff6b else 0xff13, // Break, Pause
        120 => 0x1008ff4a, // XF86LaunchA
        121 => 0xffae, // KP_Decimal
        122 => 0xff31, // Hangul
        123 => 0xff34, // Hangul_Hanja
        125 => 0xffeb, // Super_L
        126 => 0xffec, // Super_R
        127 => 0xff67, // Menu
        else => 0,
    };
}

/// The code point a keysym types, or null.
fn codepointOf(sym: u32) ?u21 {
    return switch (sym) {
        0x20...0x7e, 0xa0...0xff => @intCast(sym),
        0xff08, 0xff09, 0xff0a, 0xff0d, 0xff1b => @intCast(sym & 0x7f),
        0xffff => 0x7f,
        0xff8d => '\r',
        0xffaa...0xffaf, 0xffb0...0xffb9, 0xffbd => @intCast(sym & 0x7f),
        else => null,
    };
}

/// Control's effect on a typed character, X11's rule: letters and `@[\]^_` and space give the
/// C0 control, digits 2 to 8 and `/` the ones their keys stand for.
fn control(cp: u21) u21 {
    return switch (cp) {
        '@'...'~', ' ' => cp & 0x1f,
        '2' => 0,
        '3'...'7' => cp - '3' + 0x1b,
        '8' => 0x7f,
        '/' => 0x1f,
        else => cp,
    };
}

/// Whether this press asks for what was copied: Ctrl+V, Ctrl+Shift+V (a terminal's, where Ctrl+V
/// is a character) or Shift+Insert.
pub fn isPaste(code: u16, mods: Modifiers) bool {
    if (mods.alt or mods.super) return false;
    return switch (resolve(code, .{}).keysym) {
        'v' => mods.ctrl,
        0xff63 => mods.shift and !mods.ctrl,
        else => false,
    };
}

pub fn resolve(code: u16, m: Modifiers) Resolved {
    var r = Resolved{ .keysym = keysymOf(code, m) };
    var cp = codepointOf(r.keysym) orelse return r;
    if (m.ctrl) cp = control(cp);
    r.len = @intCast(std.unicode.utf8Encode(cp, &r.utf8) catch 0);
    return r;
}

/// `resolve` in `layout`, if there is one.
pub fn resolveIn(layout: ?*const Layout, code: u16, state: zwp.protocol.KeyState, s: State) Resolved {
    const m = s.modifiers();
    const l = layout orelse return resolve(code, m);
    if (State.isModifier(code)) {
        // ISO_Level3_Shift
        return if (code == key.right_alt and l.altgr) .{ .keysym = 0xfe03 } else resolve(code, m);
    }
    const typed = l.type(code, state, .{
        .shift = m.shift,
        .caps = m.caps_lock,
        .altgr = l.altgr and s.held & State.bit(key.right_alt) != 0,
        .ctrl = m.ctrl,
        .alt = m.alt,
        .super = m.super,
    }) orelse return resolve(code, m);
    var r = Resolved{ .keysym = typed.keysym };
    for (typed.chars[0..typed.len]) |c| r.len += @intCast(std.unicode.utf8Encode(if (m.ctrl) control(c) else c, r.utf8[r.len..]) catch 0);
    return r;
}

const testing = std.testing;

test "another layout: AltGr is no Alt, its keys are asked for, the others are as they were" {
    const L = struct {
        var last: ?Layout.Held = null;
        fn typed(code: u16, state: zwp.protocol.KeyState, held: Layout.Held) ?Layout.Typed {
            last = held;
            if (state == .released) return .{ .keysym = 'x' };
            return switch (code) {
                2 => .{ .keysym = 'x', .chars = .{ if (held.altgr) '|' else 0x20ac, 0 }, .len = 1 },
                3 => .{ .keysym = 'y', .chars = .{ 0x10ffff, 0x10ffff }, .len = 2 },
                4 => .{ .keysym = 0xfe51 },
                26 => .{ .keysym = '[', .chars = .{ '[', 0 }, .len = 1 },
                else => null,
            };
        }
        const l: Layout = .{ .name = "x", .altgr = true, .type = typed };
    };
    var s: State = .{ .altgr = true };
    try testing.expectEqualStrings("\u{20ac}", resolveIn(&L.l, 2, .pressed, s).text());
    s.update(key.right_alt, true);
    try testing.expect(!s.modifiers().alt);
    try testing.expectEqual(@as(u32, 0xfe03), resolveIn(&L.l, key.right_alt, .pressed, s).keysym);
    try testing.expectEqualStrings("|", resolveIn(&L.l, 2, .pressed, s).text());
    try testing.expect(L.last.?.altgr and !L.last.?.alt);
    s.update(key.left_alt, true);
    try testing.expect(s.modifiers().alt);
    s.update(key.left_alt, false);
    s.update(key.left_ctrl, true);
    try testing.expectEqualStrings("\x1b", resolveIn(&L.l, 26, .pressed, s).text());
    s = .{ .altgr = true };
    try testing.expectEqual(@as(u8, 8), resolveIn(&L.l, 3, .pressed, s).len);
    try testing.expectEqual(@as(u8, 0), resolveIn(&L.l, 4, .pressed, s).len);
    try testing.expectEqualStrings("a", resolveIn(&L.l, 30, .pressed, s).text());
    // Without one: as ever.
    var plain_state: State = .{};
    plain_state.update(key.right_alt, true);
    try testing.expect(plain_state.modifiers().alt);
    try testing.expectEqual(resolve(key.right_alt, .{}).keysym, resolveIn(null, key.right_alt, .pressed, plain_state).keysym);
}

test "anchor: every key agrees with libxkbcommon's us layout" {
    const text = @embedFile("testdata/xkb-us.txt");
    var want: [128][16]?struct { sym: u32, hex: []const u8 } = @splat(@splat(null));
    var rows: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const code = try std.fmt.parseInt(u16, f.next().?, 10);
        const mask = try std.fmt.parseInt(u4, f.next().?, 10);
        const sym = try std.fmt.parseInt(u32, f.next().?, 16);
        want[code][mask] = .{ .sym = sym, .hex = f.next().? };
        rows += 1;
    }
    try testing.expect(rows > 1900);
    var bad: usize = 0;
    for (0..128) |code| for (0..16) |mask| {
        const m = Modifiers{ .shift = mask & 1 != 0, .caps_lock = mask & 2 != 0, .ctrl = mask & 4 != 0, .num_lock = mask & 8 != 0 };
        const got = resolve(@intCast(code), m);
        var hex: [8]u8 = undefined;
        var n: usize = 0;
        for (got.text()) |b| {
            _ = try std.fmt.bufPrint(hex[n..], "{x:0>2}", .{b});
            n += 2;
        }
        const got_hex: []const u8 = if (n == 0) "-" else hex[0..n];
        const w = want[code][mask];
        const ok = if (w) |x| x.sym == got.keysym and std.mem.eql(u8, x.hex, got_hex) else got.keysym == 0 and n == 0;
        if (!ok) {
            bad += 1;
            if (w) |x| std.debug.print("key {d} mods {x}: xkb {x} {s}, here {x} {s}\n", .{ code, mask, x.sym, x.hex, got.keysym, got_hex }) else std.debug.print("key {d} mods {x}: xkb has none, here {x}\n", .{ code, mask, got.keysym });
        }
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "each side's modifier keys are tracked apart, locks toggle on press" {
    var s: State = .{};
    s.update(key.left_shift, true);
    s.update(key.right_shift, true);
    s.update(key.left_shift, false);
    try testing.expect(s.modifiers().shift);
    s.update(key.right_shift, false);
    try testing.expect(!s.modifiers().shift);
    s.update(key.caps_lock, true);
    s.update(key.caps_lock, false);
    try testing.expect(s.modifiers().caps_lock);
    s.update(key.caps_lock, true);
    try testing.expect(!s.modifiers().caps_lock);
    s.update(key.right_alt, true);
    s.update(key.left_meta, true);
    try testing.expect(s.modifiers().alt and s.modifiers().super);
}

test "codes past the table have no symbol" {
    for ([_]u16{ 0, 128, 0x110, 0x2ff, 0xffff }) |c| try testing.expectEqual(@as(u32, 0), resolve(c, .{}).keysym);
}
