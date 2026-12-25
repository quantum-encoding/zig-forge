//! Compiled for freestanding targets by `zig build freestanding`, so that an operating system
//! call in the core fails the build. Never linked into anything.

const std = @import("std");
const mail = @import("zig_mail");

export fn zig_mail_freestanding(ptr: [*]const u8, len: usize, mem: [*]u8, mem_len: usize, entropy: *const mail.Entropy) usize {
    var fba: std.heap.FixedBufferAllocator = .init(mem[0..mem_len]);
    const a = fba.allocator();
    var m = mail.Message.parse(a, ptr[0..len], .{}) catch return 0;
    defer m.deinit();
    const root = m.root();
    const from = mail.address.parseMailboxes(a, (root.field("From") orelse return 0).value) catch return 0;
    const subject = root.textOf(a, "Subject") catch return 0;
    const body = root.textBody(a) catch return 0;
    const name = root.fileName(a) catch return 0;
    var out: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    mail.compose.write(&w, &.{
        .from = from,
        .subject = subject orelse "",
        .date = root.sentAt() orelse return 0,
        .body = .{ .multipart = .{ .parts = &.{
            .{ .text = .{ .text = body } },
            .{ .data = .{ .bytes = body, .disposition = .{ .file_name = name } } },
        } } },
    }, .{ .entropy = entropy.* }) catch return 0;
    return w.buffered().len;
}
