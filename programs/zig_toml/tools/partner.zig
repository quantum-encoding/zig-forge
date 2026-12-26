//! The parser for `partner.py`: documents on stdin, each with its length as a u32 before it; on
//! stdout, framed the same way, the tree, or "E" and the error's name.
const std = @import("std");
const toml = @import("zig_toml");
var dbg: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
const gpa = dbg.allocator();
var out: std.ArrayList(u8) = .empty;
var bytes: usize = 0;
fn num(n: usize) !void {
    try out.print(gpa, "{d}:", .{n});
}
fn str(s: []const u8) !void {
    try num(s.len);
    try out.appendSlice(gpa, s);
}
fn value(v: toml.Value) error{OutOfMemory}!void {
    switch (v) {
        .string => |s| {
            try out.append(gpa, 's');
            try str(s);
        },
        .datetime => |s| {
            try out.append(gpa, 'd');
            try str(s);
        },
        .integer => |i| try out.print(gpa, "i{d};", .{i}),
        .float => |f| try out.print(gpa, "f{d};", .{@as(u64, @bitCast(f))}),
        .boolean => |b| try out.append(gpa, if (b) 'T' else 'F'),
        .array => |a| {
            try out.append(gpa, 'a');
            try num(a.items.items.len);
            for (a.items.items) |x| try value(x);
        },
        .table => |t| try table(t),
    }
}
fn table(t: *toml.Table) error{OutOfMemory}!void {
    try out.append(gpa, 't');
    try num(t.count());
    var it = t.iterator();
    while (it.next()) |e| {
        try str(e.key_ptr.*);
        try value(e.value_ptr.*);
    }
}
fn full(fd: c_int, b: []u8) bool {
    var n: usize = 0;
    while (n < b.len) {
        const r = std.c.read(fd, b[n..].ptr, b.len - n);
        if (r <= 0) return false;
        n += @intCast(r);
    }
    return true;
}
pub fn main() !void {
    var buf: std.ArrayList(u8) = .empty;
    while (true) {
        var h: [4]u8 = undefined;
        if (!full(0, &h)) break;
        try buf.resize(gpa, std.mem.readInt(u32, &h, .little));
        if (!full(0, buf.items)) break;
        out.clearRetainingCapacity();
        try out.appendNTimes(gpa, 0, 4);
        if (toml.parseToml(gpa, buf.items)) |r| {
            var t = r;
            try table(&t);
            t.deinit(gpa);
        } else |e| try out.print(gpa, "E{t}", .{e});
        std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len - 4), .little);
        var n: usize = 0;
        while (n < out.items.len) {
            const r = std.c.write(1, out.items[n..].ptr, out.items.len - n);
            if (r <= 0) return;
            n += @intCast(r);
        }
    }
    buf.deinit(gpa);
    out.deinit(gpa);
    if (dbg.deinit() == .leak) {
        std.debug.print("LEAK\n", .{});
        std.process.exit(3);
    }
}
