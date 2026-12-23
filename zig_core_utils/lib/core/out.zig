//! Buffered output that keeps going and remembers the first failure.
//!
//! Every write goes to the descriptor's own offset, so output appended to a shared
//! file (`{ a; b; } > log`) lands where it should. Nothing here returns an error:
//! callers write freely and `core.finish` turns a remembered failure into GNU's
//! "write error" message and exit status. Long-running producers check `failed`.

const std = @import("std");
const sys = @import("sys.zig");

pub const Out = struct {
    fd: sys.fd_t,
    err: ?sys.Error = null,
    /// Send each completed line at once; for terminals and diagnostics.
    line_buffered: bool = false,
    /// Bytes handed to the system so far.
    sent: u64 = 0,
    w: std.Io.Writer,

    pub fn init(fd: sys.fd_t, buf: []u8) Out {
        return .{ .fd = fd, .w = .{ .vtable = &vtable, .buffer = buf } };
    }

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn drain(w: *std.Io.Writer, data: []const []const u8, repeat: usize) std.Io.Writer.Error!usize {
        const o: *Out = @alignCast(@fieldParentPtr("w", w));
        o.emit(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            o.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..repeat) |_| o.emit(last);
        return n + last.len * repeat;
    }

    fn emit(o: *Out, b: []const u8) void {
        if (o.err != null or b.len == 0) return;
        sys.writeAll(o.fd, b) catch |e| {
            o.err = e;
        };
        o.sent += b.len;
    }

    /// Bytes written since the start, counting those still buffered.
    pub fn position(o: *const Out) u64 {
        return o.sent + o.w.end;
    }

    pub fn write(o: *Out, b: []const u8) void {
        if (b.len <= o.w.buffer.len - o.w.end) {
            @memcpy(o.w.buffer[o.w.end..][0..b.len], b);
            o.w.end += b.len;
        } else {
            o.flush();
            if (b.len >= o.w.buffer.len) {
                o.emit(b);
            } else {
                @memcpy(o.w.buffer[0..b.len], b);
                o.w.end = b.len;
            }
        }
        if (o.line_buffered and std.mem.indexOfScalar(u8, b, '\n') != null) o.flush();
    }

    pub inline fn byte(o: *Out, b: u8) void {
        if (o.w.end == o.w.buffer.len) o.flush();
        o.w.buffer[o.w.end] = b;
        o.w.end += 1;
        if (b == '\n' and o.line_buffered) o.flush();
    }

    pub fn splat(o: *Out, b: u8, n: usize) void {
        for (0..n) |_| o.byte(b);
    }

    pub fn print(o: *Out, comptime fmt: []const u8, args: anytype) void {
        o.w.print(fmt, args) catch {};
        if (o.line_buffered) o.flush();
    }

    /// `s` padded on the left to `width` bytes.
    pub fn right(o: *Out, s: []const u8, width: usize) void {
        if (s.len < width) o.splat(' ', width - s.len);
        o.write(s);
    }

    /// `s` padded on the right to `width` bytes.
    pub fn left(o: *Out, s: []const u8, width: usize) void {
        o.write(s);
        if (s.len < width) o.splat(' ', width - s.len);
    }

    pub fn flush(o: *Out) void {
        o.emit(o.w.buffered());
        o.w.end = 0;
    }

    pub fn failed(o: *const Out) bool {
        return o.err != null;
    }
};

test "output is complete, in order, and failure is remembered" {
    const p = try sys.pipe();
    var small: [7]u8 = undefined;
    var o: Out = .init(p[1], &small);
    o.write("abc");
    o.print("{d}-{s}", .{ 12345, "long enough to spill" });
    o.byte('!');
    o.splat('.', 9);
    o.flush();
    sys.close(p[1]);
    var got: [64]u8 = undefined;
    const n = try sys.readFull(p[0], &got);
    try std.testing.expectEqualStrings("abc12345-long enough to spill!.........", got[0..n]);
    o.write("x");
    o.flush();
    try std.testing.expect(o.failed());
}
