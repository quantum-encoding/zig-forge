//! The system calls that mount and umount need and `core.sys` does not have, and the
//! list of mounts. Only Linux has them in this form, and systems that follow it.

const std = @import("std");
const core = @import("core");
const mnt = @import("mnt");
const sys = core.sys;
const linux = std.os.linux;

fn check(r: usize) sys.Error!void {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return core.errno.from(@enumFromInt(@as(u16, @intCast(-s))));
}

pub fn mount(source: []const u8, target: []const u8, kind: []const u8, flags: u32, data: []const u8) sys.Error!void {
    if (!sys.is_linux) return error.ENOSYS;
    // The kernel takes one page and would cut the rest off without a word.
    if (data.len >= 4096) return error.E2BIG;
    const page = core.alloc(u8, 4096);
    @memset(page, 0);
    @memcpy(page[0..data.len], data);
    return check(linux.syscall5(.mount, @intFromPtr(core.dupeZ(source).ptr), @intFromPtr(core.dupeZ(target).ptr), @intFromPtr(core.dupeZ(kind).ptr), flags, if (data.len > 0) @intFromPtr(page.ptr) else 0));
}

pub const force: u32 = 1;
pub const detach: u32 = 2;
pub const nofollow: u32 = 8;

pub fn umount(target: []const u8, flags: u32) sys.Error!void {
    if (!sys.is_linux) return error.ENOSYS;
    return check(linux.syscall2(.umount2, @intFromPtr(core.dupeZ(target).ptr), flags));
}

/// What is mounted, in the kernel's order.
pub fn mounted() sys.Error![]mnt.Mounted {
    var r: std.ArrayListUnmanaged(mnt.Mounted) = .empty;
    if (core.input.readFile("/proc/self/mountinfo")) |text| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| if (mnt.parseMountinfo(core.arena, l) catch core.oom()) |m| r.append(core.arena, m) catch core.oom();
        return r.items;
    } else |_| {}
    const text = try core.input.readFile("/proc/self/mounts");
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (mnt.parseMounts(core.arena, l) catch core.oom()) |m| r.append(core.arena, m) catch core.oom();
    return r.items;
}

/// The mount on top at a path.
pub fn at(list: []const mnt.Mounted, target: []const u8) ?*const mnt.Mounted {
    var i = list.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, list[i].target, target)) return &list[i];
    }
    return null;
}

/// Names from the disk and the kernel, without what would act on the terminal.
pub const Shown = struct {
    s: []const u8,
    pub fn format(x: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (x.s) |c| try w.writeByte(if (c < 0x20 or c == 0x7f) '?' else c);
    }
};

pub fn shown(s: []const u8) Shown {
    return .{ .s = s };
}

/// These programs need no more rights than those of who runs them, and give none.
pub fn refuseSetId() void {
    if (sys.getuid() != sys.geteuid() or sys.getgid() != sys.getegid())
        core.die(1, "refused, as this program is not made to run set-user-ID", .{});
}
