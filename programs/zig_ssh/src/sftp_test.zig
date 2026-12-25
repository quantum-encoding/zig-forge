//! SFTP's messages, against what OpenSSH's sftp and sftp-server said to each other.

const std = @import("std");
const ssh = @import("zig_ssh");
const sftp = ssh.sftp;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

const from_client = @embedFile("recordings/sftp.client");
const from_server = @embedFile("recordings/sftp.server");

const ten_times = "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789";

/// The next message of a recording, its length included.
fn cut(rest: *[]const u8) ?[]const u8 {
    if (rest.len == 0) return null;
    const len = 4 + std.mem.readInt(u32, rest.*[0..4], .big);
    defer rest.* = rest.*[len..];
    return rest.*[0..len];
}

test "OpenSSH's requests" {
    var rest: []const u8 = from_client;
    const hello = cut(&rest).?;
    try expectEqualSlices(u8, &sftp.client_hello, hello);
    try sftp.readInit(hello[4..]);
    var seen: std.EnumSet(std.meta.Tag(sftp.Request)) = .empty;
    while (cut(&rest)) |message| {
        const r = try sftp.readRequest(message[4..]);
        seen.insert(r.request);
        if (r.request == .unknown) continue;
        var buf: [4096]u8 = undefined;
        try expectEqualSlices(u8, message, try sftp.writeRequest(&buf, r.id, r.request));
        switch (r.request) {
            .write => |w| try expectEqualStrings(ten_times, w.data),
            .symlink => |s| {
                try expectEqualStrings("target", s.target);
                try expect(std.mem.endsWith(u8, s.link, "/link"));
            },
            .posix_rename => |p| {
                try expect(std.mem.endsWith(u8, p.from, "/copy"));
                try expect(std.mem.endsWith(u8, p.to, "/moved"));
            },
            .hardlink => |p| try expect(std.mem.endsWith(u8, p.to, "/hard")),
            .setstat => |x| try expectEqual(0o600, x.attrs.permissions.?),
            .open => |o| if (o.flags.write) try expectEqual(@as(sftp.OpenFlags, .{ .write = true, .creat = true, .trunc = true }), o.flags) else try expectEqual(@as(sftp.OpenFlags, .{ .read = true }), o.flags),
            else => {},
        }
    }
    inline for (.{ .open, .close, .read, .write, .stat, .lstat, .fsetstat, .setstat, .opendir, .readdir, .realpath, .mkdir, .rmdir, .remove, .symlink, .posix_rename, .hardlink, .fsync, .limits, .lsetstat }) |kind| {
        if (!seen.contains(kind)) {
            std.debug.print("not in the recording: {t}\n", .{@as(std.meta.Tag(sftp.Request), kind)});
            return error.NotRecorded;
        }
    }
}

test "OpenSSH's replies" {
    var rest: []const u8 = from_server;
    const e = try sftp.readVersion(cut(&rest).?[4..]);
    try expectEqual(@as(sftp.Extensions, .{ .posix_rename = true, .hardlink = true, .fsync = true, .lsetstat = true, .limits = true }), e);
    var seen: std.EnumSet(std.meta.Tag(sftp.Reply)) = .empty;
    var listed: usize = 0;
    while (cut(&rest)) |message| {
        const a = try sftp.readReply(message[4..]);
        seen.insert(a.reply);
        var buf: [8192]u8 = undefined;
        const W = sftp.ReplyWriter;
        try expectEqualSlices(u8, message, switch (a.reply) {
            .status => |s| try W.status(&buf, a.id, s.code, s.text),
            .handle => |h| try W.handle(&buf, a.id, h),
            .attrs => |x| try W.attributes(&buf, a.id, x),
            .data => |d| data: {
                try expectEqualStrings(ten_times, d);
                @memcpy(W.dataSpace(&buf, d.len), d);
                break :data try W.data(&buf, a.id, d.len);
            },
            .names => |n| names: {
                var w = try W.nameList(&buf, a.id);
                var names = n;
                while (names.next()) |name| {
                    if (std.mem.eql(u8, name.name, "file")) {
                        listed += 1;
                        try expectEqual(100, name.attrs.size.?);
                        try expectEqual(.file, name.attrs.kind());
                    }
                    if (std.mem.eql(u8, name.name, "sub")) try expectEqual(.directory, name.attrs.kind());
                    try w.add(name);
                }
                break :names w.end();
            },
            .extended => limits: {
                const l = a.reply.limits() orelse break :limits message;
                try expectEqual(256 << 10, l.packet);
                break :limits try W.limits(&buf, a.id, l);
            },
        });
    }
    try expectEqual(6, seen.count());
    try expect(listed != 0);
}

test "cut messages, and messages with more" {
    for ([_][]const u8{ from_client, from_server }, 0..) |all, side| {
        var rest = all;
        _ = cut(&rest);
        while (cut(&rest)) |whole| {
            const message = whole[4..];
            var buf: [4096]u8 = undefined;
            if (message.len >= buf.len) continue;
            @memcpy(buf[0..message.len], message);
            buf[message.len] = 0;
            if (side == 0) {
                if ((try sftp.readRequest(message)).request == .unknown) continue;
                for (0..message.len) |n| try expectError(error.Malformed, sftp.readRequest(message[0..n]));
                try expectError(error.Malformed, sftp.readRequest(buf[0 .. message.len + 1]));
            } else {
                const reply = (try sftp.readReply(message)).reply;
                if (reply == .extended) continue;
                for (0..message.len) |n| {
                    // A status without its text is one of older servers.
                    if (reply == .status and n == 9) continue;
                    try expectError(error.Malformed, sftp.readReply(message[0..n]));
                }
                try expectError(error.Malformed, sftp.readReply(buf[0 .. message.len + 1]));
            }
        }
    }
}

test "a stream in pieces" {
    for ([_]usize{ 1, 3, 7, 64, 1 << 20 }) |step| {
        var frames: sftp.Frames = .{};
        defer frames.deinit(gpa);
        var expected: []const u8 = from_server;
        var rest: []const u8 = from_server;
        while (rest.len != 0) {
            var piece = rest[0..@min(step, rest.len)];
            rest = rest[piece.len..];
            while (try frames.next(gpa, &piece)) |message| try expectEqualSlices(u8, cut(&expected).?[4..], message);
            try expectEqual(0, piece.len);
        }
        try expectEqual(0, expected.len);
    }
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 0, 4, 0, 1 }, @splat(0xff) }) |head| {
        var frames: sftp.Frames = .{};
        defer frames.deinit(gpa);
        var bytes: []const u8 = &head;
        try expectError(error.Malformed, frames.next(gpa, &bytes));
    }
}

test "answers find their requests" {
    var c: sftp.Client = .{};
    defer c.deinit(gpa);
    var buf: [512]u8 = undefined;
    var bytes: []const u8 = try sftp.writeVersion(&buf);
    try expectEqual(.ready, (try c.next(gpa, &bytes)).?);
    try expect(c.extensions.?.limits);
    const first = (try c.request(&buf, .{ .stat = "a" })).id;
    const second = (try c.request(&buf, .{ .stat = "b" })).id;
    bytes = try sftp.ReplyWriter.status(&buf, second, .ok, "");
    try expectEqual(second, (try c.next(gpa, &bytes)).?.answer.id);
    // Once only.
    bytes = try sftp.ReplyWriter.status(&buf, second, .ok, "");
    try expectError(error.UnexpectedReply, c.next(gpa, &bytes));
    bytes = try sftp.ReplyWriter.status(&buf, first, .ok, "");
    try expectEqual(first, (try c.next(gpa, &bytes)).?.answer.id);
    for (0..sftp.Client.max_waiting) |_| _ = try c.request(&buf, .limits);
    try expectError(error.TooManyRequests, c.request(&buf, .limits));

    for ([_]u32{ 2, 4 }) |version| {
        var other: sftp.Client = .{};
        defer other.deinit(gpa);
        var hello = [_]u8{ 0, 0, 0, 5, 2, 0, 0, 0, 0 };
        std.mem.writeInt(u32, hello[5..9], version, .big);
        bytes = &hello;
        try expectError(error.UnsupportedVersion, other.next(gpa, &bytes));
    }
}

test "attributes" {
    // id 1, then the flags: section 5 of the draft has bits 0 to 3 and 31.
    const head = "\x69\x00\x00\x00\x01";
    try expectEqual(@as(sftp.Attrs, .{}), (try sftp.readReply(head ++ "\x00\x00\x00\x00")).reply.attrs);
    try expectEqual(@as(sftp.Attrs, .{ .permissions = 0o644 }), (try sftp.readReply(head ++ "\x80\x00\x00\x04\x00\x00\x01\xa4\x00\x00\x00\x01\x00\x00\x00\x01a\x00\x00\x00\x01b")).reply.attrs);
    // What an unknown bit brings with it cannot be skipped.
    for ([_]*const [4]u8{ "\x00\x00\x00\x10", "\x40\x00\x00\x00" }) |flags| {
        var message = (head ++ "\x00\x00\x00\x00").*;
        @memcpy(message[5..9], flags);
        try expectError(error.Malformed, sftp.readReply(&message));
    }
    // More pairs than there is message.
    try expectError(error.Malformed, sftp.readReply(head ++ "\x80\x00\x00\x00\xff\xff\xff\xff"));
}

test "names" {
    for ([_][]const u8{ "a", "...", "a b", ".a", "-r", "a\\b", "\xff" }) |name| try expect(sftp.isPlainName(name));
    for ([_][]const u8{ "", ".", "..", "/", "a/b", "../a", "/a", "a/", "a\x00b" }) |name| try expect(!sftp.isPlainName(name));
    // A handle longer than the draft allows.
    var buf: [400]u8 = undefined;
    const long = try sftp.ReplyWriter.handle(&buf, 1, &@as([257]u8, @splat('h')));
    try expectError(error.Malformed, sftp.readReply(long[4..]));
}

test "lines of ls" {
    // The modes as `ls -l` of GNU coreutils 9.1 shows them.
    for ([_]struct { u32, []const u8 }{
        .{ 0o100644, "-rw-r--r--" }, .{ 0o040755, "drwxr-xr-x" }, .{ 0o120777, "lrwxrwxrwx" }, .{ 0o104755, "-rwsr-xr-x" },
        .{ 0o104644, "-rwSr--r--" }, .{ 0o102755, "-rwxr-sr-x" }, .{ 0o041777, "drwxrwxrwt" }, .{ 0o041776, "drwxrwxrwT" },
        .{ 0o020600, "crw-------" }, .{ 0o010000, "p---------" },
    }) |c| try expectEqualStrings(c[1], &ssh.listing.mode(c[0]));
}

fn arbitrary(seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var rest: []const u8 = if (seed & 1 == 0) from_client else from_server;
    var buf: [8192]u8 = undefined;
    while (cut(&rest)) |whole| {
        const message = whole[4..];
        if (message.len > buf.len) continue;
        @memcpy(buf[0..message.len], message);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| buf[random.uintLessThan(usize, message.len)] = random.int(u8);
        const n = random.intRangeAtMost(usize, 1, message.len);
        const bytes = buf[0..if (random.boolean()) message.len else n];
        if (sftp.readRequest(bytes)) |r| {
            var again: [8300]u8 = undefined;
            // What was read can be written, and is the same when it is read again.
            if (r.request != .unknown) {
                const written = try sftp.writeRequest(&again, r.id, r.request);
                try std.testing.expectEqualDeep(r, try sftp.readRequest(written[4..]));
            }
        } else |_| {}
        if (sftp.readReply(bytes)) |a| {
            if (a.reply == .names) {
                var names = a.reply.names;
                var count: u32 = 0;
                while (names.next()) |_| count += 1;
                try expectEqual(a.reply.names.left, count);
            }
        } else |_| {}
        _ = sftp.readVersion(bytes) catch {};
        _ = sftp.readInit(bytes) catch {};
    }
}

test "arbitrary messages" {
    for (0..20_000) |seed| try arbitrary(seed);
}
