//! zvmm: run a virtual machine.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const vmm = @import("root.zig");
const Writer = std.Io.Writer;

const help =
    \\zvmm: run an x86_64 virtual machine on Linux's KVM
    \\
    \\  zvmm run --kernel FILE [options]
    \\
    \\  --kernel FILE         a bzImage, or an ELF file with a PVH entry
    \\  --protocol NAME       linux, pvh or zigix; without it, what the file says it is.
    \\                        Zigix's kernel does not say, so it needs this.
    \\  --initrd FILE         initial RAM disk
    \\  --cmdline TEXT        the kernel's command line
    \\  --memory MIB          RAM, 32 to 262144; default 512
    \\  --cpus N              processors, 1 to 32; default 1
    \\  --disk FILE[,ro]      a raw disk image or block device; at most four times
    \\  --tap NAME[,MAC]      network through this TAP device, which must exist
    \\  --input serial|virtio which console the terminal types into; default serial
    \\
    \\What the guest writes to its serial port and its virtio console goes to standard output
    \\as it is, escape sequences included. Ctrl-A x ends the machine; Ctrl-A Ctrl-A types one Ctrl-A.
    \\
    \\Exit status: 0 the guest switched off or Ctrl-A x, 1 trouble, 2 usage, 10 the guest
    \\asked for a restart, 11 the guest crashed the processor (triple fault).
    \\
;

/// Once the guest runs, the sandbox lets nothing but plain write(2) through.
fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "zvmm: " ++ fmt ++ "\n", args) catch "zvmm: trouble\n";
    _ = linux.write(2, text.ptr, text.len);
}

fn panicked(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    say("bug: {s}", .{message[0..@min(message.len, 200)]});
    linux.exit_group(1);
}
pub const panic = std.debug.FullPanic(panicked);

const Fail = error{Reported} || Writer.Error;

const Cli = struct {
    err: *Writer,

    fn stop(c: Cli, comptime fmt: []const u8, args: anytype) Fail {
        try c.err.print("zvmm: " ++ fmt ++ "\n", args);
        return error.Reported;
    }

    fn open(c: Cli, path: [:0]const u8, write: bool) Fail!linux.fd_t {
        const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = if (write) .RDWR else .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return c.stop("{s}: {t}", .{ path, linux.errno(rc) });
        return @intCast(rc);
    }

    /// A whole file, without a copy of our own.
    fn map(c: Cli, path: [:0]const u8) Fail![]const u8 {
        const fd = try c.open(path, false);
        defer _ = linux.close(fd);
        const size = try c.sizeOf(fd, path);
        if (size == 0 or size > 4 << 30) return c.stop("{s}: empty or larger than 4 GiB", .{path});
        const rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (linux.errno(rc) != .SUCCESS) return c.stop("{s}: {t}", .{ path, linux.errno(rc) });
        return @as([*]const u8, @ptrFromInt(rc))[0..size];
    }

    fn sizeOf(c: Cli, fd: linux.fd_t, path: []const u8) Fail!u64 {
        const rc = linux.lseek(fd, 0, linux.SEEK.END);
        if (linux.errno(rc) != .SUCCESS) return c.stop("{s}: {t}", .{ path, linux.errno(rc) });
        return rc;
    }

    fn disk(c: Cli, arena: std.mem.Allocator, text: []const u8) !vmm.Machine.Disk {
        const read_only = std.mem.endsWith(u8, text, ",ro");
        const path = try arena.dupeSentinel(u8, if (read_only) text[0 .. text.len - 3] else text, 0);
        const fd = try c.open(path, !read_only);
        // LOCK_SH or LOCK_EX, with LOCK_NB: two machines writing to one disk destroy it.
        const rc = linux.flock(fd, @as(i32, if (read_only) 1 else 2) | 4);
        if (linux.errno(rc) != .SUCCESS) return c.stop("{s}: in use by another machine", .{path});
        const size = try c.sizeOf(fd, path);
        if (size == 0 or size % 512 != 0) return c.stop("{s}: not a whole number of 512-byte sectors", .{path});
        return .{ .fd = fd, .bytes = size, .read_only = read_only, .name = std.fs.path.basename(path) };
    }

    fn tap(c: Cli, name: []const u8) Fail!linux.fd_t {
        // struct ifreq: the name, then the flags.
        var request: [40]u8 = @splat(0);
        if (name.len == 0 or name.len > 15) return c.stop("{s}: not an interface name", .{name});
        @memcpy(request[0..name.len], name);
        // Without this, TUNSETIFF would make a device that is gone after the run.
        var path: [64]u8 = undefined;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return c.stop("{s}: not an interface name", .{name});
        const flags_path = std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}/tun_flags", .{name}, 0) catch return c.stop("{s}: not an interface name", .{name});
        if (linux.errno(linux.access(flags_path, linux.F_OK)) != .SUCCESS) return c.stop("{s}: there is no such TAP device", .{name});
        const rc = linux.openat(linux.AT.FDCWD, "/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return c.stop("/dev/net/tun: {t}", .{linux.errno(rc)});
        std.mem.writeInt(u16, request[16..18], 0x1002, .little); // IFF_TAP | IFF_NO_PI
        const set = linux.ioctl(@intCast(rc), 0x400454ca, @intFromPtr(&request)); // TUNSETIFF
        if (linux.errno(set) != .SUCCESS) return c.stop("{s}: {t}", .{ name, linux.errno(set) });
        return @intCast(rc);
    }
};

fn parseMac(text: []const u8) ?[6]u8 {
    if (text.len != 17) return null;
    var mac: [6]u8 = undefined;
    for (&mac, 0..) |*b, i| {
        b.* = std.fmt.parseInt(u8, text[3 * i ..][0..2], 16) catch return null;
        if (i < 5 and text[3 * i + 2] != ':') return null;
    }
    return if (mac[0] & 1 != 0) null else mac; // a group address is no machine's
}

fn run(c: Cli, arena: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var kernel: ?[:0]const u8 = null;
    var initrd: ?[:0]const u8 = null;
    var cmdline: []const u8 = "";
    var protocol: ?vmm.boot.Protocol = null;
    var disks: std.ArrayList(vmm.Machine.Disk) = .empty;
    var tap_name: ?[]const u8 = null;
    var random: [64 + 6]u8 = undefined;
    if (linux.getrandom(&random, random.len, 0) != random.len) return c.stop("no random numbers", .{});
    var options: vmm.Machine.Options = .{ .memory = 512 << 20, .mac = random[64..70].* };
    options.mac[0] = (options.mac[0] & 0xfc) | 2; // locally administered, one machine

    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const name = args[i];
        if (i + 1 == args.len) return c.stop("{s} needs a value; try zvmm help", .{name});
        const value = args[i + 1];
        const eql = struct {
            fn eql(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.eql;
        if (eql(name, "--kernel")) {
            kernel = value;
        } else if (eql(name, "--initrd")) {
            initrd = value;
        } else if (eql(name, "--cmdline")) {
            cmdline = value;
        } else if (eql(name, "--protocol")) {
            protocol = std.meta.stringToEnum(vmm.boot.Protocol, value) orelse return c.stop("{s}: linux, pvh or zigix", .{value});
        } else if (eql(name, "--memory")) {
            const n = std.fmt.parseInt(u32, value, 10) catch 0;
            if (n < 32 or n > 262144 or n % 2 != 0) return c.stop("--memory: an even number of MiB from 32 to 262144", .{});
            options.memory = @as(u64, n) << 20;
        } else if (eql(name, "--cpus")) {
            options.cpus = std.fmt.parseInt(u8, value, 10) catch 0;
            if (options.cpus == 0 or options.cpus > vmm.layout.max_cpus) return c.stop("--cpus: 1 to 32", .{});
        } else if (eql(name, "--disk")) {
            if (disks.items.len == vmm.Machine.max_disks) return c.stop("at most four disks", .{});
            try disks.append(arena, try c.disk(arena, value));
        } else if (eql(name, "--tap")) {
            const comma = std.mem.indexOfScalar(u8, value, ',') orelse value.len;
            tap_name = value[0..comma];
            if (comma < value.len) options.mac = parseMac(value[comma + 1 ..]) orelse return c.stop("{s}: not a network address", .{value[comma + 1 ..]});
        } else if (eql(name, "--input")) {
            if (!eql(value, "serial") and !eql(value, "virtio")) return c.stop("--input: serial or virtio", .{});
            options.virtio_input = eql(value, "virtio");
        } else return c.stop("{s}: no such option; try zvmm help", .{name});
    }
    if (tap_name) |n| options.tap = try c.tap(n);
    options.disks = disks.items;
    const kernel_path = kernel orelse return c.stop("--kernel is missing; try zvmm help", .{});
    const image = try c.map(kernel_path);
    const ram_disk: []const u8 = if (initrd) |p| try c.map(p) else &.{};
    const speaks = protocol orelse vmm.boot.detect(image) catch |e| return c.stop("{s}: {t}", .{ kernel_path, e });

    const m = try arena.create(vmm.Machine.Machine);
    m.init(options, speaks, .{ .kernel = image, .initrd = ram_disk, .cmdline = cmdline, .seed = random[0..64] }) catch |e|
        return c.stop("{t}{s}", .{ e, if (e == error.NoKvm) ": /dev/kvm is missing or not open to this user" else "" });
    std.crypto.secureZero(u8, random[0..64]);
    _ = linux.munmap(image.ptr, image.len);
    if (ram_disk.len > 0) _ = linux.munmap(ram_disk.ptr, ram_disk.len);

    var terminal: linux.termios = undefined;
    const is_terminal = linux.errno(linux.tcgetattr(0, &terminal)) == .SUCCESS;
    if (is_terminal) {
        var raw = terminal;
        raw.iflag = .{};
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        _ = linux.tcsetattr(0, .DRAIN, &raw);
    }
    const stop = m.run() catch |e| {
        if (is_terminal) _ = linux.tcsetattr(0, .DRAIN, &terminal);
        say("{t}", .{e});
        return 1;
    };
    if (is_terminal) _ = linux.tcsetattr(0, .DRAIN, &terminal);
    switch (stop) {
        .off, .quit => return 0,
        .reset => return 10,
        .triple_fault => {
            say("the guest crashed the processor (triple fault)", .{});
            return 11;
        },
        .failed => |f| {
            say("KVM stopped: reason {d}, detail 0x{x}", .{ f.reason, f.detail });
            return 1;
        },
    }
}

pub fn main(init: std.process.Init) !void {
    var err_buf: [512]u8 = undefined;
    var err_file = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const c: Cli = .{ .err = &err_file.interface };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const status: u8 = status: {
        if (args.len >= 2 and std.mem.eql(u8, args[1], "run")) {
            break :status run(c, init.arena.allocator(), args[2..]) catch |e| switch (e) {
                error.Reported => 1,
                else => |x| return x,
            };
        }
        const asked = args.len == 2 and (std.mem.eql(u8, args[1], "help") or std.mem.eql(u8, args[1], "--help"));
        var out_file = std.Io.File.stdout().writerStreaming(init.io, &.{});
        try (if (asked) &out_file.interface else c.err).writeAll(help);
        break :status if (asked) 0 else 2;
    };
    c.err.flush() catch {};
    // The other threads end here too.
    linux.exit_group(status);
}
