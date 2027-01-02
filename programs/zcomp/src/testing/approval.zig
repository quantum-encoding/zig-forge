//! The question before a command runs as somebody else.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const login = @import("zcomp_login");
const Approval = login.Approval;
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;
const sym = zui.event.sym;

const Command = login.ApprovalCommand;
const plain: Command = .{ .user = "anna", .uid = 1000, .target = "root", .input = false, .folder = "\"/home/anna\"", .program = "\"/bin/zpkg\"", .arguments = &.{ "\"install\"", "\"zedit\"", "\"\"" }, .password_of = "root" };
/// As much as there is room for.
const long: Command = blk: {
    var c = plain;
    c.input = true;
    c.script = "\"/usr/lib/tools/rebuild-everything.sh\"";
    c.program = "\"/bin/sh\"";
    c.folder = "\"/home/anna/caf\u{e9}\"";
    c.arguments = &([1][]const u8{"\"a name with \\u{202e} in it, and so long that it takes more than one row of this window to show the whole of it\""} ++ @as([10][]const u8, @splat("\"--with-a-word\"")));
    break :blk c;
};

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

pub fn scene(comptime what: enum { plain, long }) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var q: Approval = undefined;
            var x: Asked = .{};
            try q.init(a, if (what == .plain) plain else long, &x, Asked.submit, Asked.cancel);
            defer q.deinit();
            q.begin();
            q.ui.paintAll(s);
        }
    }.render;
}

fn press(q: *Approval, s: u32, text: []const u8) void {
    const k: zui.event.Key = .{ .sym = s, .text = text };
    const o = q.options();
    if (!o.on_key.?(o.ctx, k)) q.ui.dispatch(.{ .key = k });
}
fn type_(q: *Approval, text: []const u8) void {
    for (text) |ch| press(q, if (ch == '\r') sym.@"return" else ch, &.{ch});
}
fn click(q: *Approval, b: *const zui.widgets.Button) void {
    const at = b.node.bounds;
    for ([_]bool{ true, false }) |down| q.ui.dispatch(.{ .button = .{ .x = @floatFromInt(at.x + 5), .y = @floatFromInt(at.y + 5), .pressed = down } });
}

test "approval: nothing before it begins, one password at a time, and no by Escape and the button" {
    var s = try zr.Surface.init(testing.allocator, Approval.width, Approval.height);
    defer s.deinit(testing.allocator);
    for ([_]bool{ true, false }) |by_key| {
        var x: Asked = .{};
        var q: Approval = undefined;
        try q.init(testing.allocator, plain, &x, Asked.submit, Asked.cancel);
        defer q.deinit();
        q.ui.paintAll(s);
        type_(&q, "pw\r");
        click(&q, &q.allow);
        press(&q, sym.escape, "");
        click(&q, &q.cancel);
        try expect(x.submits == 0 and x.cancels == 0 and q.password.text().len == 0);
        q.begin();
        try eq("Not your request? Press Escape.", q.message.text);
        type_(&q, "\r");
        try expect(x.submits == 0);
        type_(&q, "pw\r");
        try expect(x.submits == 1 and x.right and std.mem.allEqual(u8, &q.password.edit.buf, 0));
        type_(&q, "pw\r");
        press(&q, sym.escape, "");
        try expect(x.submits == 1 and x.cancels == 0);
        q.refused();
        try eq("Incorrect password.", q.message.text);
        q.wait(4_294_967_295);
        type_(&q, "half");
        if (by_key) press(&q, sym.escape, "") else click(&q, &q.cancel);
        try expect(x.cancels == 1 and std.mem.allEqual(u8, &q.password.edit.buf, 0));
        type_(&q, "pw\r");
        click(&q, &q.allow);
        try expect(x.submits == 1 and x.cancels == 1);
    }
}

test "approval: every letter of it is on the rows, in order, and inside the window" {
    var x: Asked = .{};
    var q: Approval = undefined;
    var full = long;
    // Every letter that can be in it has the width of any other.
    const wide = "\"" ++ @as([74]u8, @splat('W')) ++ "\"";
    full.folder = wide ++ "\u{c0}\u{178}\u{17e}";
    full.arguments = long.arguments[0..10];
    try q.init(testing.allocator, full, &x, Asked.submit, Asked.cancel);
    defer q.deinit();
    try testing.expectEqual(Approval.lines, q.table.rows.len);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    const table = q.table.node.bounds;
    for (q.table.rows, 0..) |r, i| {
        if (r.name.len > 0) try all.print(testing.allocator, "|{s}|", .{r.name});
        try all.appendSlice(testing.allocator, r.text);
        const end = @as(f32, @floatFromInt(table.x + 108)) + q.ui.textWidth(.mono, q.ui.theme.font_size, r.text);
        try expect(end <= @as(f32, @floatFromInt(table.x + table.w - 8)));
        try expect(table.y + 8 + 19 * @as(i32, @intCast(i + 1)) <= table.y + table.h - 8);
        try expect(q.ui.textWidth(.ui, q.ui.theme.font_size, r.name) <= 100);
    }
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try want.print(testing.allocator, "|Script|{s}|Run by|{s}|Folder|{s}", .{ full.script, full.program, full.folder });
    for (full.arguments, 1..) |a, i| try want.print(testing.allocator, "|Argument {d}|{s}", .{ i, a });
    try eq(want.items, all.items);
    try eq("anna (uid 1000)", q.values[0].text);
    try eq("root", q.values[1].text);
    try eq("The asking program can type into it", q.values[2].text);
    try eq("Password of root", q.whose.text);
    const last = q.sign.node.bounds;
    try expect(last.h == 20 and last.y + last.h <= Approval.height - 20 and q.allow.node.bounds.h == 34);
}

test "approval: one row too many, and texts that are not to be shown" {
    var x: Asked = .{};
    var q: Approval = undefined;
    // Program and folder have a row each.
    for ([_]usize{ 13, 14, 5000 }) |n| {
        const all = try testing.allocator.alloc([]const u8, n);
        defer testing.allocator.free(all);
        @memset(all, "\"\"");
        var c = plain;
        c.arguments = all;
        if (n == 13) {
            try q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel);
            q.deinit();
        } else try testing.expectError(error.TooLong, q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel));
    }
    const path: [14 * 76]u8 = @splat('x');
    for ([_]usize{ 13 * 76, 13 * 76 + 1 }) |n| {
        var c = plain;
        c.arguments = &.{path[0..n]};
        if (n == 13 * 76) {
            try q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel);
            q.deinit();
        } else try testing.expectError(error.TooLong, q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel));
    }
    var c = plain;
    for ([_][]const u8{ "a\nb", "\x1b[2J", "\u{131}", "\u{43e}", "e\u{301}", "\x7f", "\u{202e}", "\xff", "\u{a0}" }) |bad| {
        inline for (.{ "user", "target", "folder", "program", "script", "password_of" }) |f| {
            c = plain;
            @field(c, f) = bad;
            try testing.expectError(error.NotText, q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel));
        }
        c = plain;
        c.arguments = &.{ "\"a\"", bad };
        try testing.expectError(error.NotText, q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel));
    }
    c = plain;
    c.user = path[0..33];
    try testing.expectError(error.TooLong, q.init(testing.allocator, c, &x, Asked.submit, Asked.cancel));
}
