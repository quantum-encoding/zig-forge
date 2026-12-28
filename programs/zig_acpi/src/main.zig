//! acpi TABLE...: loads tables from files, the DSDT first, and prints the names. Nothing
//! touches the machine's own hardware.
const std = @import("std");
const acpi = @import("root.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    const out = &file.interface;
    defer out.flush() catch {};
    var i: acpi.Interpreter = try .init(gpa, .{});
    defer i.deinit();
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip();
    var refused = false;
    while (args.next()) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
        defer gpa.free(bytes);
        // A file may hold several, one after another.
        var rest: []const u8 = bytes;
        while (rest.len != 0) {
            i.load(rest) catch |e| {
                try out.print("REFUSED {s} at {x}: {t}\n", .{ path, bytes.len - rest.len, e });
                refused = true;
            };
            if (rest.len < 8) break;
            const len = std.mem.readInt(u32, rest[4..8], .little);
            if (len < 36 or len > rest.len) break;
            rest = rest[len..];
        }
    }
    var w = i.space.walk();
    while (true) {
        const depth = w.depth;
        const n = w.next() orelse break;
        if (depth == 0) continue;
        try out.print("{d} {s} ", .{ depth - 1, n.name });
        try show(out, n.object);
        try out.writeByte('\n');
    }
    for (i.problems[0..@min(i.problem_count, i.problems.len)]) |p| try out.print("LEFT OUT table {d} at {x}: {t}\n", .{ p.table, p.at, p.why });
    try out.print("{d} names, {d} left out, {d} bytes\n", .{ i.space.count, i.problem_count, i.memory.used });
    return if (refused) 1 else 0;
}
fn show(out: *std.Io.Writer, object: acpi.namespace.Object) !void {
    switch (object) {
        .method => |m| try out.print("Method {d}", .{m.arguments}),
        .native => try out.print("Method 1", .{}),
        .region => |r| try out.print("Region {x} {x} {x}", .{ r.space, r.address, r.length }),
        .field => |f| {
            switch (f.in) {
                .region => |r| try out.print("RegionField {s}", .{r.name}),
                .index => |x| try out.print("IndexField {s} {s}", .{ x.index.name, x.data.name }),
                .buffer => try out.print("BufferField", .{}),
                .bank => |b| try out.print("BankField {s} {s}", .{ b.region.name, b.bank.name }),
            }
            try out.print(" {x} {x} {d}", .{ f.at, f.len, f.access.width });
        },
        .processor => |p| try out.print("Processor {x} {x} {x}", .{ p.id, p.length, p.address }),
        .alias => |n| try out.print("Alias {s}", .{n.name}),
        .data => |v| switch (v) {
            .integer => |x| try out.print("Integer {x}", .{x}),
            .string => |s| try out.print("String {x} {x}", .{ s.data.len, s.data }),
            .buffer => |b| try out.print("Buffer {x} {x}", .{ b.data.len, b.data[0..@min(b.data.len, 12)] }),
            .package => |p| try out.print("Package {x}", .{p.items.len}),
            .none, .name => try out.print("Name", .{}),
        },
        else => try out.print("{t}", .{object}),
    }
}
