//! What becomes of the file that was read when another takes its place (`--rm`): the new
//! file gets what it carried, and it goes only when the new one is safely on the disk, and
//! only if it is still the file that was read.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const reason = @import("console.zig").reason;
const linux = std.os.linux;

/// `contents` needs the permission to write, so it goes before the final mode. `rules` are
/// access control lists, which a later change of the mode would alter.
pub const Part = enum { contents, rules };

const access_list = "system.posix_acl_access";

/// Give `to` the attributes of `from`. Returns why not, if it did not get all of them.
pub fn carry(from: Io.File, to: Io.File, part: Part) ?[]const u8 {
    switch (builtin.os.tag) {
        .linux => {},
        .macos => {
            const all = std.c.fcopyfile(from.handle, to.handle, null, if (part == .rules) .{ .ACL = true } else .{ .XATTR = true }) == 0;
            return if (all) null else "its attributes cannot be copied";
        },
        else => return "attributes are not supported on this system",
    }
    const s = struct {
        var names: [1 << 16]u8 = undefined;
        var value: [1 << 16]u8 = undefined;
    };
    var given = false;
    // That there are no such things here has to be said twice: one wrong answer, as from a
    // network, would lose them without a word.
    var tries: usize = 0;
    const names = while (true) : (tries += 1) {
        const n = linux.flistxattr(from.handle, &s.names, s.names.len);
        switch (linux.errno(n)) {
            .SUCCESS => break s.names[0..n],
            .OPNOTSUPP, .NOSYS => if (tries > 0) return null,
            else => |e| return @tagName(e),
        }
    };
    var it = std.mem.tokenizeScalar(u8, names, 0);
    while (it.next()) |x| {
        const is_list = std.mem.eql(u8, x, access_list);
        // Labels and capabilities are given by the system's policy, not by a file that was
        // packed or unpacked, like the set-user-ID bit. Others of the system belong to
        // one file system.
        if (std.mem.startsWith(u8, x, "security.")) continue;
        if (std.mem.startsWith(u8, x, "system.") and !is_list) continue;
        if (is_list != (part == .rules)) continue;
        const key: [*:0]const u8 = @ptrCast(x.ptr);
        const n = linux.fgetxattr(from.handle, key, &s.value, s.value.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .NODATA => continue,
            else => |e| return @tagName(e),
        }
        const e = linux.errno(linux.fsetxattr(to.handle, key, &s.value, n, 0));
        if (e != .SUCCESS) return if (e == .OPNOTSUPP) "no place for its attributes" else @tagName(e);
        if (is_list) given = true;
    }
    // The folder may have handed one down that the original does not have.
    if (part == .rules and !given) _ = linux.syscall2(.fremovexattr, @intCast(to.handle), @intFromPtr(access_list));
    return null;
}

const Owner = struct { user: u32, group: u32 };

fn ownerOf(file: Io.File) ?Owner {
    switch (builtin.os.tag) {
        .linux => {
            var s: linux.Statx = undefined;
            if (linux.errno(linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &s)) != .SUCCESS) return null;
            return .{ .user = s.uid, .group = s.gid };
        },
        .macos => {
            var s: std.c.Stat = undefined;
            return if (std.c.fstat(file.handle, &s) == 0) .{ .user = s.uid, .group = s.gid } else null;
        },
        else => return null,
    }
}

/// Owner and permissions as far as the system allows, without the bits that run a program
/// with the rights of others.
pub fn setOwner(io: Io, from: Io.File, to: Io.File, mode: u32) void {
    var m = mode & 0o777;
    if (ownerOf(from)) |x| {
        // What was allowed to one group must not be allowed to another.
        to.setOwner(io, null, x.group) catch {
            m &= ~@as(u32, 0o070);
        };
        to.setOwner(io, x.user, null) catch {};
    } else m &= ~@as(u32, 0o070);
    // Without it the file stays as it was made: for its owner only.
    to.setPermissions(io, .fromMode(@intCast(m))) catch {};
}

/// Have the name of a new file written to the disk.
pub fn flushFolder(io: Io, path: []const u8) !void {
    var d = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true });
    defer d.close(io);
    const f: Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    try f.sync(io);
}

/// The same file with the same content. The time of the last change of any kind is left
/// out where a new name has altered it.
fn unchanged(a: Io.File.Stat, b: Io.File.Stat, renamed: bool) bool {
    return a.kind == b.kind and a.inode == b.inode and a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds and
        (renamed or a.ctime.nanoseconds == b.ctime.nanoseconds);
}

/// Where the original is if it could not get its name back.
pub var aside: [std.fs.max_path_bytes]u8 = undefined;

pub const Outcome = union(enum) { removed, changed, failed: anyerror, aside: []const u8 };

/// Remove what `path` names if it is still `file`, as it was at `first`. It gets another
/// name before that, so that nothing that takes the name in the meantime is removed.
pub fn remove(io: Io, path: []const u8, file: Io.File, first: Io.File.Stat) Outcome {
    const cwd = Io.Dir.cwd();
    const link = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return .changed;
    const there = cwd.statFile(io, path, .{}) catch return .changed;
    const read = file.stat(io) catch |e| return .{ .failed = e };
    if (!unchanged(first, there, false) or !unchanged(first, read, false)) return .changed;

    var random: [8]u8 = undefined;
    io.random(&random);
    const other = std.fmt.bufPrint(&aside, "{s}/.zzstd-old-{x}", .{ std.fs.path.dirname(path) orelse ".", std.mem.readInt(u64, &random, .little) }) catch
        return .{ .failed = error.NameTooLong };
    cwd.rename(path, cwd, other, io) catch |e| return .{ .failed = e };
    const outcome: Outcome = outcome: {
        const moved = cwd.statFile(io, other, .{ .follow_symlinks = false }) catch |e| break :outcome .{ .failed = e };
        const now = file.stat(io) catch |e| break :outcome .{ .failed = e };
        if (!unchanged(link, moved, true) or !unchanged(first, now, true)) break :outcome .changed;
        cwd.deleteFile(io, other) catch |e| break :outcome .{ .failed = e };
        return .removed;
    };
    cwd.renamePreserve(other, cwd, path, io) catch return .{ .aside = other };
    return outcome;
}
