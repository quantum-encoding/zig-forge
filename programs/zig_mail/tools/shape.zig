//! For tools/compare.py: reads messages, each behind its length in four bytes (big endian), and
//! prints one line of JSON for each.

const std = @import("std");
const mail = @import("zig_mail");

pub fn main(init: std.process.Init) !void {
    var in_buf: [65536]u8 = undefined;
    var out_buf: [65536]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    while (true) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const len = in.interface.takeInt(u32, .big) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        const bytes = try a.alloc(u8, len);
        try in.interface.readSliceAll(bytes);
        var j: std.json.Stringify = .{ .writer = &out.interface };
        try one(a, &j, bytes);
        try out.interface.writeByte('\n');
    }
    try out.interface.flush();
}

fn one(a: std.mem.Allocator, j: *std.json.Stringify, bytes: []const u8) !void {
    const m = mail.Message.parse(a, bytes, .{}) catch |e| return j.write(@errorName(e));
    const root = m.root();
    try j.beginObject();
    try j.objectField("subject");
    try j.write(try root.textOf(a, "Subject"));
    try j.objectField("from");
    if (root.field("From")) |f| {
        if (mail.address.parseMailboxes(a, f.value)) |list| {
            try j.beginArray();
            for (list) |x| try j.write([_][]const u8{ x.name, try hex(a, x.local), try hex(a, x.domain) });
            try j.endArray();
        } else |_| try j.write("bad");
    } else try j.write(null);
    try j.objectField("date");
    try j.write(if (root.sentAt()) |d| d.unix else null);
    try j.objectField("bare_cr");
    try j.write(root.defects.bare_cr);
    try j.objectField("parts");
    try j.beginArray();
    for (m.parts) |*p| {
        try j.beginArray();
        try j.write(p.depth);
        try j.write(p.content_type.main);
        try j.beginArray();
        for (p.fields) |f| try j.write(f.name);
        try j.endArray();
        const damaged = p.content_type.damaged;
        try j.write(try p.fileName(a));
        if (p.first_child == null) {
            const d = try p.decoded(a);
            try j.write(try hex(a, d.bytes));
            try j.write(d.damaged or damaged);
        } else {
            try j.write(null);
            try j.write(damaged);
        }
        try j.endArray();
    }
    try j.endArray();
    try j.endObject();
}

fn hex(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{x}", .{s});
}
