//! Bytes for a device, one after the other, that can be taken back.

const std = @import("std");
const device = @import("device.zig");

pub const Error = device.Error || error{TooBig};

pub const Output = struct {
    dev: device.Device,
    /// What goes to the device at `at`, which is a multiple of `chunk`.
    buffer: []u8,
    at: u64,
    len: usize = 0,

    pub const chunk = 4096;

    pub fn init(gpa: std.mem.Allocator, dev: device.Device, at: u64) std.mem.Allocator.Error!Output {
        std.debug.assert(at % chunk == 0);
        return .{ .dev = dev, .buffer = try gpa.alloc(u8, 64 * chunk), .at = at };
    }

    pub fn deinit(o: *Output, gpa: std.mem.Allocator) void {
        gpa.free(o.buffer);
    }

    pub fn pos(o: *const Output) u64 {
        return o.at + o.len;
    }

    pub fn put(o: *Output, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, o.buffer.len - o.len);
            @memcpy(o.buffer[o.len..][0..n], rest[0..n]);
            o.len += n;
            rest = rest[n..];
            if (o.len == o.buffer.len) {
                try o.send(o.len);
                o.at += o.len;
                o.len = 0;
            }
        }
    }

    fn send(o: *Output, len: usize) Error!void {
        o.dev.write(o.at, o.buffer[0..len]) catch |e| return if (e == error.OutOfBounds) error.TooBig else e;
    }

    /// Zeros up to a multiple of `size`, which is no more than `chunk`.
    pub fn pad(o: *Output, size: usize) Error!void {
        const zeros: [chunk]u8 = @splat(0);
        try o.put(zeros[0..@intCast(std.mem.alignForward(u64, o.pos(), size) - o.pos())]);
    }

    /// Go back to `to`; what was written from there on is forgotten.
    pub fn rewind(o: *Output, to: u64) Error!void {
        if (to >= o.at) {
            o.len = @intCast(to - o.at);
            return;
        }
        const at = to - to % chunk;
        try o.dev.read(at, o.buffer[0..chunk]);
        o.at = at;
        o.len = @intCast(to - at);
    }

    /// What was written at `at`.
    pub fn read(o: *Output, at: u64, buf: []u8) Error!void {
        const sent: usize = @intCast(@min(buf.len, o.at -| at));
        try o.dev.read(at, buf[0..sent]);
        if (sent == buf.len) return;
        const from: usize = @intCast(at + sent - o.at);
        @memcpy(buf[sent..], o.buffer[from..][0 .. buf.len - sent]);
    }

    /// All that there is goes to the device, with zeros up to `chunk`, and is durable afterwards.
    pub fn finish(o: *Output) Error!void {
        try o.pad(chunk);
        if (o.len != 0) try o.send(o.len);
        try o.dev.flush();
    }
};

test "output for SquashFS and ISO 9660: read and taken back, wherever it is" {
    const gpa = std.testing.allocator;
    const chunk = Output.chunk;
    const disk = try gpa.alloc(u8, 200 * chunk);
    defer gpa.free(disk);
    var mem: device.Mem = .{ .bytes = disk };
    const want = try gpa.alloc(u8, 200 * chunk);
    defer gpa.free(want);
    const got = try gpa.alloc(u8, 200 * chunk);
    defer gpa.free(got);
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    r.bytes(want);
    var o: Output = try .init(gpa, mem.device(), 0);
    defer o.deinit(gpa);
    var len: usize = 0;
    // Of all that is read, a part is on the device already, and a part is not.
    var both = false;
    for (0..400) |_| {
        const n = @min(r.uintLessThan(usize, 3 * chunk), want.len - len);
        try o.put(want[len..][0..n]);
        len += n;
        const from = r.uintAtMost(usize, len);
        const count = r.uintAtMost(usize, len - from);
        try o.read(from, got[0..count]);
        try std.testing.expectEqualSlices(u8, want[from..][0..count], got[0..count]);
        if (from < o.at and from + count > o.at) both = true;
        if (r.uintLessThan(u32, 20) == 0) {
            len = r.uintAtMost(usize, len);
            try o.rewind(len);
            r.bytes(want[len..]);
        }
    }
    try std.testing.expect(both);
    try o.finish();
    try std.testing.expectEqualSlices(u8, want[0..len], disk[0..len]);
}
