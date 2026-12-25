//! A disk for tests that remembers every write, to be able to say afterwards what it could have
//! held if the power had failed at any moment: every sector written before the last flush, and
//! of those written since any subset.

const std = @import("std");
const dev = @import("device.zig");
const Error = dev.Error;

pub const sector = 512;

pub const Recorder = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    log: std.ArrayList(Write) = .empty,
    flushes: u32 = 0,

    const Write = struct { after: u32, at: u64, data: *[sector]u8 };

    pub fn init(gpa: std.mem.Allocator, size: usize) !Recorder {
        const bytes = try gpa.alloc(u8, size);
        @memset(bytes, 0);
        return .{ .gpa = gpa, .bytes = bytes };
    }
    pub fn deinit(r: *Recorder) void {
        r.forget();
        r.log.deinit(r.gpa);
        r.gpa.free(r.bytes);
    }
    pub fn forget(r: *Recorder) void {
        for (r.log.items) |w| r.gpa.destroy(w.data);
        r.log.clearRetainingCapacity();
        r.flushes = 0;
    }
    pub fn device(r: *Recorder) dev.Device {
        return .{ .ptr = r, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = r.bytes.len };
    }
    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ptr));
        @memcpy(buf, r.bytes[@intCast(off)..][0..buf.len]);
    }
    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ptr));
        // The promise of device.zig.
        std.debug.assert(off % sector == 0 and buf.len % sector == 0);
        const at: usize = @intCast(off);
        var i: usize = 0;
        while (i < buf.len) : (i += sector) {
            const part = buf[i..][0..sector];
            // One that changes nothing cannot be told from one that got lost.
            if (std.mem.eql(u8, r.bytes[at + i ..][0..sector], part)) continue;
            const data = r.gpa.create([sector]u8) catch return error.InputOutput;
            data.* = part.*;
            r.log.append(r.gpa, .{ .after = r.flushes, .at = off + i, .data = data }) catch return error.InputOutput;
        }
        @memcpy(r.bytes[at..][0..buf.len], buf);
    }
    fn flush(ptr: *anyopaque) Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ptr));
        r.flushes += 1;
    }
};

/// Goes through the moments at which the power could have failed.
pub const Cuts = struct {
    log: []const Recorder.Write,
    /// What is certainly on the disk: the start for the first call of `at`.
    durable: []u8,
    /// Writes that `durable` has.
    done: usize = 0,

    pub const Lost = enum { all, none, some };

    /// The disk after the power failed once `n` writes were made. `n` must not go down from one
    /// call to the next.
    pub fn at(c: *Cuts, n: usize, lost: Lost, random: std.Random, out: []u8) void {
        const now: u32 = if (n == 0) 0 else c.log[n - 1].after;
        while (c.done < n and c.log[c.done].after < now) : (c.done += 1) put(c.durable, c.log[c.done]);
        @memcpy(out, c.durable);
        for (c.log[c.done..n]) |w| switch (lost) {
            .all => {},
            .none => put(out, w),
            .some => if (random.boolean()) put(out, w),
        };
    }
    fn put(to: []u8, w: Recorder.Write) void {
        to[@intCast(w.at)..][0..sector].* = w.data.*;
    }
};
