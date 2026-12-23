//! Where a policy path lives, independent of the mount tree.
//!
//! The BPF side matches a file twice when it is reached through a mount outside
//! the host mount namespace: by absolute path, and by filesystem plus path
//! inside that filesystem. This module derives the second form from
//! /proc/<pid>/mountinfo.

const std = @import("std");

pub const Mount = struct {
    dev: u32, // kernel dev_t: major << 20 | minor
    root: []const u8, // directory of the filesystem that is mounted
    point: []const u8, // where it is mounted
};

pub const FsPath = struct { dev: u32, path: []const u8 };

/// Parse mountinfo text. Lines that do not parse are skipped. Strings are
/// allocated from `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]const Mount {
    var out: std.ArrayListUnmanaged(Mount) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        _ = f.next() orelse continue; // mount id
        _ = f.next() orelse continue; // parent id
        const devs = f.next() orelse continue;
        const root = f.next() orelse continue;
        const point = f.next() orelse continue;
        const colon = std.mem.indexOfScalar(u8, devs, ':') orelse continue;
        const major = std.fmt.parseInt(u32, devs[0..colon], 10) catch continue;
        const minor = std.fmt.parseInt(u32, devs[colon + 1 ..], 10) catch continue;
        // A root that does not start with '/' names a namespace file or a
        // deleted directory, never a place policy can point at.
        if (root.len == 0 or root[0] != '/' or point.len == 0 or point[0] != '/') continue;
        if (major >= 1 << 12 or minor >= 1 << 20) continue;
        try out.append(arena, .{
            .dev = major << 20 | minor,
            .root = try unescape(arena, root),
            .point = try unescape(arena, point),
        });
    }
    return out.items;
}

/// The kernel writes space, tab, newline and backslash as \ooo.
fn unescape(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '\\' and i + 4 <= s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8)) |ch| {
                out[n] = ch;
                i += 4;
                continue;
            } else |_| {}
        }
        out[n] = s[i];
        i += 1;
    }
    return out[0..n];
}

/// Is `path` equal to `prefix` or below it?
pub fn within(prefix: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, prefix, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

/// The filesystem location of an absolute path: the longest mount point above
/// it, and the last one listed when several are stacked on the same point.
pub fn locate(arena: std.mem.Allocator, mounts: []const Mount, path: []const u8) !?FsPath {
    var best: ?Mount = null;
    for (mounts) |m| {
        if (!within(m.point, path)) continue;
        if (best == null or m.point.len >= best.?.point.len) best = m;
    }
    const m = best orelse return null;
    const rest = if (m.point.len == 1) path[1..] else std.mem.trimStart(u8, path[m.point.len..], "/");
    if (rest.len == 0) return .{ .dev = m.dev, .path = m.root };
    const sep = if (m.root.len == 1) "" else "/";
    return .{ .dev = m.dev, .path = try std.mem.concat(arena, u8, &.{ m.root, sep, rest }) };
}

// A capture in the format of proc_pid_mountinfo(5): a btrfs layout with
// subvolumes, a bind mount, an escaped space and a stacked mount.
const sample =
    \\29 1 0:27 /@ / rw,relatime shared:1 - btrfs /dev/nvme0n1p2 rw,subvol=/@
    \\31 29 0:27 /@home /home rw,relatime shared:2 - btrfs /dev/nvme0n1p2 rw,subvol=/@home
    \\40 29 259:1 / /boot rw,relatime shared:3 - vfat /dev/nvme0n1p1 rw
    \\52 31 8:17 / /home/u/my\040disk rw - ext4 /dev/sdb1 rw
    \\53 31 8:33 /data /srv/x rw - ext4 /dev/sdc1 rw
    \\54 53 8:49 / /srv/x rw - ext4 /dev/sdd1 rw
    \\60 29 0:4 net:[4026531840] /run/netns/a rw - nsfs nsfs rw
;

test "mountinfo: locate a path by filesystem" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a, sample);
    try std.testing.expectEqual(@as(usize, 6), m.len);

    const cases = [_]struct { []const u8, u32, []const u8 }{
        .{ "/etc/passwd", 27, "/@/etc/passwd" },
        .{ "/home/u/.ssh", 27, "/@home/u/.ssh" },
        .{ "/home", 27, "/@home" },
        .{ "/homely", 27, "/@/homely" },
        .{ "/boot/vmlinuz", 259 << 20 | 1, "/vmlinuz" },
        .{ "/boot", 259 << 20 | 1, "/" },
        .{ "/home/u/my disk/f", 8 << 20 | 17, "/f" },
        .{ "/srv/x/f", 8 << 20 | 49, "/f" },
    };
    for (cases) |k| {
        const got = (try locate(a, m, k[0])).?;
        try std.testing.expectEqual(k[1], got.dev);
        try std.testing.expectEqualStrings(k[2], got.path);
    }
}
