//! ANSI escape sequence parser for terminal input
//!
//! Turns raw terminal bytes into events: keys with modifiers, SGR mouse, focus, bracketed
//! paste, and the terminal's answers to mode (DECRQM) and cursor-position queries.
//!
//! The parser never looks at a clock. A lone ESC is ambiguous: it is the Escape key, or the
//! first byte of a sequence whose rest has not arrived. The parser holds it (`pending()`
//! is true) and the caller decides: when no further byte arrives within its escape timeout,
//! it calls `timeout()`, which resolves what is held. With the same bytes and the same
//! timeout calls the result is always the same.

const std = @import("std");
const event = @import("event.zig");

pub const Event = event.Event;
pub const KeyEvent = event.KeyEvent;
pub const MouseEvent = event.MouseEvent;
pub const Key = event.Key;
pub const Modifiers = event.Modifiers;
pub const MouseButton = event.MouseButton;
pub const MouseEventKind = event.MouseEventKind;

/// How long a caller should wait after a lone ESC (or a cut-off sequence) before calling
/// `timeout()`. Long enough for a sequence split across reads over SSH, short enough that
/// a deliberate Escape feels immediate.
pub const default_escape_timeout_ms: u32 = 50;

const paste_end_marker = "\x1b[201~";
const paste_chunk = 4096;

/// Input parser state machine
pub const Parser = struct {
    state: State = .ground,
    params: [16]u16 = @splat(0),
    param_count: u8 = 0,
    /// CSI private marker (`<`, `>`, `?`, `=`), 0 when none.
    intermediate: u8 = 0,
    /// Last CSI intermediate byte (0x20..0x2F), 0 when none.
    inter_byte: u8 = 0,
    /// Accumulator for a UTF-8 codepoint being decoded from the input stream.
    utf8_acc: u21 = 0,
    /// Number of UTF-8 continuation bytes still expected for the codepoint in `utf8_acc`.
    utf8_remaining: u8 = 0,
    /// The character being decoded came after an ESC (Alt held).
    utf8_alt: bool = false,
    /// Set by the caller after it sends `CSI 6 n`; `CSI row ; col R` is then a cursor
    /// report instead of a modified F3 key.
    expect_cpr: bool = false,
    /// Bracketed paste: bytes of the end marker matched so far.
    paste_match: u8 = 0,
    paste_bufs: [2][paste_chunk]u8 = undefined,
    paste_cur: u1 = 0,
    paste_len: usize = 0,

    const Self = @This();

    const State = enum {
        ground,
        escape,
        csi_entry,
        csi_param,
        csi_intermediate,
        ss3,
        utf8_2,
        utf8_3,
        utf8_4,
        paste,
    };

    /// Parse a single byte, potentially returning an event
    pub fn feed(self: *Self, byte: u8) ?Event {
        return switch (self.state) {
            .ground => self.handleGround(byte),
            .escape => self.handleEscape(byte),
            .csi_entry => self.handleCsiEntry(byte),
            .csi_param => self.handleCsiParam(byte),
            .csi_intermediate => self.handleCsiIntermediate(byte),
            .ss3 => self.handleSs3(byte),
            .utf8_2, .utf8_3, .utf8_4 => self.handleUtf8Continuation(byte),
            .paste => self.handlePaste(byte),
        };
    }

    /// True while bytes are held that a later byte could still complete (a lone ESC, a
    /// sequence or UTF-8 character cut off mid-way). The caller then owes a `timeout()`
    /// call once its escape timeout passes with no input. Never true inside a paste: a
    /// paste ends only at its end marker.
    pub fn pending(self: *const Self) bool {
        return switch (self.state) {
            .ground, .paste => false,
            else => true,
        };
    }

    /// Resolve what is held after the escape timeout: a lone ESC is the Escape key, ESC
    /// plus the start of a sequence is Alt with that byte, a cut-off UTF-8 character is
    /// dropped. Returns null when nothing was held.
    pub fn timeout(self: *Self) ?Event {
        const st = self.state;
        self.state = .ground;
        self.utf8_remaining = 0;
        self.utf8_acc = 0;
        switch (st) {
            .escape => return Event{ .key = KeyEvent.special(.escape) },
            .csi_entry => if (self.intermediate == 0) {
                return Event{ .key = .{ .key = .{ .char = '[' }, .modifiers = .{ .alt = true } } };
            },
            .ss3 => return Event{ .key = .{ .key = .{ .char = 'O' }, .modifiers = .{ .alt = true } } },
            else => {},
        }
        self.utf8_alt = false;
        return null;
    }

    /// Reset parser state
    pub fn reset(self: *Self) void {
        self.state = .ground;
        self.param_count = 0;
        self.intermediate = 0;
        self.inter_byte = 0;
        self.utf8_acc = 0;
        self.utf8_remaining = 0;
        self.utf8_alt = false;
        self.paste_match = 0;
        self.paste_len = 0;
        @memset(&self.params, 0);
    }

    fn handleGround(self: *Self, byte: u8) ?Event {
        if (byte == 0x1B) {
            self.state = .escape;
            return null;
        }
        if (byte < 0x20) return controlKey(byte, .{});
        if (byte == 0x7F) return Event{ .key = KeyEvent.special(.backspace) };
        if (byte < 0x80) return Event{ .key = KeyEvent.char(byte) };
        return self.startUtf8(byte, false);
    }

    /// Seed the accumulator with a UTF-8 lead byte; null and ground for an invalid one.
    fn startUtf8(self: *Self, byte: u8, alt: bool) ?Event {
        self.utf8_alt = alt;
        if (byte >= 0xC2 and byte < 0xE0) {
            self.utf8_acc = byte & 0x1F;
            self.utf8_remaining = 1;
            self.state = .utf8_2;
        } else if (byte >= 0xE0 and byte < 0xF0) {
            self.utf8_acc = byte & 0x0F;
            self.utf8_remaining = 2;
            self.state = .utf8_3;
        } else if (byte >= 0xF0 and byte < 0xF5) {
            self.utf8_acc = byte & 0x07;
            self.utf8_remaining = 3;
            self.state = .utf8_4;
        } else {
            self.state = .ground;
            self.utf8_alt = false;
        }
        return null;
    }

    fn controlKey(byte: u8, mods_in: Modifiers) ?Event {
        var mods = mods_in;
        const k: KeyEvent = switch (byte) {
            0x00 => .{ .key = .{ .special = .null }, .modifiers = mods },
            0x09 => .{ .key = .{ .special = .tab }, .modifiers = mods },
            0x0A, 0x0D => .{ .key = .{ .special = .enter }, .modifiers = mods },
            0x01...0x08, 0x0B, 0x0C, 0x0E...0x1A => blk: {
                mods.ctrl = true;
                break :blk .{ .key = .{ .char = 'a' + byte - 1 }, .modifiers = mods };
            },
            0x1C...0x1F => blk: {
                mods.ctrl = true;
                break :blk .{ .key = .{ .char = "\\]^_"[byte - 0x1C] }, .modifiers = mods };
            },
            else => return null,
        };
        return Event{ .key = k };
    }

    fn handleEscape(self: *Self, byte: u8) ?Event {
        switch (byte) {
            '[' => {
                self.state = .csi_entry;
                self.param_count = 0;
                self.intermediate = 0;
                self.inter_byte = 0;
                @memset(&self.params, 0);
                return null;
            },
            'O' => {
                self.state = .ss3;
                return null;
            },
            0x1B => {
                // Double ESC: the first is the Escape key, the second may start a sequence.
                return Event{ .key = KeyEvent.special(.escape) };
            },
            0x7F => {
                self.state = .ground;
                return Event{ .key = .{ .key = .{ .special = .backspace }, .modifiers = .{ .alt = true } } };
            },
            0x00...0x1A, 0x1C...0x1F => {
                self.state = .ground;
                return controlKey(byte, .{ .alt = true });
            },
            0x20...0x4E, 0x50...0x5A, 0x5C...0x7E => {
                self.state = .ground;
                return Event{ .key = .{ .key = .{ .char = byte }, .modifiers = .{ .alt = true } } };
            },
            0x80...0xFF => return self.startUtf8(byte, true),
        }
    }

    fn handleCsiEntry(self: *Self, byte: u8) ?Event {
        if (byte >= '0' and byte <= '9') {
            self.params[0] = byte - '0';
            self.param_count = 1;
            self.state = .csi_param;
            return null;
        } else if (byte == ';') {
            self.param_count = 2;
            self.state = .csi_param;
            return null;
        } else if (byte == '<' or byte == '>' or byte == '?' or byte == '=') {
            self.intermediate = byte;
            self.state = .csi_param;
            return null;
        }
        return self.handleCsiParam(byte);
    }

    fn handleCsiParam(self: *Self, byte: u8) ?Event {
        if (byte >= '0' and byte <= '9') {
            if (self.param_count == 0) self.param_count = 1;
            const idx = self.param_count - 1;
            if (idx < self.params.len) {
                // Saturate: a crafted oversized parameter must not trip overflow checks.
                self.params[idx] = self.params[idx] *| 10 +| @as(u16, byte - '0');
            }
            return null;
        } else if (byte == ';') {
            if (self.param_count == 0) self.param_count = 1;
            if (self.param_count < self.params.len) self.param_count += 1;
            return null;
        } else if (byte == ':') {
            // Sub-parameters (kitty, colon SGR) are not used by any key we decode.
            return null;
        } else if (byte >= 0x20 and byte < 0x30) {
            self.inter_byte = byte;
            self.state = .csi_intermediate;
            return null;
        } else if (byte == 0x1B) {
            // A new sequence starts before this one finished: drop the broken one.
            self.state = .escape;
            return null;
        }
        return self.handleCsiFinal(byte);
    }

    fn handleCsiIntermediate(self: *Self, byte: u8) ?Event {
        if (byte >= 0x20 and byte < 0x30) {
            self.inter_byte = byte;
            return null;
        }
        if (byte == 0x1B) {
            self.state = .escape;
            return null;
        }
        return self.handleCsiFinal(byte);
    }

    fn handleCsiFinal(self: *Self, byte: u8) ?Event {
        self.state = .ground;
        if (byte < 0x40 or byte > 0x7E) return null;

        if (self.intermediate == '<') return self.parseSgrMouse(byte);
        if (self.intermediate == '?') {
            if (byte == 'y' and self.inter_byte == '$' and self.param_count >= 2) {
                return Event{ .mode_report = .{ .mode = self.params[0], .value = self.params[1] } };
            }
            return null;
        }
        if (self.intermediate != 0 or self.inter_byte != 0) return null;

        const mods = self.parseModifiers();
        return switch (byte) {
            'A' => specialWith(.up, mods),
            'B' => specialWith(.down, mods),
            'C' => specialWith(.right, mods),
            'D' => specialWith(.left, mods),
            'H' => specialWith(.home, mods),
            'F' => specialWith(.end, mods),
            'P' => specialWith(.f1, mods),
            'Q' => specialWith(.f2, mods),
            'R' => blk: {
                if (self.expect_cpr and self.param_count >= 2) {
                    self.expect_cpr = false;
                    break :blk Event{ .cursor_report = .{
                        .y = self.params[0] -| 1,
                        .x = self.params[1] -| 1,
                    } };
                }
                break :blk specialWith(.f3, mods);
            },
            'S' => specialWith(.f4, mods),
            'Z' => Event{ .key = KeyEvent.special(.backtab) },
            '~' => self.parseTildeKey(),
            'u' => self.parseCsiU(),
            'I' => Event{ .focus = .gained },
            'O' => Event{ .focus = .lost },
            else => null,
        };
    }

    fn specialWith(k: Key, mods: Modifiers) Event {
        return Event{ .key = .{ .key = .{ .special = k }, .modifiers = mods } };
    }

    /// `CSI code ; mods u` (fixterms / kitty basic): a key by its code point.
    fn parseCsiU(self: *Self) ?Event {
        if (self.param_count == 0) return null;
        const mods = self.parseModifiers();
        const code = self.params[0];
        const k: KeyEvent = switch (code) {
            9 => .{ .key = .{ .special = .tab }, .modifiers = mods },
            13 => .{ .key = .{ .special = .enter }, .modifiers = mods },
            27 => .{ .key = .{ .special = .escape }, .modifiers = mods },
            127 => .{ .key = .{ .special = .backspace }, .modifiers = mods },
            else => blk: {
                if (code < 0x20 or code > 0x10FFFF) return null;
                break :blk .{ .key = .{ .char = @intCast(code) }, .modifiers = mods };
            },
        };
        return Event{ .key = k };
    }

    fn parseTildeKey(self: *Self) ?Event {
        const param = if (self.param_count > 0) self.params[0] else 0;
        if (param == 200) {
            self.state = .paste;
            self.paste_match = 0;
            self.paste_len = 0;
            return null;
        }
        if (param == 201) return null; // an end marker outside a paste
        if (param == 27 and self.param_count >= 3) {
            // xterm modifyOtherKeys: CSI 27 ; mods ; code ~
            self.params[0] = self.params[2];
            self.param_count = 2;
            return self.parseCsiU();
        }
        const modifiers = self.parseModifiers();

        const key: Key = switch (param) {
            1, 7 => .home,
            2 => .insert,
            3 => .delete,
            4, 8 => .end,
            5 => .page_up,
            6 => .page_down,
            11 => .f1,
            12 => .f2,
            13 => .f3,
            14 => .f4,
            15 => .f5,
            17 => .f6,
            18 => .f7,
            19 => .f8,
            20 => .f9,
            21 => .f10,
            23 => .f11,
            24 => .f12,
            else => return null,
        };

        return Event{
            .key = .{
                .key = .{ .special = key },
                .modifiers = modifiers,
            },
        };
    }

    fn parseSgrMouse(self: *Self, final: u8) ?Event {
        if (final != 'M' and final != 'm') return null;
        if (self.param_count < 3) return null;

        const button_code = self.params[0];
        const x = if (self.params[1] > 0) self.params[1] - 1 else 0;
        const y = if (self.params[2] > 0) self.params[2] - 1 else 0;

        const button: MouseButton = switch (button_code & 0x03) {
            0 => .left,
            1 => .middle,
            2 => .right,
            3 => .release,
            else => unreachable,
        };

        const is_scroll = (button_code & 64) != 0;
        const is_drag = (button_code & 32) != 0;

        const kind: MouseEventKind = if (is_scroll)
            (if (button_code & 1 == 0) .scroll_up else .scroll_down)
        else if (is_drag)
            .drag
        else if (final == 'M')
            .press
        else
            .release;

        return Event{
            .mouse = .{
                .x = x,
                .y = y,
                .button = button,
                .kind = kind,
                .modifiers = .{
                    .shift = (button_code & 4) != 0,
                    .alt = (button_code & 8) != 0,
                    .ctrl = (button_code & 16) != 0,
                },
            },
        };
    }

    fn parseModifiers(self: *Self) Modifiers {
        if (self.param_count < 2) return .{};
        const m = self.params[1];
        if (m == 0) return .{};
        // Modifier encoding: 1 + (shift) + (alt*2) + (ctrl*4) + (meta*8)
        const mod = m - 1;
        return .{
            .shift = (mod & 1) != 0,
            .alt = (mod & 2) != 0,
            .ctrl = (mod & 4) != 0,
            .super = (mod & 8) != 0,
        };
    }

    fn handleSs3(self: *Self, byte: u8) ?Event {
        self.state = .ground;
        return switch (byte) {
            'A' => Event{ .key = KeyEvent.special(.up) },
            'B' => Event{ .key = KeyEvent.special(.down) },
            'C' => Event{ .key = KeyEvent.special(.right) },
            'D' => Event{ .key = KeyEvent.special(.left) },
            'H' => Event{ .key = KeyEvent.special(.home) },
            'F' => Event{ .key = KeyEvent.special(.end) },
            'M' => Event{ .key = KeyEvent.special(.enter) },
            'P' => Event{ .key = KeyEvent.special(.f1) },
            'Q' => Event{ .key = KeyEvent.special(.f2) },
            'R' => Event{ .key = KeyEvent.special(.f3) },
            'S' => Event{ .key = KeyEvent.special(.f4) },
            0x1B => blk: {
                self.state = .escape;
                break :blk null;
            },
            else => null,
        };
    }

    fn handleUtf8Continuation(self: *Self, byte: u8) ?Event {
        // A valid continuation byte is 0b10xxxxxx.
        if ((byte & 0xC0) != 0x80) {
            // Malformed: drop the partial codepoint and reprocess this byte from ground so
            // the following keystroke is not swallowed.
            self.utf8_acc = 0;
            self.utf8_remaining = 0;
            self.utf8_alt = false;
            self.state = .ground;
            return self.handleGround(byte);
        }

        self.utf8_acc = (self.utf8_acc << 6) | (byte & 0x3F);
        self.utf8_remaining -= 1;

        if (self.utf8_remaining == 0) {
            const cp = self.utf8_acc;
            const alt = self.utf8_alt;
            self.utf8_acc = 0;
            self.utf8_alt = false;
            self.state = .ground;
            if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
            return Event{ .key = .{ .key = .{ .char = cp }, .modifiers = .{ .alt = alt } } };
        }

        self.state = switch (self.utf8_remaining) {
            1 => .utf8_2,
            2 => .utf8_3,
            else => .utf8_4,
        };
        return null;
    }

    /// Inside a bracketed paste every byte is text until `ESC [ 201 ~`. Text is handed out
    /// in pieces of at most `paste_chunk` bytes, cut on a UTF-8 boundary, alternating
    /// between two buffers so a piece stays valid until the next event.
    fn handlePaste(self: *Self, byte: u8) ?Event {
        if (byte == paste_end_marker[self.paste_match]) {
            self.paste_match += 1;
            if (self.paste_match == paste_end_marker.len) {
                self.paste_match = 0;
                self.state = .ground;
                return self.flushPaste(self.paste_len);
            }
            return null;
        }
        // The held marker prefix was text after all.
        var held: [paste_end_marker.len]u8 = undefined;
        const n_held = self.paste_match;
        @memcpy(held[0..n_held], paste_end_marker[0..n_held]);
        self.paste_match = 0;

        var out: ?Event = null;
        if (self.paste_len + n_held + 1 > paste_chunk) out = self.flushPaste(utf8Boundary(self.pasteBuf()[0..self.paste_len]));
        const buf = self.pasteBuf();
        @memcpy(buf[self.paste_len..][0..n_held], held[0..n_held]);
        self.paste_len += n_held;
        if (byte == paste_end_marker[0]) {
            self.paste_match = 1;
        } else {
            buf[self.paste_len] = byte;
            self.paste_len += 1;
        }
        return out;
    }

    fn pasteBuf(self: *Self) *[paste_chunk]u8 {
        return &self.paste_bufs[self.paste_cur];
    }

    /// Hand out the first `n` bytes of the current paste buffer; the rest moves to the
    /// other buffer, which becomes current.
    fn flushPaste(self: *Self, n: usize) ?Event {
        const cur = self.paste_cur;
        const next: u1 = cur ^ 1;
        const rest = self.paste_len - n;
        @memcpy(self.paste_bufs[next][0..rest], self.paste_bufs[cur][n..self.paste_len]);
        self.paste_cur = next;
        self.paste_len = rest;
        if (n == 0) return null;
        return Event{ .paste = self.paste_bufs[cur][0..n] };
    }

    /// Length of the longest prefix of `b` that does not end inside a UTF-8 sequence.
    fn utf8Boundary(b: []const u8) usize {
        var i = b.len;
        var back: usize = 0;
        while (i > 0 and back < 3) : (back += 1) {
            const c = b[i - 1];
            if (c & 0xC0 != 0x80) {
                const need = std.unicode.utf8ByteSequenceLength(c) catch return b.len;
                return if (back + 1 >= need) b.len else i - 1;
            }
            i -= 1;
        }
        return b.len;
    }
};

test "Parser basic keys" {
    var p = Parser{};

    // Simple character
    const a = p.feed('a');
    try std.testing.expect(a != null);
    try std.testing.expectEqual(@as(u21, 'a'), a.?.key.key.char);

    // Enter
    const enter = p.feed(0x0D);
    try std.testing.expect(enter != null);
    try std.testing.expect(enter.?.key.key == .special);
}

test "Parser escape sequences" {
    var p = Parser{};

    // Up arrow: ESC [ A
    _ = p.feed(0x1B);
    _ = p.feed('[');
    const up = p.feed('A');
    try std.testing.expect(up != null);
    try std.testing.expect(up.?.key.key.special == .up);
}

test "Parser Ctrl+C" {
    var p = Parser{};
    const event_opt = p.feed(0x03); // Ctrl+C
    try std.testing.expect(event_opt != null);
    const e = event_opt.?;
    try std.testing.expect(e.isCtrlC());
}

fn feedBytes(p: *Parser, bytes: []const u8) ?Event {
    var result: ?Event = null;
    for (bytes) |b| {
        if (p.feed(b)) |ev| result = ev;
    }
    return result;
}

test "Parser UTF-8 2-byte (é)" {
    var p = Parser{};
    // U+00E9 'é' == C3 A9
    const ev = feedBytes(&p, "\xC3\xA9");
    try std.testing.expect(ev != null);
    try std.testing.expect(ev.?.key.key == .char);
    try std.testing.expectEqual(@as(u21, 0x00E9), ev.?.key.key.char);
    try std.testing.expect(p.state == .ground);
}

test "Parser UTF-8 3-byte (日)" {
    var p = Parser{};
    // U+65E5 '日' == E6 97 A5
    try std.testing.expect(p.feed(0xE6) == null);
    try std.testing.expect(p.feed(0x97) == null);
    const ev = p.feed(0xA5);
    try std.testing.expect(ev != null);
    try std.testing.expect(ev.?.key.key == .char);
    try std.testing.expectEqual(@as(u21, 0x65E5), ev.?.key.key.char);
    try std.testing.expect(p.state == .ground);
}

test "Parser UTF-8 4-byte (😀) decodes above U+FFFF" {
    var p = Parser{};
    // U+1F600 '😀' == F0 9F 98 80
    try std.testing.expect(p.feed(0xF0) == null);
    try std.testing.expect(p.feed(0x9F) == null);
    try std.testing.expect(p.feed(0x98) == null);
    const ev = p.feed(0x80);
    try std.testing.expect(ev != null);
    try std.testing.expect(ev.?.key.key == .char);
    try std.testing.expectEqual(@as(u21, 0x1F600), ev.?.key.key.char);
    try std.testing.expect(p.state == .ground);
}

test "Parser ASCII byte after completed UTF-8 sequence is delivered" {
    var p = Parser{};
    const jp = feedBytes(&p, "\xE6\x97\xA5"); // 日
    try std.testing.expect(jp != null);
    try std.testing.expectEqual(@as(u21, 0x65E5), jp.?.key.key.char);
    // The next keystroke must still arrive.
    const a = p.feed('a');
    try std.testing.expect(a != null);
    try std.testing.expectEqual(@as(u21, 'a'), a.?.key.key.char);
}

test "Parser malformed UTF-8 continuation recovers the following byte" {
    var p = Parser{};
    // Start a 3-byte sequence then feed a non-continuation ASCII byte.
    try std.testing.expect(p.feed(0xE6) == null);
    const a = p.feed('a'); // not a continuation byte
    try std.testing.expect(a != null);
    try std.testing.expectEqual(@as(u21, 'a'), a.?.key.key.char);
    try std.testing.expect(p.state == .ground);
}

test "Parser CSI oversized parameter saturates instead of overflowing" {
    var p = Parser{};
    // ESC [ 70000 ~ : 70000 > u16 max; must not panic and must saturate.
    _ = p.feed(0x1B);
    _ = p.feed('[');
    for ("70000") |d| _ = p.feed(d);
    _ = p.feed('~');
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), p.params[0]);
    try std.testing.expect(p.state == .ground);
}

test "audit: Alt with a UTF-8 character keeps the character" {
    var p = Parser{};
    const ev = feedBytes(&p, "\x1b\xC3\xA9");
    try std.testing.expect(ev != null);
    try std.testing.expectEqual(@as(u21, 0xE9), ev.?.key.key.char);
    try std.testing.expect(ev.?.key.modifiers.alt);
}

test "audit: modifiers on arrow keys (CSI 1;5A is Ctrl+Up)" {
    var p = Parser{};
    const ev = feedBytes(&p, "\x1b[1;5A");
    try std.testing.expect(ev != null);
    try std.testing.expect(ev.?.key.key.special == .up);
    try std.testing.expect(ev.?.key.modifiers.ctrl);
}

test "audit: a newline inside a bracketed paste is not an Enter key" {
    var p = Parser{};
    for ("\x1b[200~hi\r\x1b[201~") |b| {
        if (p.feed(b)) |ev| try std.testing.expect(!ev.isEnter());
    }
}

test "a lone ESC is held until timeout, then it is the Escape key" {
    var p = Parser{};
    try std.testing.expect(p.feed(0x1B) == null);
    try std.testing.expect(p.pending());
    const ev = p.timeout().?;
    try std.testing.expect(ev.isEscape());
    try std.testing.expect(!p.pending());
    // The next byte is its own key, not Alt+key.
    const a = p.feed('a').?;
    try std.testing.expect(!a.key.modifiers.alt);
}

test "ESC followed by a byte before the timeout is a sequence, after it is two keys" {
    var p = Parser{};
    _ = p.feed(0x1B);
    const alt_x = p.feed('x').?;
    try std.testing.expect(alt_x.key.modifiers.alt);

    var q = Parser{};
    _ = q.feed(0x1B);
    _ = q.feed('[');
    try std.testing.expect(q.pending());
    const alt_bracket = q.timeout().?;
    try std.testing.expectEqual(@as(u21, '['), alt_bracket.key.key.char);
    try std.testing.expect(alt_bracket.key.modifiers.alt);
}

test "ESC CR is Alt+Enter; CSI 13;2u is Shift+Enter" {
    var p = Parser{};
    const ae = feedBytes(&p, "\x1b\r").?;
    try std.testing.expect(ae.isEnter() and ae.key.modifiers.alt);
    const se = feedBytes(&p, "\x1b[13;2u").?;
    try std.testing.expect(se.isEnter() and se.key.modifiers.shift);
    const me = feedBytes(&p, "\x1b[27;2;13~").?;
    try std.testing.expect(me.isEnter() and me.key.modifiers.shift);
}

test "bracketed paste arrives as paste text, end marker removed, partial marker kept" {
    var p = Parser{};
    var got: [64]u8 = undefined;
    var n: usize = 0;
    for ("\x1b[200~a\x1b[20x\nb\x1b[201~z") |b| {
        if (p.feed(b)) |ev| switch (ev) {
            .paste => |t| {
                @memcpy(got[n..][0..t.len], t);
                n += t.len;
            },
            .key => |k| try std.testing.expectEqual(@as(u21, 'z'), k.key.char),
            else => return error.TestUnexpectedResult,
        };
    }
    try std.testing.expectEqualStrings("a\x1b[20x\nb", got[0..n]);
}

test "a long paste is delivered in pieces cut on UTF-8 boundaries" {
    var p = Parser{};
    var total: usize = 0;
    var pieces: usize = 0;
    for ("\x1b[200~") |b| _ = p.feed(b);
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        for ("\u{4E2D}") |b| {
            if (p.feed(b)) |ev| {
                try std.testing.expect(std.unicode.utf8ValidateSlice(ev.paste));
                total += ev.paste.len;
                pieces += 1;
            }
        }
    }
    for ("\x1b[201~") |b| {
        if (p.feed(b)) |ev| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(ev.paste));
            total += ev.paste.len;
            pieces += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 15000), total);
    try std.testing.expect(pieces >= 4);
}

test "DECRPM answer for synchronized output (CSI ? 2026 ; 2 $ y)" {
    var p = Parser{};
    const ev = feedBytes(&p, "\x1b[?2026;2$y").?;
    try std.testing.expectEqual(@as(u16, 2026), ev.mode_report.mode);
    try std.testing.expectEqual(@as(u16, 2), ev.mode_report.value);
}

test "CSI r;c R is a cursor report only when one was asked for" {
    var p = Parser{};
    const f3 = feedBytes(&p, "\x1b[1;5R").?;
    try std.testing.expect(f3.key.key.special == .f3 and f3.key.modifiers.ctrl);
    p.expect_cpr = true;
    const cpr = feedBytes(&p, "\x1b[24;80R").?;
    try std.testing.expectEqual(@as(u16, 23), cpr.cursor_report.y);
    try std.testing.expectEqual(@as(u16, 79), cpr.cursor_report.x);
}

test "ESC inside a CSI abandons it and starts over" {
    var p = Parser{};
    const ev = feedBytes(&p, "\x1b[1\x1b[B").?;
    try std.testing.expect(ev.key.key.special == .down);
}
