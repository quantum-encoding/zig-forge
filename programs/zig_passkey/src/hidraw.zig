//! Linux's /dev/hidraw as a transport. System calls only, for the command line tool; the
//! library does not import this.

const std = @import("std");
const linux = std.os.linux;
const pk = @import("zig_passkey");
const Transport = pk.authenticator.Transport;

pub const Error = error{ CannotOpen, NotFido, UnsupportedReports };

const GetSize = linux.IOCTL.IOR('H', 0x01, c_int);
const Descriptor = extern struct { size: u32, value: [4096]u8 };
const GetDescriptor = linux.IOCTL.IOR('H', 0x02, Descriptor);

pub const Device = struct {
    fd: linux.fd_t,
    input_size: u8,
    output_size: u8,

    pub fn open(path: [*:0]const u8) Error!Device {
        const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.CannotOpen;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        var d: Descriptor = undefined;
        var size: c_int = 0;
        if (linux.errno(linux.ioctl(fd, GetSize, @intFromPtr(&size))) != .SUCCESS or size < 0 or size > d.value.len) return error.NotFido;
        d.size = @intCast(size);
        if (linux.errno(linux.ioctl(fd, GetDescriptor, @intFromPtr(&d))) != .SUCCESS) return error.NotFido;
        const sizes = pk.ctaphid.interface(d.value[0..d.size]) orelse return error.NotFido;
        if (sizes.input_size > 64 or sizes.input_size != sizes.output_size) return error.UnsupportedReports;
        return .{ .fd = fd, .input_size = @intCast(sizes.input_size), .output_size = @intCast(sizes.output_size) };
    }

    pub fn close(d: *Device) void {
        _ = linux.close(d.fd);
    }

    /// `d` must stay where it is.
    pub fn transport(d: *Device) Transport {
        return .{ .context = d, .report_size = d.input_size, .writeReport = writeReport, .readReport = readReport, .nowMs = nowMs, .random = random };
    }

    fn writeReport(context: *anyopaque, report: []const u8) error{TransportFailed}!void {
        const d: *Device = @ptrCast(@alignCast(context));
        // First the report number: 0 for a device that does not number its reports.
        var buffer: [65]u8 = @splat(0);
        @memcpy(buffer[1..][0..report.len], report);
        while (true) {
            const rc = linux.write(d.fd, &buffer, 1 + report.len);
            switch (linux.errno(rc)) {
                .SUCCESS => return if (rc == 1 + report.len) {} else error.TransportFailed,
                .INTR => {},
                else => return error.TransportFailed,
            }
        }
    }

    fn readReport(context: *anyopaque, buffer: *[64]u8, timeout_ms: u32) error{TransportFailed}!?[]const u8 {
        const d: *Device = @ptrCast(@alignCast(context));
        var fds = [_]linux.pollfd{.{ .fd = d.fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, std.math.cast(i32, timeout_ms) orelse std.math.maxInt(i32));
        switch (linux.errno(ready)) {
            .SUCCESS => {},
            .INTR => return null,
            else => return error.TransportFailed,
        }
        if (ready == 0) return null;
        if (fds[0].revents & linux.POLL.IN == 0) return error.TransportFailed;
        const n = linux.read(d.fd, buffer, buffer.len);
        return switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) error.TransportFailed else buffer[0..n],
            .INTR, .AGAIN => null,
            else => error.TransportFailed,
        };
    }

    pub fn nowMs(_: *anyopaque) u64 {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.BOOTTIME, &ts)) != .SUCCESS) @panic("no clock");
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    }

    fn random(_: *anyopaque, buffer: []u8) void {
        var at: usize = 0;
        while (at < buffer.len) {
            const n = linux.getrandom(buffer.ptr + at, buffer.len - at, 0);
            switch (linux.errno(n)) {
                .SUCCESS => at += n,
                .INTR => {},
                else => @panic("no randomness"),
            }
        }
    }
};
