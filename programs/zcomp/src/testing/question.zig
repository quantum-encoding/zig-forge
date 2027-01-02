//! The question before a setting of the machine is changed.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const login = @import("zcomp_login");
const Question = login.Question;
const Facts = login.question.Facts;
const testing = std.testing;
const expect = testing.expect;
const sym = zui.event.sym;

const zone: Facts = .{ .kind = .time_zone, .from = "UTC", .to = "Berlin, Madrid, Paris, Rome", .program = "/bin/zsettings", .process = 412, .user = "anna", .password_of = "root" };

pub fn removal(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
    var q: Question = undefined;
    var x: Asked = .{};
    try q.init(a, .{ .kind = .remove_account, .from = "bea", .to = "", .program = "/bin/zsettings", .process = 412, .user = "anna", .password_of = "root" }, &x, Asked.submit, Asked.cancel);
    defer q.deinit();
    q.ui.resize(Question.width, Question.height);
    q.begin();
    q.ui.paintAll(s);
}

test "question: of an account it says which, and what becomes of the home folder" {
    var x: Asked = .{};
    for ([_]login.question.Kind{ .remove_account, .add_account, .password }, [_]usize{ 7, 5, 5 }, [_][]const u8{ "Remove account", "Continue", "Continue" }) |kind, lines, word| {
        var q: Question = undefined;
        var f = zone;
        f.kind = kind;
        f.from = if (kind == .remove_account) "bea" else "";
        f.to = "";
        try q.init(testing.allocator, f, &x, Asked.submit, Asked.cancel);
        defer q.deinit();
        q.ui.resize(Question.width, Question.height);
        // Without the second line of the program's file.
        try testing.expectEqual(lines - 1 + 5, q.root.kids.len);
        try testing.expectEqualStrings(word, q.allow.label);
        if (kind == .remove_account) {
            try testing.expectEqualStrings("bea", q.values[0].text);
            try testing.expectEqualStrings("Deleted, with all files in it", q.values[1].text);
        }
        const last = q.sign.node.bounds;
        try expect(last.h >= 16 and last.y + last.h <= Question.height and q.password.node.bounds.h == 34 and q.allow.node.bounds.h == 34);
    }
}

pub fn scene(comptime scale: u16, comptime wrong: bool) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var q: Question = undefined;
            var x: Asked = .{};
            var f = zone;
            // With a file in two lines, the other setting and a user's own password.
            if (wrong) f = .{ .kind = .keyboard, .from = "English (US)", .to = "Spanish", .program = "/home/anna/projects/desktop-tools/build/release/bin/change-keyboard", .process = 4_194_303, .user = "anna", .password_of = "anna" };
            try q.init(a, f, &x, Asked.submit, Asked.cancel);
            defer q.deinit();
            q.ui.scale = scale;
            q.ui.theme.scale = scale;
            q.ui.resize(Question.width, Question.height);
            q.begin();
            if (wrong) q.refused();
            q.ui.paintAll(s);
        }
    }.render;
}

const Asked = struct {
    submits: usize = 0,
    cancels: usize = 0,
    right: bool = false,

    fn of(ctx: *anyopaque) *Asked {
        return @ptrCast(@alignCast(ctx));
    }
    fn submit(ctx: *anyopaque, password: []const u8) void {
        of(ctx).submits += 1;
        of(ctx).right = std.mem.eql(u8, password, "pw"); // zig-lens-ignore: EQL-FOR-SECRETS a test's own
    }
    fn cancel(ctx: *anyopaque) void {
        of(ctx).cancels += 1;
    }
};

fn press(q: *Question, s: u32, text: []const u8) void {
    const k: zui.event.Key = .{ .sym = s, .text = text };
    const o = q.options();
    if (!o.on_key.?(o.ctx, k)) q.ui.dispatch(.{ .key = k });
}
fn type_(q: *Question, text: []const u8) void {
    for (text) |ch| press(q, if (ch == '\r') sym.@"return" else if (ch == '\t') sym.tab else ch, &.{ch});
}
fn click(q: *Question, b: *const zui.widgets.Button) void {
    const at = b.node.bounds;
    for ([_]bool{ true, false }) |down| q.ui.dispatch(.{ .button = .{ .x = @floatFromInt(at.x + 5), .y = @floatFromInt(at.y + 5), .pressed = down } });
}

test "question: it takes nothing before it begins, one password at a time, and a no at any other moment" {
    var asked: Asked = .{};
    var q: Question = undefined;
    try q.init(testing.allocator, zone, &asked, Asked.submit, Asked.cancel);
    defer q.deinit();
    q.ui.resize(Question.width, Question.height);
    // The end of a sentence for another window.
    type_(&q, "word\r");
    press(&q, sym.escape, "");
    click(&q, &q.allow);
    click(&q, &q.cancel);
    try expect(asked.submits == 0 and asked.cancels == 0 and q.password.text().len == 0);
    q.begin();
    try testing.expectEqualStrings("Not your request? Press Escape.", q.message.text);
    // Nothing typed is no password.
    type_(&q, "\r");
    try expect(asked.submits == 0);
    type_(&q, "pw\r");
    try expect(asked.submits == 1 and asked.right and q.password.text().len == 0);
    type_(&q, "pw\r");
    press(&q, sym.escape, "");
    click(&q, &q.cancel);
    try expect(asked.submits == 1 and asked.cancels == 0);
    q.refused();
    try testing.expectEqualStrings("Incorrect password.", q.message.text);
    type_(&q, "no");
    click(&q, &q.allow);
    try expect(asked.submits == 2 and !asked.right);
    q.wait(4_294_967_295);
    try testing.expectEqualStrings("Too many attempts. Retry in 4294967295 s.", q.message.text);
    type_(&q, "half");
    press(&q, sym.escape, "");
    try expect(asked.cancels == 1 and q.password.text().len == 0);
    // It has said no: that is all.
    type_(&q, "pw\r");
    press(&q, sym.escape, "");
    click(&q, &q.cancel);
    try expect(asked.submits == 2 and asked.cancels == 1);
}

test "question: what is typed and what comes of it are drawn, not only known" {
    var asked: Asked = .{};
    var q: Question = undefined;
    try q.init(testing.allocator, zone, &asked, Asked.submit, Asked.cancel);
    defer q.deinit();
    q.ui.resize(Question.width, Question.height);
    var s: [3]zr.Surface = undefined;
    for (&s, 0..) |*x, i| {
        errdefer for (s[0..i]) |*y| y.deinit(testing.allocator);
        x.* = try zr.Surface.init(testing.allocator, Question.width, Question.height);
    }
    defer for (&s) |*x| x.deinit(testing.allocator);
    const window, const full, const before = .{ s[0], s[1], s[2] };
    _ = q.ui.paint(window);
    q.begin();
    for (0..5) |step| {
        _ = q.ui.paint(window);
        q.ui.paintAll(before);
        switch (step) {
            0 => type_(&q, "pw"),
            1 => type_(&q, "\r"),
            2 => q.refused(),
            3 => q.wait(30),
            else => type_(&q, "\t"),
        }
        _ = q.ui.paint(window);
        q.ui.paintAll(full);
        errdefer std.debug.print("step {d}\n", .{step});
        // Only what changed was painted into the window, and something did.
        try expect(window.eql(full) and !window.eql(before));
    }
}

test "question: by the button for no" {
    var asked: Asked = .{};
    var q: Question = undefined;
    try q.init(testing.allocator, zone, &asked, Asked.submit, Asked.cancel);
    defer q.deinit();
    q.ui.resize(Question.width, Question.height);
    q.begin();
    type_(&q, "pw");
    click(&q, &q.cancel);
    try expect(asked.submits == 0 and asked.cancels == 1 and q.password.text().len == 0);
}

test "question: all of what is asked is on it, or there is none" {
    var asked: Asked = .{};
    var q: Question = undefined;
    // Every length of a file's name: whole, on two lines that end inside the window.
    var name: [200]u8 = @splat('W');
    name[0] = '/';
    var longest: usize = 0;
    for (1..name.len + 1) |n| {
        var f = zone;
        f.program = name[0..n];
        q.init(testing.allocator, f, &asked, Asked.submit, Asked.cancel) catch |e| {
            try testing.expectEqual(error.TooLong, e);
            continue;
        };
        defer q.deinit();
        try expect(longest == n - 1);
        longest = n;
        q.ui.resize(Question.width, Question.height);
        try testing.expectEqual(n, q.values[3].text.len + q.values[4].text.len);
        try testing.expectEqualStrings(name[0..q.values[3].text.len], q.values[3].text);
        for (q.values) |v| try expect(v.node.bounds.x + @as(i32, @intFromFloat(@ceil(q.ui.textWidth(.ui, q.ui.theme.font_size, v.text)))) <= Question.width - 24);
        // A line for whose password it is, as for all else.
        try testing.expectEqualStrings("root", q.values[6].text);
        try expect(q.values[6].node.bounds.h == 22 and q.values[6].node.bounds.y < q.password.node.bounds.y);
        const last = q.sign.node.bounds;
        try expect(last.h >= 16 and last.y + last.h <= Question.height);
    }
    try expect(longest >= 40 and longest < 200);
    for ([_][]const u8{ "/bin/a\nb", "/bin/\x1b[2J", "/bin/zs\u{435}ttings", "/bin/\x7f", "/bin/\u{202e}x", "\x00" }) |bad| {
        inline for (.{ "program", "from", "to", "user", "password_of" }) |field| {
            var f = zone;
            @field(f, field) = bad;
            try testing.expectError(error.NotText, q.init(testing.allocator, f, &asked, Asked.submit, Asked.cancel));
        }
    }
    const long: [70]u8 = @splat('W');
    inline for (.{ "from", "to", "user", "password_of" }) |field| {
        var f = zone;
        @field(f, field) = &long;
        try testing.expectError(error.TooLong, q.init(testing.allocator, f, &asked, Asked.submit, Asked.cancel));
    }
}
