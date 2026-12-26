//! The profile's system calls as a program for the kernel's filter.

const std = @import("std");
const linux = std.os.linux;
const Profile = @import("profile.zig").Profile;
const number = @import("syscalls.zig").number;
const check = @import("sys.zig").check;

const RET_KILL = 0x80000000;
const RET_ERRNO = 0x00050000;
const RET_ALLOW = 0x7fff0000;

const LD = 0x20; // BPF_LD | BPF_W | BPF_ABS
const AND = 0x54; // BPF_ALU | BPF_AND | BPF_K
const JEQ = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
const JGE = 0x35;
const JSET = 0x45;
const RET = 0x06;

const AUDIT_ARCH_X86_64 = 0xc000003e;
/// Calls of the x32 ABI pass for x86_64 but are numbered differently.
const X32_BIT = 0x40000000;

pub const Insn = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };

const EPERM = 1;
const ENOSYS = 38;

const CLONE_NEW_ANY = 0x7e020000;
const TIOCSTI = 0x5412;
const TIOCLINUX = 0x541c;

const Test = struct {
    arg: u3,
    mask: u32 = 0xffffffff,
    is: union(enum) { any, value: u32 },
};

/// What no profile can allow. A null test answers every call of that name.
const always = [_]struct { name: []const u8, when: ?Test = null, errno: u16 }{
    // What is asked for through a ring isn't filtered.
    .{ .name = "io_uring_setup", .errno = ENOSYS },
    .{ .name = "io_uring_enter", .errno = ENOSYS },
    .{ .name = "io_uring_register", .errno = ENOSYS },
    // In a user namespace of its own the program would have all capabilities again.
    .{ .name = "unshare", .errno = EPERM },
    .{ .name = "setns", .errno = EPERM },
    .{ .name = "clone", .when = .{ .arg = 0, .mask = CLONE_NEW_ANY, .is = .any }, .errno = EPERM },
    // The caller's session keyring is this program's too.
    .{ .name = "keyctl", .errno = EPERM },
    .{ .name = "add_key", .errno = EPERM },
    .{ .name = "request_key", .errno = EPERM },
    // Its flags are in memory, where a filter can't look. The C libraries go on to clone.
    .{ .name = "clone3", .errno = ENOSYS },
    // Both put characters into the terminal's input, for the shell outside to read.
    .{ .name = "ioctl", .when = .{ .arg = 1, .is = .{ .value = TIOCSTI } }, .errno = EPERM },
    .{ .name = "ioctl", .when = .{ .arg = 1, .is = .{ .value = TIOCLINUX } }, .errno = EPERM },
};

/// Memory that RLIMIT_DATA doesn't count.
const uncounted = [_]@TypeOf(always[0]){
    .{ .name = "mmap", .when = .{ .arg = 3, .mask = 0x21, .is = .{ .value = 0x21 } }, .errno = EPERM }, // MAP_SHARED and MAP_ANONYMOUS
    .{ .name = "mmap", .when = .{ .arg = 3, .mask = 0x100, .is = .any }, .errno = EPERM }, // MAP_GROWSDOWN
    .{ .name = "memfd_create", .errno = EPERM },
    .{ .name = "memfd_secret", .errno = EPERM },
    .{ .name = "shmget", .errno = EPERM },
};

pub const Options = struct {
    /// The memory limit is RLIMIT_DATA: refuse the memory that it doesn't count.
    data_limit_only: bool = false,
};

pub fn build(arena: std.mem.Allocator, p: *const Profile, options: Options) ![]Insn {
    var out: std.ArrayList(Insn) = .empty;
    try out.appendSlice(arena, &.{
        .{ .code = LD, .k = 4 }, // seccomp_data.arch
        .{ .code = JEQ, .jt = 1, .k = AUDIT_ARCH_X86_64 },
        .{ .code = RET, .k = RET_KILL },
        .{ .code = LD, .k = 0 }, // seccomp_data.nr
        .{ .code = JGE, .jf = 1, .k = X32_BIT },
        .{ .code = RET, .k = RET_KILL },
    });
    // Each rule has its own return, so no jump grows with the profile.
    for (p.syscalls.blocked) |n| try whole(arena, &out, n, RET_KILL);
    for (always) |r| try rule(arena, &out, r);
    if (options.data_limit_only) for (uncounted) |r| try rule(arena, &out, r);
    for (p.syscalls.allowed) |n| try whole(arena, &out, n, RET_ALLOW);
    try out.append(arena, .{ .code = RET, .k = switch (p.syscalls.default_action) {
        .kill => RET_KILL,
        .errno => RET_ERRNO | @as(u32, p.syscalls.errno_value orelse return error.InvalidErrno),
        .allow => RET_ALLOW,
    } });
    if (out.items.len > 4096) return error.ProfileTooLong;
    return out.items;
}

fn whole(arena: std.mem.Allocator, out: *std.ArrayList(Insn), name: []const u8, ret: u32) !void {
    const nr = number(name) orelse return error.UnknownSyscall;
    try out.appendSlice(arena, &.{ .{ .code = JEQ, .jf = 1, .k = nr }, .{ .code = RET, .k = ret } });
}

fn rule(arena: std.mem.Allocator, out: *std.ArrayList(Insn), r: @TypeOf(always[0])) !void {
    const ret = RET_ERRNO | @as(u32, r.errno);
    const t = r.when orelse return whole(arena, out, r.name, ret);
    const nr = number(r.name) orelse return error.UnknownSyscall;
    try out.appendSlice(arena, &.{
        .{ .code = JEQ, .jf = 5, .k = nr },
        .{ .code = LD, .k = 16 + 8 * @as(u32, t.arg) }, // the low half of the argument
        .{ .code = AND, .k = t.mask },
        switch (t.is) {
            .any => .{ .code = JSET, .jf = 1, .k = t.mask },
            .value => |v| .{ .code = JEQ, .jf = 1, .k = v },
        },
        .{ .code = RET, .k = ret },
        .{ .code = LD, .k = 0 },
    });
}

/// Holds for the caller as soon as this returns.
pub fn install(filter: []const Insn) !void {
    const prog: extern struct { len: u16, filter: [*]const Insn } = .{ .len = @intCast(filter.len), .filter = filter.ptr };
    _ = try check(linux.prctl(@intFromEnum(linux.PR.SET_SECCOMP), 2, @intFromPtr(&prog), 0, 0), "installing the filter");
}

const testing = std.testing;

/// Runs a filter as the kernel would.
fn eval(filter: []const Insn, arch: u32, nr: u32, args: [6]u64) !u32 {
    var a: u32 = 0;
    var pc: usize = 0;
    while (true) : (pc += 1) {
        const i = filter[pc];
        switch (i.code) {
            LD => a = switch (i.k) {
                0 => nr,
                4 => arch,
                16...63 => @truncate(args[(i.k - 16) / 8] >> @intCast(8 * (i.k % 8))),
                else => return error.BadLoad,
            },
            AND => a &= i.k,
            JEQ => pc += if (a == i.k) i.jt else i.jf,
            JGE => pc += if (a >= i.k) i.jt else i.jf,
            JSET => pc += if (a & i.k != 0) i.jt else i.jf,
            RET => return i.k,
            else => return error.BadInstruction,
        }
    }
}

test "blocked, always refused, allowed, default, in this order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p: Profile = .{ .profile_name = "t", .syscalls = .{
        .default_action = .errno,
        .errno_value = 13,
        .allowed = &.{ "read", "clone", "clone3", "ioctl", "mmap", "getrandom", "memfd_create" },
        .blocked = &.{ "ptrace", "unshare" },
    } };
    const plain = try build(arena.allocator(), &p, .{});
    const counted = try build(arena.allocator(), &p, .{ .data_limit_only = true });
    const none: [6]u64 = @splat(0);
    const E = struct {
        fn no(e: u32) u32 {
            return RET_ERRNO | e;
        }
    };
    const cases = [_]struct { name: []const u8, args: [6]u64 = none, plain: u32, counted: ?u32 = null }{
        .{ .name = "read", .plain = RET_ALLOW },
        .{ .name = "write", .plain = E.no(13) },
        .{ .name = "ptrace", .plain = RET_KILL },
        .{ .name = "unshare", .plain = RET_KILL },
        .{ .name = "setns", .plain = E.no(EPERM) },
        .{ .name = "clone3", .plain = E.no(ENOSYS) },
        .{ .name = "io_uring_setup", .plain = E.no(ENOSYS) },
        .{ .name = "io_uring_enter", .plain = E.no(ENOSYS) },
        .{ .name = "io_uring_register", .plain = E.no(ENOSYS) },
        .{ .name = "keyctl", .plain = E.no(EPERM) },
        .{ .name = "add_key", .plain = E.no(EPERM) },
        .{ .name = "request_key", .plain = E.no(EPERM) },
        .{ .name = "clone", .args = .{ 0x11, 0, 0, 0, 0, 0 }, .plain = RET_ALLOW },
        .{ .name = "clone", .args = .{ 0x10000011, 0, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "clone", .args = .{ 0x00020011, 0, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "clone", .args = .{ 0x02000011, 0, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "ioctl", .args = .{ 0, 0x5401, 0, 0, 0, 0 }, .plain = RET_ALLOW },
        .{ .name = "ioctl", .args = .{ 0, 0x5412, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "ioctl", .args = .{ 0, 0x1_0000_5412, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "ioctl", .args = .{ 0, 0x541c, 0, 0, 0, 0 }, .plain = E.no(EPERM) },
        .{ .name = "mmap", .args = .{ 0, 0, 0, 0x22, 0, 0 }, .plain = RET_ALLOW },
        .{ .name = "mmap", .args = .{ 0, 0, 0, 0x01, 0, 0 }, .plain = RET_ALLOW },
        .{ .name = "mmap", .args = .{ 0, 0, 0, 0x21, 0, 0 }, .plain = RET_ALLOW, .counted = E.no(EPERM) },
        .{ .name = "mmap", .args = .{ 0, 0, 0, 0x23, 0, 0 }, .plain = RET_ALLOW, .counted = E.no(EPERM) },
        .{ .name = "mmap", .args = .{ 0, 0, 0, 0x122, 0, 0 }, .plain = RET_ALLOW, .counted = E.no(EPERM) },
        .{ .name = "memfd_create", .plain = RET_ALLOW, .counted = E.no(EPERM) },
        .{ .name = "shmget", .plain = E.no(13), .counted = E.no(EPERM) },
    };
    for (cases) |c| {
        try testing.expectEqual(c.plain, try eval(plain, AUDIT_ARCH_X86_64, number(c.name).?, c.args));
        try testing.expectEqual(c.counted orelse c.plain, try eval(counted, AUDIT_ARCH_X86_64, number(c.name).?, c.args));
    }
    // i386's and x32's numbers.
    try testing.expectEqual(@as(u32, RET_KILL), try eval(plain, 0x40000003, 0, none));
    try testing.expectEqual(@as(u32, RET_KILL), try eval(plain, AUDIT_ARCH_X86_64, X32_BIT, none));
    try testing.expectEqual(@as(u32, RET_KILL), try eval(plain, AUDIT_ARCH_X86_64, 0xffffffff, none));
}

test "a profile may be long, and what it doesn't name is ended" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    for (0..3) |_| for ([_][]const u8{ "read", "write", "close" }) |n| for (0..60) |_| try names.append(arena.allocator(), n);
    const p: Profile = .{ .profile_name = "t", .syscalls = .{ .default_action = .kill, .allowed = names.items, .blocked = &.{"getpid"} } };
    const f = try build(arena.allocator(), &p, .{});
    try testing.expectEqual(@as(u32, RET_ALLOW), try eval(f, AUDIT_ARCH_X86_64, 3, @splat(0)));
    try testing.expectEqual(@as(u32, RET_KILL), try eval(f, AUDIT_ARCH_X86_64, 39, @splat(0)));
    try testing.expectEqual(@as(u32, RET_KILL), try eval(f, AUDIT_ARCH_X86_64, 4, @splat(0)));
}
