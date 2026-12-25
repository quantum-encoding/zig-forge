//! Compares HID report decoding with what hid-tools wrote down (tools/hid_vectors.py).

const std = @import("std");
const usb = @import("../root.zig");
const report = usb.hid_report;

pub const Totals = struct { descriptors: usize = 0, reports: usize = 0, uncompared: usize = 0, values: usize = 0, named_keys: usize = 0 };

const Watch = struct {
    last_down: u32 = 0,
    fn call(ctx: *anyopaque, e: usb.input.Event) void {
        const self: *Watch = @ptrCast(@alignCast(ctx));
        switch (e) {
            .key => |k| if (k.down) {
                self.last_down = k.usage;
            },
            .pointer => {},
        }
    }
};

/// Feeds every report through the field decoder, comparing each value, and through
/// `input.Decoder`, where a remark naming a letter must match the key that just went down.
pub fn check(gpa: std.mem.Allocator, text: []const u8, diag: *std.ArrayList(u8)) !Totals {
    var t: Totals = .{};
    var parsed: ?report.Descriptor = null;
    defer if (parsed) |*p| p.deinit(gpa);
    var decoder: usb.input.Decoder = .{};
    var watch: Watch = .{};
    var name: []const u8 = "";
    var mine: std.ArrayList(u8) = .empty;
    defer mine.deinit(gpa);
    errdefer diag.appendSlice(gpa, name) catch {};

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len < 2) continue;
        switch (l[0]) {
            'D' => name = l[2..],
            'R' => {
                const bytes = try gpa.alloc(u8, (l.len - 2) / 2);
                defer gpa.free(bytes);
                if (parsed) |*p| p.deinit(gpa);
                parsed = null;
                parsed = try report.parse(gpa, try std.fmt.hexToBytes(bytes, l[2..]));
                decoder = .{};
                t.descriptors += 1;
            },
            '#' => if (l.len == 3 and l[2] >= 'a' and l[2] <= 'z') {
                if (watch.last_down != 0x70004 + @as(u32, l[2] - 'a')) return error.WrongKey;
                t.named_keys += 1;
            },
            'E', 'e' => {
                var buf: [4096]u8 = undefined;
                const bytes = try std.fmt.hexToBytes(&buf, l[2..]);
                const start = lines.index orelse text.len;
                var end = start;
                while (lines.peek()) |p| {
                    if (p.len == 0 or (p[0] != 'V' and p[0] != 'A')) break;
                    _ = lines.next();
                    end = lines.index orelse text.len;
                    t.values += 1;
                }
                mine.clearRetainingCapacity();
                try write(gpa, &parsed.?, bytes, &mine);
                if (l[0] == 'e') {
                    t.uncompared += 1;
                } else if (!std.mem.eql(u8, text[start..end], mine.items)) {
                    try diag.print(gpa, "{s}\nreport {x}\nhid-tools:\n{s}\nhere:\n{s}\n", .{ l, bytes, text[start..end], mine.items });
                    return error.Mismatch;
                }
                decoder.feed(&parsed.?, bytes, .{ .ctx = &watch, .call = Watch.call });
                if (l[0] == 'E') t.reports += 1;
            },
            else => return error.BadVectorFile,
        }
    }
    return t;
}

fn write(gpa: std.mem.Allocator, d: *const report.Descriptor, bytes: []const u8, out: *std.ArrayList(u8)) !void {
    if (d.numbered and bytes.len == 0) return;
    const id = if (d.numbered) bytes[0] else 0;
    const skip: u32 = if (d.numbered) 8 else 0;
    const bits = if (d.numbered) bytes[1..] else bytes;
    for (d.fields) |f| {
        if (f.kind != .input or f.report_id != id) continue;
        if (!f.flags.variable) {
            if (f.value(bits, f.count - 1) == null) continue;
            try out.print(gpa, "A {d} {d} {d}", .{ f.bit_offset + skip, f.size, f.count });
            for (0..f.count) |i| try out.print(gpa, " {d}", .{f.value(bits, @intCast(i)).?});
            try out.append(gpa, '\n');
            continue;
        }
        var usages = d.walk(f);
        for (0..f.count) |i| {
            const v = f.value(bits, @intCast(i)) orelse break;
            const u = usages.next().?;
            if (d.usage(f, @intCast(i)).? != u) return error.WalkDisagrees;
            if (u & 0xffff == 0 and u >> 16 != 7) continue;
            try out.print(gpa, "V {d} {d} {x} {d}\n", .{ f.bit_offset + skip + i * f.size, f.size, u, v });
        }
    }
}
