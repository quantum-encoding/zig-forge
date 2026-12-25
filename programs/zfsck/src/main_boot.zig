//! zfsck-boot: a system checks and repairs its own root before it is writable. Linux system
//! calls and nothing else: open (openat on aarch64), lseek, pread64, pwrite64, fsync, brk,
//! clock_gettime, write and exit, and what Zig's start code asks for: prlimit64, rt_sigaction,
//! sigaltstack.

const std = @import("std");
const zfsck = @import("zfsck");
const linux = std.os.linux;
const boot = zfsck.boot;

/// Everything is decided before the first write, and a repair that stops is taken back the next
/// time: a program that finds itself wrong traps, and whoever started it leaves the root alone.
pub const panic = std.debug.no_panic;

const usage =
    \\usage: zfsck-boot [-n] [-y] [-f] DEVICE
    \\
    \\Check the root filesystem before it is writable, and repair it.
    \\
    \\  -n   write nothing
    \\  -y   repair what costs files, names or contents too
    \\  -f   check it even if it was unmounted
    \\
    \\Exit status: 0 sound, 3 repaired (read it anew: start the system again),
    \\4 not to be written to, 8 operational error, 16 usage error.
    \\
;

/// Problems shown; the rest are counted.
const shown = 40;

/// 2 MiB of read-ahead.
var cache: [32]zfsck.device.Cached.Slot = undefined;

const Disk = struct {
    fd: linux.fd_t,
    size: u64,

    fn device(d: *Disk) zfsck.Device {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = d.size };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const rc = linux.pread(d.fd, buf.ptr + pos, buf.len - pos, @intCast(off + pos));
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0 or rc > buf.len - pos) return error.InputOutput,
                .INTR => continue,
                else => return error.InputOutput,
            }
            pos += rc;
        }
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const rc = linux.pwrite(d.fd, buf.ptr + pos, buf.len - pos, @intCast(off + pos));
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0 or rc > buf.len - pos) return error.InputOutput,
                .INTR => continue,
                else => return error.InputOutput,
            }
            pos += rc;
        }
    }

    fn flush(ptr: *anyopaque) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        while (true) switch (linux.errno(linux.fsync(d.fd))) {
            .SUCCESS => return,
            .INTR => {},
            else => return error.InputOutput,
        };
    }
};

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {}; // what fits
    var rest = w.buffered();
    while (rest.len != 0) {
        const rc = linux.write(1, rest.ptr, rest.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0 or rc > rest.len) return;
        rest = rest[rc..];
    }
}

fn misuse() u8 {
    print("{s}", .{usage[0 .. usage.len / 2]});
    print("{s}", .{usage[usage.len / 2 ..]});
    return 16;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var opt: boot.Options = .{};
    var path: ?[:0]const u8 = null;
    var args = init.args.iterate();
    _ = args.next();
    while (args.next()) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'n' => opt.look_only = true,
                'y' => opt.everything = true,
                'f' => opt.always = true,
                else => return misuse(),
            };
        } else if (path == null) path = a else return misuse();
    }
    const name = path orelse return misuse();

    // On a block device EXCL is refused while a filesystem on it is mounted.
    const opened = linux.open(name, .{ .ACCMODE = if (opt.look_only) .RDONLY else .RDWR, .EXCL = !opt.look_only, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) {
        print("zfsck-boot: {s}: {s}\n", .{ name, @tagName(linux.errno(opened)) });
        return 8;
    }
    var disk: Disk = .{ .fd = @intCast(opened), .size = 0 };
    const end = linux.lseek(disk.fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS or end < 512) {
        print("zfsck-boot: {s}: its size is not known\n", .{name});
        return 8;
    }
    disk.size = end - end % zfsck.device.Sectors.sector;

    var now: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &now)) == .SUCCESS and now.sec > 1_700_000_000)
        opt.now = std.math.cast(u32, now.sec) orelse 0; // else a clock that was never set

    const gpa: std.mem.Allocator = .{ .ptr = undefined, .vtable = &std.heap.BrkAllocator.vtable };
    for (&cache) |*slot| slot.holds = 0;
    var sectors: zfsck.device.Sectors = .{ .base = disk.device() };
    var cached: zfsck.device.Cached = .{ .base = sectors.device(), .slots = &cache };
    var log: zfsck.problem.Log = .{ .gpa = gpa, .keep = shown };
    const r = boot.run(gpa, cached.device(), opt, &log) catch |e| {
        report(&log);
        print("zfsck-boot: {s}: NOT TO BE WRITTEN TO: {s}\n", .{ name, switch (e) {
            error.DeviceChanged, error.CorruptUndo, error.WrongDevice => "a repair was cut short, and something wrote to it since; -y checks it as it is",
            else => @errorName(e),
        } });
        return 8;
    };
    report(&log);
    if (r.restored) print("zfsck-boot: {s}: a repair that was cut short was taken back first\n", .{name});
    switch (r.outcome) {
        .clean => print("zfsck-boot: {s}: {s}\n", .{ name, if (r.checked) "no errors" else "was unmounted" }),
        .repaired => print("zfsck-boot: {s}: repaired, {d} KiB written\n", .{ name, r.written }),
        else => |o| print("zfsck-boot: {s}: NOT TO BE WRITTEN TO: {s}\n", .{ name, switch (o) {
            .ask => "repairing it would lose something; look at the list, then run with -y",
            .beyond_repair => "damage that cannot be repaired",
            .no_room => "no room for the undo store; repair it from another system",
            .first_sector => "its first sector is in use; repair it from another system",
            .again => "repaired again and again: the disk does not keep what is written",
            .in_use => "marked as in use by another machine",
            .would_repair => "it needs a repair, which can go ahead",
            .clean, .repaired => unreachable,
        } }),
    }
    return if (r.outcome == .clean) 0 else if (r.outcome == .repaired) 3 else 4;
}

fn report(log: *const zfsck.problem.Log) void {
    for (log.items.items) |p| print("{f}\n", .{p});
    const all = log.damage + log.notes;
    if (all > log.items.items.len) print("... and {d} more\n", .{all - log.items.items.len});
}
