//! The first process of a throwaway Linux, for recording what Linux does.
//!
//! Booted as /init from an initramfs that holds only this and /bin/zconform,
//! on a stock distribution kernel under QEMU. It gives zconform what any
//! Linux program finds (/proc, /dev, a writable /tmp, the loopback interface
//! up, a terminal on descriptors 0-2), runs `zconform --record` between two
//! marker lines on the console, and powers the machine off.

const std = @import("std");
const linux = std.os.linux;

fn say(text: []const u8) void {
    _ = linux.syscall3(.write, 1, @intFromPtr(text.ptr), text.len);
}

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (switch (@import("builtin").cpu.arch) {
            .x86_64 => "and $-16, %%rsp\ncall oracle_main",
            .aarch64 => "mov x29, #0\nbl oracle_main",
            else => @compileError("x86_64 and aarch64 only"),
        });
}

export fn oracle_main() callconv(.c) noreturn {
    _ = linux.syscall5(.mount, @intFromPtr("proc"), @intFromPtr("/proc"), @intFromPtr("proc"), 0, 0);
    _ = linux.syscall5(.mount, @intFromPtr("devtmpfs"), @intFromPtr("/dev"), @intFromPtr("devtmpfs"), 0, 0);
    _ = linux.syscall5(.mount, @intFromPtr("tmpfs"), @intFromPtr("/tmp"), @intFromPtr("tmpfs"), 0, 0);

    // The console on 0, 1 and 2.
    const at_fdcwd: usize = @bitCast(@as(isize, -100));
    const con = linux.syscall4(.openat, at_fdcwd, @intFromPtr("/dev/console"), 2, 0);
    for (0..3) |fd| _ = linux.syscall3(.dup3, con, fd, 0);

    // Loopback up: SIOCGIFFLAGS, set IFF_UP, SIOCSIFFLAGS.
    const s = linux.syscall3(.socket, 2, 2, 0);
    var ifr: [40]u8 = @splat(0);
    ifr[0] = 'l';
    ifr[1] = 'o';
    _ = linux.syscall3(.ioctl, s, 0x8913, @intFromPtr(&ifr));
    ifr[16] |= 1;
    _ = linux.syscall3(.ioctl, s, 0x8914, @intFromPtr(&ifr));

    say("\nZCONFORM-RECORD-BEGIN\n");
    const sigchld: usize = 17;
    const pid = linux.syscall5(.clone, sigchld, 0, 0, 0, 0);
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "/bin/zconform", "--record" };
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = linux.syscall3(.execve, @intFromPtr("/bin/zconform"), @intFromPtr(&argv), @intFromPtr(&envp));
        say("exec failed\n");
        _ = linux.syscall1(.exit_group, 1);
    }
    var status: u32 = 0;
    _ = linux.syscall4(.wait4, pid, @intFromPtr(&status), 0, 0);
    say("ZCONFORM-RECORD-END\n");

    _ = linux.syscall0(.sync);
    _ = linux.syscall4(.reboot, 0xfee1dead, 672274793, 0x4321fedc, 0);
    while (true) {}
}
