//! zvmm on macOS: run an arm64 virtual machine.

const std = @import("std");
const c = std.c;
const vmm = @import("root.zig");
const Writer = std.Io.Writer;

const help =
    \\zvmm: run an arm64 virtual machine on macOS's Hypervisor.framework
    \\
    \\  zvmm run --kernel FILE [options]
    \\
    \\  --kernel FILE         a Linux Image, not compressed, or an ELF file that is entered at a
    \\                        physical address
    \\  --initrd FILE         initial RAM disk
    \\  --cmdline TEXT        the kernel's command line
    \\  --memory MIB          RAM, 64 to 61440; default 512
    \\  --cpus N              processors, 1 to 16; default 1
    \\  --disk FILE[,ro]      a raw disk image; at most four times
    \\  --card unplugged      a network card whose link is down
    \\  --virtio 1.3|legacy   the version of virtio-mmio; default 1.3. Zigix needs legacy.
    \\  --input serial|virtio which console the terminal types into; default serial
    \\
    \\What the guest writes to its serial port and its virtio console goes to standard output
    \\as it is, escape sequences included. Ctrl-A x ends the machine; Ctrl-A Ctrl-A types one Ctrl-A.
    \\
    \\Exit status: 0 the guest switched off or Ctrl-A x, 1 trouble, 2 usage, 10 the guest
    \\asked for a restart.
    \\
;

/// In the sandbox, plain write(2) still works.
fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "zvmm: " ++ fmt ++ "\n", args) catch "zvmm: trouble\n";
    _ = c.write(2, text.ptr, text.len);
}

fn panicked(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    say("bug: {s}", .{message[0..@min(message.len, 200)]});
    c._exit(1);
}
pub const panic = std.debug.FullPanic(panicked);

const Fail = error{Reported} || Writer.Error;

const Cli = struct {
    err: *Writer,

    fn stop(s: Cli, comptime fmt: []const u8, args: anytype) Fail {
        try s.err.print("zvmm: " ++ fmt ++ "\n", args);
        return error.Reported;
    }

    fn open(s: Cli, path: [:0]const u8, write: bool) Fail!c.fd_t {
        const fd = c.open(path, .{ .ACCMODE = if (write) .RDWR else .RDONLY, .CLOEXEC = true });
        if (fd < 0) return s.stop("{s}: {t}", .{ path, c.errno(fd) });
        return fd;
    }

    fn sizeOf(s: Cli, fd: c.fd_t, path: []const u8) Fail!u64 {
        const n = c.lseek(fd, 0, c.SEEK.END);
        if (n < 0) return s.stop("{s}: {t}", .{ path, c.errno(n) });
        return @intCast(n);
    }

    /// A whole file, without a copy of our own.
    fn map(s: Cli, path: [:0]const u8) Fail![]align(std.heap.page_size_min) const u8 {
        const fd = try s.open(path, false);
        defer _ = c.close(fd);
        const size = try s.sizeOf(fd, path);
        if (size == 0 or size > 4 << 30) return s.stop("{s}: empty or larger than 4 GiB", .{path});
        const at = c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (at == c.MAP_FAILED) return s.stop("{s}: cannot be mapped", .{path});
        return @as([*]align(std.heap.page_size_min) const u8, @ptrCast(@alignCast(at)))[0..size];
    }

    fn disk(s: Cli, arena: std.mem.Allocator, text: []const u8) !vmm.Machine.Disk {
        const read_only = std.mem.endsWith(u8, text, ",ro");
        const path = try arena.dupeSentinel(u8, if (read_only) text[0 .. text.len - 3] else text, 0);
        const fd = try s.open(path, !read_only);
        // Two machines writing to one disk destroy it.
        if (c.flock(fd, @as(c_int, if (read_only) c.LOCK.SH else c.LOCK.EX) | c.LOCK.NB) != 0) return s.stop("{s}: in use by another machine", .{path});
        const size = try s.sizeOf(fd, path);
        if (size == 0 or size % 512 != 0) return s.stop("{s}: not a whole number of 512-byte sectors", .{path});
        return .{ .fd = fd, .bytes = size, .read_only = read_only, .name = std.fs.path.basename(path) };
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn run(s: Cli, arena: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var kernel: ?[:0]const u8 = null;
    var initrd: ?[:0]const u8 = null;
    var cmdline: []const u8 = "";
    var disks: std.ArrayList(vmm.Machine.Disk) = .empty;
    var random: [64 + 6]u8 = undefined;
    c.arc4random_buf(&random, random.len);
    var options: vmm.Machine.Options = .{ .memory = 512 << 20, .mac = random[64..70].* };
    options.mac[0] = (options.mac[0] & 0xfc) | 2; // locally administered, one machine

    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const name = args[i];
        if (i + 1 == args.len) return s.stop("{s} needs a value; try zvmm help", .{name});
        const value = args[i + 1];
        if (eql(name, "--kernel")) {
            kernel = value;
        } else if (eql(name, "--initrd")) {
            initrd = value;
        } else if (eql(name, "--cmdline")) {
            cmdline = value;
        } else if (eql(name, "--memory")) {
            const n = std.fmt.parseInt(u32, value, 10) catch 0;
            if (n < 64 or n > 61440 or n % 2 != 0) return s.stop("--memory: an even number of MiB from 64 to 61440", .{});
            options.memory = @as(u64, n) << 20;
        } else if (eql(name, "--cpus")) {
            options.cpus = std.fmt.parseInt(u8, value, 10) catch 0;
            if (options.cpus == 0 or options.cpus > vmm.layout_arm64.max_cpus) return s.stop("--cpus: 1 to 16", .{});
        } else if (eql(name, "--disk")) {
            if (disks.items.len == vmm.Machine.max_disks) return s.stop("at most four disks", .{});
            try disks.append(arena, try s.disk(arena, value));
        } else if (eql(name, "--card")) {
            if (!eql(value, "unplugged")) return s.stop("--card: only unplugged", .{});
            options.unplugged_card = true;
        } else if (eql(name, "--virtio")) {
            if (!eql(value, "1.3") and !eql(value, "legacy")) return s.stop("--virtio: 1.3 or legacy", .{});
            options.legacy = eql(value, "legacy");
        } else if (eql(name, "--input")) {
            if (!eql(value, "serial") and !eql(value, "virtio")) return s.stop("--input: serial or virtio", .{});
            options.virtio_input = eql(value, "virtio");
        } else return s.stop("{s}: no such option; try zvmm help", .{name});
    }
    options.disks = disks.items;
    const image = try s.map(kernel orelse return s.stop("--kernel is missing; try zvmm help", .{}));
    const ram_disk: []align(std.heap.page_size_min) const u8 = if (initrd) |p| try s.map(p) else &.{};

    const m = try arena.create(vmm.Machine.Machine);
    m.init(options, .{ .kernel = image, .initrd = ram_disk, .cmdline = cmdline, .seed = random[0..64], .cpus = options.cpus }) catch |e| switch (e) {
        error.NotEntitled => return s.stop("this program may not make virtual machines; sign it with tools/sign.sh", .{}),
        else => return s.stop("{t}", .{e}),
    };
    std.crypto.secureZero(u8, random[0..64]);
    _ = c.munmap(@constCast(image.ptr), image.len);
    if (ram_disk.len > 0) _ = c.munmap(@constCast(ram_disk.ptr), ram_disk.len);

    var terminal: c.termios = undefined;
    const is_terminal = c.tcgetattr(0, &terminal) == 0;
    if (is_terminal) {
        var raw = terminal;
        raw.iflag = .{};
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        _ = c.tcsetattr(0, .DRAIN, &raw);
    }
    const stop = m.run();
    if (is_terminal) _ = c.tcsetattr(0, .DRAIN, &terminal);
    switch (stop catch |e| {
        say("{t}", .{e});
        return 1;
    }) {
        .off, .quit => return 0,
        .reset => return 10,
        .failed => |f| {
            say("the guest cannot go on: syndrome 0x{x}, address 0x{x}", .{ f.reason, f.detail });
            return 1;
        },
    }
}

pub fn main(init: std.process.Init) !void {
    var err_buf: [512]u8 = undefined;
    var err_file = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const s: Cli = .{ .err = &err_file.interface };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const status: u8 = status: {
        if (args.len >= 2 and eql(args[1], "run")) {
            break :status run(s, init.arena.allocator(), args[2..]) catch |e| switch (e) {
                error.Reported => 1,
                else => |x| return x,
            };
        }
        const asked = args.len == 2 and (eql(args[1], "help") or eql(args[1], "--help"));
        var out_file = std.Io.File.stdout().writerStreaming(init.io, &.{});
        try (if (asked) &out_file.interface else s.err).writeAll(help);
        break :status if (asked) 0 else 2;
    };
    s.err.flush() catch {};
    // The other threads end here too.
    c._exit(status);
}
