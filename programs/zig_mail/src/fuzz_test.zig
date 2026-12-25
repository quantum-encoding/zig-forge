//! Damaged and random input. Every input lies directly before an unreadable page, so that one
//! byte read too far ends the run.

const std = @import("std");
const t = std.testing;
const mail = @import("zig_mail");

fn cases(comptime n: usize) usize {
    return n * @import("settings").fuzz_share / 100;
}

const Guarded = struct {
    map: []align(std.heap.page_size_min) u8,
    page: usize,

    fn init(size: usize) !Guarded {
        const page = std.heap.pageSize();
        const len = std.mem.alignForward(usize, size, page) + page;
        const map = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (std.c.mprotect(@ptrCast(@alignCast(map.ptr + len - page)), page, .{}) != 0) return error.Unexpected;
        return .{ .map = map, .page = page };
    }

    /// The last `len` bytes before the unreadable page.
    fn end(g: Guarded, len: usize) []u8 {
        const all = g.map[0 .. g.map.len - g.page];
        return all[all.len - len ..];
    }

    fn put(g: Guarded, s: []const u8) []const u8 {
        const to = g.end(s.len);
        @memcpy(to, s);
        return to;
    }

    fn deinit(g: Guarded) void {
        std.posix.munmap(g.map);
    }
};

fn testEntropy(_: ?*anyopaque, out: []u8) void {
    for (out, 0..) |*b, i| b.* = @truncate(i);
}

fn noLineEnds(s: []const u8) !void {
    try t.expect(!mail.text.hasControl(s));
    try t.expect(std.unicode.utf8ValidateSlice(s));
}

/// Everything there is to call on a message, and what must hold for any input.
fn exercise(a: std.mem.Allocator, bytes: []const u8) !void {
    const m = mail.Message.parse(a, bytes, .{}) catch return;
    for (m.parts, 0..) |*p, i| {
        for (p.fields) |f| {
            try t.expect(@intFromPtr(f.raw.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(f.raw.ptr) + f.raw.len <= @intFromPtr(bytes.ptr) + bytes.len);
            const line = try mail.header.unfold(a, f.value);
            try t.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
            try noLineEnds(try mail.encoded_word.decode(a, line));
            if (mail.address.parseList(a, f.value)) |list| {
                for (list) |x| switch (x) {
                    .mailbox => |b| try noLineEnds(b.name),
                    .group => |g| try noLineEnds(g.name),
                };
            } else |_| {}
            _ = try mail.address.parseMessageIds(a, f.value);
            _ = mail.date.parse(f.value) catch null;
            if (try mail.param.parse(a, f.value, .media_type)) |v| for (v.params) |x| try noLineEnds(x.value);
            _ = try mail.param.parse(a, f.value, .token);
        }
        if (p.parent) |up| try t.expect(up < i);
        _ = try p.decoded(a);
        _ = p.textBody(a) catch |e| if (e == error.OutOfMemory) return e;
        if (try p.fileName(a)) |n| {
            try noLineEnds(n);
            if (try mail.safeFileName(a, n)) |s| {
                try t.expect(s.len != 0 and s.len <= 201 and s[0] != '.');
                try t.expect(std.mem.indexOfAny(u8, s, "/\\:\x00") == null);
            }
        }
    }
    // What was read can be written, and reads the same.
    const root = m.root();
    const from = mail.address.parseMailboxes(a, (root.field("From") orelse return).value) catch return;
    const subject = (try root.textOf(a, "Subject")) orelse "";
    if (from.len != 1) return;
    var out: std.Io.Writer.Allocating = .init(a);
    mail.compose.write(&out.writer, &.{ .from = from, .subject = subject, .date = .{ .unix = 0 }, .body = .{ .text = .{ .text = "" } } }, .{ .entropy = .{ .fillFn = testEntropy }, .utf8 = true }) catch |e| switch (e) {
        error.BadAddress, error.BadHeader => return, // longer than may be sent
        else => return e,
    };
    const again = try mail.Message.parse(a, out.written(), .{});
    const back = try mail.address.parseMailboxes(a, again.root().field("From").?.value);
    try t.expectEqual(1, back.len);
    try t.expectEqualStrings(from[0].local, back[0].local);
    try t.expectEqualStrings(from[0].domain, back[0].domain);
    try t.expectEqualStrings(from[0].name, back[0].name);
    if (subject.len != 0) try t.expectEqualStrings(subject, (try again.root().textOf(a, "Subject")).?);
    try t.expectEqual(@as(usize, if (subject.len == 0) 4 else 5), again.root().fields.len);
}

const seeds = @embedFile("rfc_messages.txt");
/// Pieces that get past the first checks, for random text made of them.
const pieces = [_][]const u8{
    "From",           "To",                          "Subject",        ": ",         ":",          "\r\n",  "\n",         "\r",           " ",                                     "\t",                                              "\r\n ",                                      "\r\n\r\n",            "(",           ")",   "\\",     "\"", "<",          ">",          "@",  ",",   ";",   "=",    ".",      "[",                              "]", "--", "--b", "--b--", "\n--b\n", "\n--b--\n",
    "Content-Type: ", "multipart/mixed; boundary=b", "message/rfc822", "text/plain", "; charset=", "utf-8", "iso-8859-1", "windows-1252", "Content-Transfer-Encoding: base64\r\n", "Content-Transfer-Encoding: quoted-printable\r\n", "Content-Disposition: attachment; filename=", "filename*0*=utf-8''", "filename*1=", "x*=", "%C3%A9", "%",  "=?utf-8?q?", "=?utf-8?b?", "?=", "=C3", "=A9", "w6k=", "Date: ", "Mon, 1 Jan 2000 00:00:00 +0000", "1", "99", "a",   "b",     "example", "\x00",
    "\xc3\xa9",       "\xff",
};

test "RFC examples, damaged" {
    const g = try Guarded.init(4096);
    defer g.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(t.allocator);
    var it = std.mem.splitSequence(u8, seeds, "%%%% ");
    while (it.next()) |x| if (x.len != 0) try list.append(t.allocator, x[std.mem.indexOfScalar(u8, x, '\n').? + 1 ..]);
    for (0..cases(60_000)) |_| {
        _ = arena.reset(.retain_capacity);
        var s: std.ArrayList(u8) = .empty;
        const a = arena.allocator();
        try s.appendSlice(a, list.items[r.uintLessThan(usize, list.items.len)]);
        for (0..r.uintLessThan(usize, 6)) |_| {
            const at = r.uintAtMost(usize, s.items.len);
            const cut = @min(r.uintLessThan(usize, 8), s.items.len - at);
            switch (r.uintLessThan(u8, 4)) {
                0 => if (at < s.items.len) {
                    s.items[at] = r.int(u8);
                },
                1 => s.replaceRangeAssumeCapacity(at, cut, ""),
                2 => try s.insertSlice(a, at, pieces[r.uintLessThan(usize, pieces.len)]),
                else => s.items.len = @max(at, s.items.len / 2),
            }
        }
        if (s.items.len <= 4096) try exercise(a, g.put(s.items));
    }
}

test "random text of mail's own pieces" {
    const g = try Guarded.init(4096);
    defer g.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    for (0..cases(150_000)) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var s: std.ArrayList(u8) = .empty;
        if (r.boolean()) try s.appendSlice(a, "From: ");
        for (0..r.uintLessThan(usize, 40)) |_| try s.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
        if (s.items.len <= 4096) try exercise(a, g.put(s.items));
    }
}

test "running out of memory" {
    const start = std.mem.indexOf(u8, seeds, "%%%% rfc2049\n").? + 13;
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn f(a: std.mem.Allocator, bytes: []const u8) !void {
            var m = try mail.Message.parse(a, bytes, .{});
            m.deinit();
        }
    }.f, .{seeds[start..]});
}

test "fuzz" {
    try t.fuzz({}, struct {
        fn one(_: void, s: *t.Smith) !void {
            var buf: [2048]u8 = undefined;
            const n = s.slice(&buf);
            var arena: std.heap.ArenaAllocator = .init(t.allocator);
            defer arena.deinit();
            try exercise(arena.allocator(), buf[0..n]);
        }
    }.one, .{});
}
