//! Copying what a file carries besides its contents, owner, mode and times: extended
//! attributes with macOS's resource forks, tags and Finder information, access
//! control lists, and on macOS the creation date and the hidden flag.

const std = @import("std");
const sys = @import("sys.zig");
const Error = sys.Error;

/// `contents` needs write permission, so it goes before the final owner and mode;
/// `rules` can take that permission away, and a change of owner clears capabilities,
/// so they go after.
///
/// `rules_dateless` leaves the creation date of `out` alone.
pub const Part = enum { contents, rules, rules_dateless };

/// Copy one part from file or directory `in` to `out`. False when the file system
/// of `out` has no place for something; any other trouble is an error.
pub fn copy(in: sys.fd_t, out: sys.fd_t, part: Part) Error!bool {
    if (!sys.is_linux) return sys.darwinAttrs(in, out, part != .contents, part == .rules);
    const s = struct {
        var list: [65536]u8 = undefined;
        var value: [65536]u8 = undefined;
    };
    const names = sys.listAttrs(in, &s.list) catch |e| switch (e) {
        error.EOPNOTSUPP, error.ENOSYS => return true,
        else => return e,
    };
    var kept = true;
    var access = false;
    var default = false;
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| {
        if (n.len == 0) continue;
        const rule = std.mem.startsWith(u8, n, "system.") or std.mem.startsWith(u8, n, "security.");
        if (rule == (part == .contents)) continue;
        const is_access = std.mem.eql(u8, n, acl_access);
        const is_default = std.mem.eql(u8, n, acl_default);
        // Policy labels new files, and other system attributes belong to one file system.
        if (std.mem.eql(u8, n, "security.selinux")) continue;
        if (std.mem.startsWith(u8, n, "system.") and !is_access and !is_default) continue;
        const name: [*:0]const u8 = @ptrCast(n.ptr);
        const v = sys.getAttrFd(in, name, &s.value) catch |e| {
            if (e == error.ENODATA) continue;
            return e;
        };
        if (is_access) access = true;
        if (is_default) default = true;
        sys.setAttrFd(out, name, v) catch |e| switch (e) {
            error.EOPNOTSUPP, error.ENOSYS, error.EPERM => kept = false,
            else => return e,
        };
    }
    if (part != .contents) {
        // The directory may have handed down lists that the original does not have.
        if (!access) sys.dropAttrFd(out, acl_access) catch {};
        if (!default) sys.dropAttrFd(out, acl_default) catch {};
    }
    return kept;
}

/// The first thing a file, or a link itself, carries that an archive or a copy of the
/// contents, owner, mode and times lacks; null if there is none. What the system
/// gives files by itself does not count. The name lies in `buf`.
pub fn extra(path: []const u8, buf: []u8) Error!?[]const u8 {
    const names = sys.listAttrsOf(path, buf) catch |e| switch (e) {
        error.EOPNOTSUPP, error.ENOSYS => "",
        else => return e,
    };
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| {
        if (n.len == 0) continue;
        const own = if (!sys.is_linux)
            // The last only tells when the file was opened.
            std.mem.eql(u8, n, "com.apple.provenance") or std.mem.eql(u8, n, "com.apple.macl") or std.mem.startsWith(u8, n, "com.apple.lastuseddate")
        else if (std.mem.startsWith(u8, n, "system."))
            !std.mem.eql(u8, n, acl_access) and !std.mem.eql(u8, n, acl_default)
        else
            std.mem.eql(u8, n, "security.selinux") or std.mem.eql(u8, n, "security.ima") or std.mem.eql(u8, n, "security.evm");
        if (!own) return n;
    }
    if (!sys.is_linux) {
        if (try sys.darwinHasRules(path)) return "an access control list";
        const flags = try sys.darwinFlags(path);
        // Those that people set; the others are the system's own.
        for (set_flags) |f| if (flags & f[0] != 0) return f[1];
    }
    return null;
}

const set_flags = [_]struct { u32, []const u8 }{
    .{ 0x8000, "the flag \"hidden\"" },
    .{ 0x2 | 0x20000, "the flag \"locked\"" },
    .{ 0x4 | 0x40000, "the flag \"append-only\"" },
    .{ 0x1, "the flag \"nodump\"" },
    .{ 0x8, "the flag \"opaque\"" },
};

const acl_access = "system.posix_acl_access";
const acl_default = "system.posix_acl_default";

test "extended attributes arrive with their values" {
    const core = @import("core.zig");
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const a = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-attr-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    const b = try std.mem.concat(core.arena, u8, &.{ a, "b" });
    const x = try sys.open(a, .{ .mode = .rw, .create = true, .excl = true });
    defer sys.close(x);
    defer sys.unlinkAt(sys.cwd, a) catch {};
    const y = try sys.open(b, .{ .mode = .rw, .create = true, .excl = true });
    defer sys.close(y);
    defer sys.unlinkAt(sys.cwd, b) catch {};
    sys.setAttr(a, "user.zcu", "value\x00more", .nofollow) catch return error.SkipZigTest;
    try std.testing.expect(try copy(x, y, .contents));
    try std.testing.expect(try copy(x, y, .rules));
    var v: [64]u8 = undefined;
    try std.testing.expectEqualStrings("value\x00more", try sys.getAttr(b, "user.zcu", &v, .nofollow));
}
