//! Making an account at the login screen.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const login = @import("zcomp_login");
const accounts = @import("accounts");
const page = login.account;
const Permission = page.Permission;
const NewAccount = page.NewAccount;
const testing = std.testing;
const expect = testing.expect;
const sym = zui.event.sym;

pub const What = enum { permission, refused, first, filled, problems, again, password };

/// Each at the size that its window has.
pub fn size(comptime what: What) [2]u32 {
    return switch (what) {
        .permission, .refused => .{ Permission.width, Permission.height },
        .first, .filled => .{ NewAccount.width, 458 },
        .problems, .again => .{ NewAccount.width, 414 },
        .password => .{ NewAccount.width, 302 },
    };
}

pub fn scene(comptime what: What, comptime scale: u16) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var asked: Asked = .{};
            if (what == .permission or what == .refused) {
                var p: Permission = undefined;
                try p.init(a, &asked, Asked.permission);
                defer p.deinit();
                open(&p, scale);
                if (what == .refused) p.refused();
                return p.ui.paintAll(s);
            }
            const first = what == .first or what == .filled;
            var n: NewAccount = undefined;
            try n.init(a, if (first) .first else if (what == .password) .password else .another, &asked, if (first) Asked.withText else Asked.without);
            defer n.deinit();
            open(&n, scale);
            try testing.expectEqual(size(what), [2]u32{ NewAccount.width, n.height() });
            switch (what) {
                .filled => {
                    type_(&n, "Anna Mu\u{f1}oz\ranna\rpass word\rpass word");
                    click(&n, &n.show);
                },
                .problems => {
                    type_(&n, "a:b\r9 lives\rone\rtwo\r");
                },
                .password => {
                    type_(&n, "one\rtwo\r");
                },
                .again => {
                    type_(&n, "\ranna\rpw\rpw\r");
                    n.failed(.name_taken);
                },
                else => {},
            }
            n.ui.paintAll(s);
        }
    }.render;
}

const Asked = struct {
    passwords: usize = 0,
    creates: usize = 0,
    cancels: usize = 0,
    texts: usize = 0,
    buf: [512]u8 = undefined,
    got: []const u8 = "",

    const permission: Permission.Calls = .{ .password = password, .cancel = cancel };
    const withText: NewAccount.Calls = .{ .create = create, .cancel = cancel, .text = toText };
    const without: NewAccount.Calls = .{ .create = create, .cancel = cancel, .text = null };

    fn of(ctx: *anyopaque) *Asked {
        return @ptrCast(@alignCast(ctx));
    }
    fn password(ctx: *anyopaque, p: []const u8) void {
        of(ctx).passwords += 1;
        of(ctx).got = std.fmt.bufPrint(&of(ctx).buf, "{s}", .{p}) catch unreachable;
    }
    fn create(ctx: *anyopaque, full: []const u8, name: []const u8, p: []const u8) void {
        of(ctx).creates += 1;
        of(ctx).got = std.fmt.bufPrint(&of(ctx).buf, "{s}|{s}|{s}", .{ full, name, p }) catch unreachable;
    }
    fn cancel(ctx: *anyopaque) void {
        of(ctx).cancels += 1;
    }
    fn toText(ctx: *anyopaque) void {
        of(ctx).texts += 1;
    }
};

const bullets = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}";
fn many(comptime n: usize) [n]u8 {
    return @splat('x');
}

fn open(p: anytype, scale: u16) void {
    p.ui.scale = scale;
    p.ui.theme.scale = scale;
    const o = p.options();
    p.ui.resize(o.width, o.height);
}
fn press(p: anytype, s: u32, text: []const u8) void {
    const k: zui.event.Key = .{ .sym = s, .text = text };
    const o = p.options();
    if (!o.on_key.?(o.ctx, k)) p.ui.dispatch(.{ .key = k });
}
fn type_(p: anytype, text: []const u8) void {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepointSlice()) |ch| press(p, switch (ch[0]) {
        '\r' => sym.@"return",
        '\t' => sym.tab,
        else => ch[0],
    }, ch);
}
fn click(p: anytype, b: *const zui.widgets.Button) void {
    const at = b.node.bounds;
    for ([_]bool{ true, false }) |down| p.ui.dispatch(.{ .button = .{ .x = @floatFromInt(at.x + 5), .y = @floatFromInt(at.y + 5), .pressed = down } });
}
fn nothingLeft(n: *NewAccount) !void {
    for ([_]*zui.widgets.TextField{ n.field(.password), n.field(.again) }) |f| {
        try expect(f.password and f.text().len == 0);
        try expect(std.mem.allEqual(u8, &f.edit.buf, 0));
    }
    try testing.expectEqualStrings("Show password", n.show.label);
}

test "the administrator's password: once at a time, forgotten at Escape, and no by the button" {
    var asked: Asked = .{};
    var p: Permission = undefined;
    try p.init(testing.allocator, &asked, Asked.permission);
    defer p.deinit();
    open(&p, 1);
    type_(&p, "\r");
    try expect(asked.passwords == 0);
    type_(&p, "secret\r");
    try expect(asked.passwords == 1 and p.busy and std.mem.allEqual(u8, &p.password.edit.buf, 0));
    try testing.expectEqualStrings("secret", asked.got);
    // Nothing is taken while it is checked.
    type_(&p, "x\r");
    press(&p, sym.escape, "");
    click(&p, &p.cancel);
    click(&p, &p.go_on);
    try expect(asked.passwords == 1 and asked.cancels == 0 and p.password.text().len == 0);
    p.refused();
    try testing.expectEqualStrings("That password was not accepted.", p.message.text);
    p.wait(4_294_967_295);
    try testing.expectEqualStrings("Too many attempts. Try again in 71582789 minutes.", p.message.text);
    type_(&p, "half");
    press(&p, sym.escape, "");
    try expect(asked.cancels == 1 and p.busy and std.mem.allEqual(u8, &p.password.edit.buf, 0));
    type_(&p, "x\r");
    click(&p, &p.cancel);
    try expect(asked.cancels == 1 and asked.passwords == 1);
}

test "an account by the keyboard alone, and nothing of the passwords stays" {
    for ([_]bool{ true, false }) |first| {
        var asked: Asked = .{};
        var n: NewAccount = undefined;
        try n.init(testing.allocator, if (first) .first else .another, &asked, if (first) Asked.withText else Asked.without);
        defer n.deinit();
        open(&n, 1);
        type_(&n, "Anna Mu\u{f1}oz\ranna\rpass word\rpass word\r");
        try testing.expectEqual(1, asked.creates);
        try testing.expectEqualStrings("Anna Mu\u{f1}oz|anna|pass word", asked.got);
        try nothingLeft(&n);
        // One at a time.
        type_(&n, "x\r");
        click(&n, &n.create);
        press(&n, sym.escape, "");
        try expect(asked.creates == 1 and asked.cancels == 0 and n.busy);
        n.failed(.failed);
        try testing.expectEqualStrings("The account could not be created.", n.message.text);
        // The names are there still, and the passwords are asked for again.
        type_(&n, "pw\rpw\r");
        try expect(asked.creates == 2);
        try testing.expectEqualStrings("Anna Mu\u{f1}oz|anna|pw", asked.got);
        // Tab goes to everything: the button that shows the password, and the one that makes the account.
        n.failed(.failed);
        type_(&n, "pw\tpw\t\r");
        try expect(!n.field(.password).password);
        type_(&n, if (first) "\t\r" else "\t\t\r");
        try testing.expectEqual(3, asked.creates);
        try nothingLeft(&n);
    }
}

test "the password can be seen, by who asks for it, and a program is never told it" {
    var asked: Asked = .{};
    var n: NewAccount = undefined;
    try n.init(testing.allocator, .another, &asked, Asked.without);
    defer n.deinit();
    open(&n, 1);
    type_(&n, "\ranna\rsecret1\rsecret1");
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings(bullets, n.field(.password).shown(&b));
    click(&n, &n.show);
    try testing.expectEqualStrings("secret1", n.field(.password).shown(&b));
    try testing.expectEqualStrings("secret1", n.field(.again).shown(&b));
    try testing.expectEqualStrings("Hide password", n.show.label);
    for ([_]*const zui.widgets.TextField{ n.field(.password), n.field(.again) }) |f| try expect(f.secret);
    click(&n, &n.show);
    try testing.expectEqualStrings(bullets, n.field(.again).shown(&b));
}

test "Escape: back to the login screen, or in a first start to a page without passwords" {
    for ([_]bool{ true, false }) |first| {
        var asked: Asked = .{};
        var n: NewAccount = undefined;
        try n.init(testing.allocator, if (first) .first else .another, &asked, if (first) Asked.withText else Asked.without);
        defer n.deinit();
        open(&n, 1);
        type_(&n, "\ranna\rone\rone");
        click(&n, &n.show);
        press(&n, sym.escape, "");
        try nothingLeft(&n);
        try expect(asked.cancels == @intFromBool(!first) and n.busy == !first);
        // And on the way to the command line.
        if (!first) continue;
        n.ui.setFocus(n.field(.password).widget());
        type_(&n, "two\rtwo");
        click(&n, &n.to_text);
        try nothingLeft(&n);
        try expect(asked.texts == 1 and asked.creates == 0);
        // Also while nothing else is taken.
        n.noRandom();
        n.ui.setFocus(n.field(.name).widget());
        type_(&n, "x\r");
        try expect(asked.creates == 0 and n.field(.name).text().len == 4);
        click(&n, &n.to_text);
        try testing.expectEqual(2, asked.texts);
        n.ready();
        try testing.expectEqualStrings("", n.message.text);
    }
}

test "what is wrong is said beside its field, and the first of it has the keyboard" {
    var asked: Asked = .{};
    var n: NewAccount = undefined;
    try n.init(testing.allocator, .another, &asked, Asked.without);
    defer n.deinit();
    open(&n, 1);
    const all = [_]struct { [4][]const u8, [4][]const u8 }{
        .{ .{ "", "", "", "" }, .{ "", "Choose a user name.", "Choose a password.", "" } },
        .{ .{ "a:b", "-x", "a", "b" }, .{ "It cannot have a colon.", "It cannot begin with a hyphen.", "", "The passwords are not the same." } },
        .{ .{ "", "123", "a", "" }, .{ "", "It needs at least one letter.", "", "The passwords are not the same." } },
        .{ .{ "", "anna b", "a", "a" }, .{ "", "Only a-z, A-Z, 0-9, dot, hyphen and _", "", "" } },
        .{ .{ &many(65), &many(33), &many(257), &many(257) }, .{ "This is too long.", "At most 32 characters.", "This is too long.", "" } },
    };
    for (all) |c| {
        for (&n.fields, c[0]) |*f, text| f.setText(text);
        click(&n, &n.create);
        var first: ?usize = null;
        for (&n.problems, c[1], 0..) |*p, want, i| {
            try testing.expectEqualStrings(want, p.text);
            if (want.len > 0 and first == null) first = i;
            // Inside the window, whatever it says.
            try expect(p.node.bounds.x + @as(i32, @intFromFloat(@ceil(n.ui.textWidth(.ui, n.ui.theme.font_size, want)))) <= NewAccount.width - 24);
        }
        try expect(n.fields[first.?].node.focused);
    }
    try testing.expectEqual(0, asked.creates);
    for (&n.fields, [_][]const u8{ &many(64), &many(32), &many(256), &many(256) }) |*f, text| f.setText(text);
    click(&n, &n.create);
    try testing.expectEqual(1, asked.creates);
    for (std.enums.values(page.Problem)) |p| {
        n.failed(p);
        var said: usize = 0;
        for (&n.problems) |*x| said += @intFromBool(std.mem.eql(u8, x.text, p.words()));
        said += @intFromBool(std.mem.eql(u8, n.message.text, p.words()));
        try testing.expectEqual(1, said);
        for (&n.problems) |*x| x.setText("");
    }
}

test "the page takes a user name if and only if the account files do" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    const letters = "abzAZ09_.-$ :/\n\x00\x7f\xc3\xa9";
    var good: usize = 0;
    for (0..50_000) |_| {
        var b: [34]u8 = undefined;
        const s = b[0..r.uintAtMost(usize, if (r.boolean()) 3 else b.len)];
        // Mostly letters that may be there, or hardly any long one would be right.
        for (s) |*c| c.* = letters[r.uintLessThan(usize, if (r.uintLessThan(u32, 40) == 0) letters.len else 10)];
        const fine = page.nameProblem(s) == null;
        try testing.expectEqual(accounts.isName(s), fine);
        good += @intFromBool(fine);
    }
    try expect(good > 5_000 and good < 45_000);
}

test "the login screen's button for an account: not while a password is checked, and the name of a new one" {
    const Made = struct {
        creates: usize = 0,
        submits: usize = 0,
        fn submit(ctx: *anyopaque, _: []const u8, _: []const u8) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).submits += 1;
        }
        fn create(ctx: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).creates += 1;
        }
        fn text(_: *anyopaque) void {}
    };
    for ([_]bool{ false, true }) |with_text| {
        var x: Made = .{};
        var g: login.Greeter = undefined;
        try g.init(testing.allocator, &x, Made.submit);
        defer g.deinit();
        // Whichever comes first.
        if (with_text) g.offerText(Made.text);
        g.offerCreate(Made.create);
        open(&g, 1);
        const at = g.new_account.node.bounds;
        try expect(at.h == 34 and at.y > g.message.node.bounds.y and g.message.node.bounds.h >= 20 and at.y + at.h <= g.options().height - 20);
        if (with_text) try expect(at.y + at.h < g.to_text.node.bounds.y and g.to_text.node.bounds.y + 34 <= g.options().height - 20);
        type_(&g, "anna\rhalf");
        click(&g, &g.new_account);
        try expect(x.creates == 1 and g.password.text().len == 0);
        g.ui.setFocus(g.password.widget());
        type_(&g, "pw\r");
        try expect(x.submits == 1 and g.busy);
        click(&g, &g.new_account);
        try testing.expectEqual(1, x.creates);
        g.refused();
        g.welcome("bea");
        type_(&g, "pw\r");
        try expect(x.submits == 2 and std.mem.eql(u8, g.name.text(), "bea"));
    }
}

test "Caps Lock is said at each password" {
    var asked: Asked = .{};
    var p: Permission = undefined;
    try p.init(testing.allocator, &asked, Asked.permission);
    defer p.deinit();
    open(&p, 1);
    var n: NewAccount = undefined;
    try n.init(testing.allocator, .first, &asked, Asked.withText);
    defer n.deinit();
    open(&n, 1);
    p.setCaps(true);
    n.setCaps(true);
    for ([_]bool{ true, false, true }) |on| {
        const k: zui.event.Key = .{ .sym = 0xffe5, .mods = .{ .caps = on } };
        _ = p.options().on_key.?(p.options().ctx, k);
        _ = n.options().on_key.?(n.options().ctx, k);
        for ([_]*zui.widgets.TextField{ &p.password, n.field(.password), n.field(.again) }) |f| try testing.expectEqualStrings(if (on) "Caps Lock is on" else "", f.note);
        try testing.expectEqualStrings("", n.field(.name).note);
    }
}

test "a new password: the same page without names" {
    var asked: Asked = .{};
    var n: NewAccount = undefined;
    try n.init(testing.allocator, .password, &asked, Asked.without);
    defer n.deinit();
    open(&n, 1);
    type_(&n, "\r\r");
    try testing.expectEqualStrings("Choose a password.", n.problems[2].text);
    type_(&n, "new\rnew\r");
    try testing.expectEqual(1, asked.creates);
    try testing.expectEqualStrings("||new", asked.got);
    try nothingLeft(&n);
    n.failed(.failed);
    try testing.expectEqualStrings("The password could not be changed.", n.message.text);
    try expect(n.field(.password).node.focused);
    // All of it is in the window, and Tab goes round what there is.
    const last = n.buttons.node.bounds;
    try expect(last.h == 34 and last.y + last.h <= n.height() - 24);
    type_(&n, "x\t\t\t\t\t");
    try expect(n.field(.password).node.focused);
    press(&n, sym.escape, "");
    try testing.expectEqual(1, asked.cancels);
}
