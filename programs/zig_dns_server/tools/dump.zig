//! Each zone file named on stdin, one a line: its records as `name-hex type ttl data-hex`, or
//! the error, then a line with a dot. For comparing with other readers of zone files.
const std = @import("std");
const dns = @import("dns");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var in_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buf);
    var out_buf: [1 << 16]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    const w = &out.interface;
    while (try in.interface.takeDelimiter('\n')) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(1 << 24));
        defer gpa.free(text);
        var parser: dns.ZoneParser = .init(gpa, .{});
        if (parser.parse(text)) |parsed| {
            var zone = parsed;
            defer zone.deinit();
            for (zone.records.items) |*r| try w.print("{x} {d} {d} {x}\n", .{ r.name.wireFormat(), @intFromEnum(r.rtype), r.ttl, r.data() });
        } else |err| try w.print("error {d} {t}\n", .{ parser.line, err });
        try w.writeAll(".\n");
        try w.flush();
    }
}
