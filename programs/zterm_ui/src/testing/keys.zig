//! Keys against ncurses' entry for xterm-256color, and keys and mouse read back by zig_tui's
//! input parser, which was written for terminals and not for this.

const std = @import("std");
const zui = @import("zui");
const tu = @import("zterm_ui");
const tui = @import("tui_input");
const testing = std.testing;
const Key = zui.event.Key;
const keys = tu.keys;

/// The key a terminfo capability is about.
fn keyFor(name: []const u8) ?Key {
    const Named = struct { []const u8, u32 };
    const plain = [_]Named{
        .{ "kcuu1", 0xff52 }, .{ "kcud1", 0xff54 }, .{ "kcuf1", 0xff53 }, .{ "kcub1", 0xff51 },
        .{ "khome", 0xff50 }, .{ "kend", 0xff57 },  .{ "kich1", 0xff63 }, .{ "kdch1", 0xffff },
        .{ "kpp", 0xff55 },   .{ "knp", 0xff56 },   .{ "kbs", 0xff08 },   .{ "kcbt", 0xfe20 },
    };
    for (plain) |p| if (std.mem.eql(u8, name, p[0])) return .{ .sym = p[1] };
    if (std.mem.eql(u8, name, "kri")) return .{ .sym = 0xff52, .mods = .{ .shift = true } };
    if (std.mem.eql(u8, name, "kind")) return .{ .sym = 0xff54, .mods = .{ .shift = true } };
    const Mods = zui.event.Mods;
    if (name.len >= 3 and name[1] == 'f') {
        const n = std.fmt.parseInt(u32, name[2..], 10) catch return null;
        const groups = [_]Mods{ .{}, .{ .shift = true }, .{ .ctrl = true }, .{ .ctrl = true, .shift = true }, .{ .alt = true }, .{ .alt = true, .shift = true } };
        return .{ .sym = 0xffbe + (n - 1) % 12, .mods = groups[(n - 1) / 12] };
    }
    // kUP is shifted, kUP3 with Alt, and so on by xterm's numbers.
    const shifted = [_]Named{
        .{ "kUP", 0xff52 },  .{ "kDN", 0xff54 }, .{ "kRIT", 0xff53 }, .{ "kLFT", 0xff51 }, .{ "kHOM", 0xff50 },
        .{ "kEND", 0xff57 }, .{ "kIC", 0xff63 }, .{ "kDC", 0xffff },  .{ "kPRV", 0xff55 }, .{ "kNXT", 0xff56 },
    };
    for (shifted) |p| if (std.mem.startsWith(u8, name, p[0])) {
        const m = if (name.len == p[0].len) 2 else name[p[0].len] - '0';
        return .{ .sym = p[1], .mods = .{ .shift = (m - 1) & 1 != 0, .alt = (m - 1) & 2 != 0, .ctrl = (m - 1) & 4 != 0 } };
    };
    return null;
}

test "every key is what terminfo says xterm-256color sends" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("../testdata/xterm-keys.txt"), '\n');
    var n: usize = 0;
    var others: usize = 0;
    while (lines.next()) |l| {
        const eq = std.mem.indexOfScalar(u8, l, '=').?;
        var want: [32]u8 = undefined;
        var w: usize = 0;
        var i = eq + 1;
        while (i < l.len) : (w += 1) {
            if (std.mem.startsWith(u8, l[i..], "\\E")) {
                want[w] = 0x1b;
                i += 2;
            } else if (l[i] == '^') {
                want[w] = if (l[i + 1] == '?') 0x7f else l[i + 1] & 0x1f;
                i += 2;
            } else {
                want[w] = l[i];
                i += 1;
            }
        }
        const k = keyFor(l[0..eq]) orelse {
            others += 1;
            continue;
        };
        // Terminfo describes the application mode programs switch on.
        var b: [keys.max]u8 = undefined;
        testing.expectEqualStrings(want[0..w], keys.encode(&b, k, .{ .app_cursor = true })) catch |e| {
            std.debug.print("{s}\n", .{l});
            return e;
        };
        n += 1;
    }
    // The rest: the keypad's application mode, the mouse, focus and begin.
    try testing.expectEqual(@as(usize, 159), n + others);
    try testing.expectEqual(@as(usize, 22), others);
}

fn readBack(bytes: []const u8) !tui.Event {
    var p: tui.Parser = .{};
    var got: ?tui.Event = null;
    for (bytes) |c| if (p.feed(c)) |e| {
        try testing.expect(got == null);
        got = e;
    };
    return got orelse p.timeout() orelse error.NothingRead;
}

test "a program that reads keys gets the key that was pressed, in both cursor modes" {
    const S = tui.Key;
    const Pair = struct { u32, S };
    for ([_]Pair{
        .{ 0xff52, .up },      .{ 0xff54, .down },      .{ 0xff51, .left },   .{ 0xff53, .right },  .{ 0xff50, .home }, .{ 0xff57, .end },
        .{ 0xff55, .page_up }, .{ 0xff56, .page_down }, .{ 0xff63, .insert }, .{ 0xffff, .delete }, .{ 0xffbe, .f1 },   .{ 0xffbf, .f2 },
        .{ 0xffc0, .f3 },      .{ 0xffc1, .f4 },        .{ 0xffc2, .f5 },     .{ 0xffc3, .f6 },     .{ 0xffc4, .f7 },   .{ 0xffc5, .f8 },
        .{ 0xffc6, .f9 },      .{ 0xffc7, .f10 },       .{ 0xffc8, .f11 },    .{ 0xffc9, .f12 },
    }) |pair| for (0..8) |m| for ([_]bool{ false, true }) |app| {
        var b: [keys.max]u8 = undefined;
        const k: Key = .{ .sym = pair[0], .mods = .{ .shift = m & 1 != 0, .alt = m & 2 != 0, .ctrl = m & 4 != 0 } };
        const e = try readBack(keys.encode(&b, k, .{ .app_cursor = app }));
        try testing.expectEqual(pair[1], e.key.key.special);
        try testing.expect(e.key.modifiers.shift == k.mods.shift and e.key.modifiers.alt == k.mods.alt and e.key.modifiers.ctrl == k.mods.ctrl);
    };
}

test "text is sent as it is, Control's too, and after ESC with Alt" {
    const Case = struct { Key, []const u8 };
    for ([_]Case{
        .{ .{ .sym = 'a', .text = "a" }, "a" },
        .{ .{ .sym = 0x20ac, .text = "\u{20ac}" }, "\u{20ac}" },
        .{ .{ .sym = 'c', .mods = .{ .ctrl = true }, .text = "\x03" }, "\x03" },
        .{ .{ .sym = 'b', .mods = .{ .alt = true }, .text = "b" }, "\x1bb" },
        .{ .{ .sym = ' ', .mods = .{ .ctrl = true }, .text = "\x00" }, "\x00" },
        .{ .{ .sym = 0xff0d, .text = "\r" }, "\r" },
        .{ .{ .sym = 0xff8d }, "\r" },
        .{ .{ .sym = 0xff1b, .text = "\x1b" }, "\x1b" },
        .{ .{ .sym = 0xff09, .text = "\t" }, "\t" },
        .{ .{ .sym = 0xff08, .text = "\x08" }, "\x7f" },
        .{ .{ .sym = 0xff08, .mods = .{ .ctrl = true }, .text = "\x08" }, "\x08" },
        .{ .{ .sym = 0xff08, .mods = .{ .alt = true }, .text = "\x08" }, "\x1b\x7f" },
        // Nothing: modifiers alone, the desktop's own, keys without a sequence.
        .{ .{ .sym = 0xffe1, .mods = .{ .shift = true } }, "" },
        .{ .{ .sym = 'q', .mods = .{ .super = true }, .text = "q" }, "" },
        .{ .{ .sym = 0xff52, .mods = .{ .super = true } }, "" },
        .{ .{ .sym = 0x1008ff12 }, "" },
    }) |c| {
        var b: [keys.max]u8 = undefined;
        try testing.expectEqualStrings(c[1], keys.encode(&b, c[0], .{}));
    }
}

test "mouse: a program gets what it asked for and no more" {
    const M = @FieldType(tu.engine.terminal.Modes, "mouse_tracking");
    const mouse = tu.mouse;
    for ([_]M{ .none, .x10, .normal, .button, .any }) |mode| for ([_]bool{ false, true }) |sgr| {
        const modes: tu.engine.terminal.Modes = .{ .mouse_tracking = mode, .mouse_sgr = sgr };
        var b: [mouse.max]u8 = undefined;
        const Case = struct { mouse.Report, bool };
        for ([_]Case{
            .{ .{ .kind = .press, .button = 0, .row = 4, .col = 9 }, mode != .none },
            .{ .{ .kind = .release, .button = 0, .row = 4, .col = 9 }, mode != .none and mode != .x10 },
            .{ .{ .kind = .move, .button = 0, .row = 4, .col = 9 }, mode == .button or mode == .any },
            .{ .{ .kind = .move, .button = 3, .row = 4, .col = 9 }, mode == .any },
            .{ .{ .kind = .press, .button = 64, .row = 4, .col = 9 }, mode != .none },
        }) |c| {
            const s = mouse.encode(&b, &modes, c[0]);
            try testing.expectEqual(c[1], s.len > 0);
            if (s.len == 0 or !sgr) continue;
            const e = (try readBack(s)).mouse;
            try testing.expect(e.x == 9 and e.y == 4);
            try testing.expectEqual(@as(@TypeOf(e.kind), switch (c[0].kind) {
                .press => if (c[0].button == 64) .scroll_up else .press,
                .release => .release,
                .move => .drag,
            }), e.kind);
            if (c[0].kind == .move) try testing.expectEqual(@as(@TypeOf(e.button), if (c[0].button == 3) .release else .left), e.button);
        }
    };
    // The old encoding, as xterm's control sequences describe it: 32 is added to each, from 1.
    var b: [mouse.max]u8 = undefined;
    const old: tu.engine.terminal.Modes = .{ .mouse_tracking = .normal };
    try testing.expectEqualStrings("\x1b[M !!", mouse.encode(&b, &old, .{ .kind = .press, .button = 0, .row = 0, .col = 0 }));
    try testing.expectEqualStrings("\x1b[M#!!", mouse.encode(&b, &old, .{ .kind = .release, .button = 2, .row = 0, .col = 0 }));
    try testing.expectEqualStrings("\x1b[M8!!", mouse.encode(&b, &old, .{ .kind = .press, .button = 0, .row = 0, .col = 0, .alt = true, .ctrl = true }));
    // Where it has no number for the place it says nothing, rather than another place.
    try testing.expectEqualStrings("", mouse.encode(&b, &old, .{ .kind = .press, .button = 0, .row = 0, .col = 223 }));
}
