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

/// The names of the attributes of a file, given by its handle or its path. That there
/// is no such thing where it is must be said twice: what is lost for one wrong answer,
/// as a network could give, nobody would hear of.
fn listed(file: anytype, buf: []u8) Error![]u8 {
    const get = if (@TypeOf(file) == sys.fd_t) sys.listAttrs else sys.listAttrsOf;
    return get(file, buf) catch |e| switch (e) {
        error.EOPNOTSUPP, error.ENOSYS => get(file, buf),
        else => e,
    };
}

/// Copy one part from file or directory `in` to `out`. False when the file system
/// of `out` has no place for something; any other trouble is an error.
pub fn copy(in: sys.fd_t, out: sys.fd_t, part: Part) Error!bool {
    if (!sys.is_linux) return sys.darwinAttrs(in, out, part != .contents, part == .rules);
    const s = struct {
        var list: [65536]u8 = undefined;
        var value: [65536]u8 = undefined;
    };
    const names = listed(in, &s.list) catch |e| switch (e) {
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
    const names = listed(path, buf) catch |e| switch (e) {
        error.EOPNOTSUPP, error.ENOSYS => "",
        else => return e,
    };
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| {
        if (n.len > 0 and !isSystems(n)) return n;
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

pub const Mark = [32]u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Tells whether the attributes and the access control list of an open file have
/// changed since an earlier mark. What the system changes by itself does not count.
pub fn mark(fd: sys.fd_t) Error!Mark {
    const s = struct {
        var list: [65536]u8 = undefined;
        var value: [65536]u8 = undefined;
        var rules: [16384]u8 align(4) = undefined;
    };
    var all: Mark = @splat(0);
    const names = listed(fd, &s.list) catch |e| switch (e) {
        // macOS answers the last two where a file cannot have any, or has none.
        error.EOPNOTSUPP, error.ENOSYS, error.EPERM, error.ENODATA => "",
        else => return e,
    };
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| {
        if (n.len == 0 or isSystems(n)) continue;
        const name: [*:0]const u8 = @ptrCast(n.ptr);
        var h: Sha256 = .init(.{});
        h.update(n);
        h.update(&.{0});
        if (sys.is_linux) {
            h.update(sys.getAttrFd(fd, name, &s.value) catch |e| if (e == error.ENODATA) continue else return e);
        } else if (std.mem.eql(u8, n, "com.apple.ResourceFork")) {
            var at: u32 = 0;
            while (true) {
                const k = sys.readAttr(fd, name, &s.value, at) catch |e| if (e == error.ENODATA) break else return e;
                if (k == 0) break;
                h.update(s.value[0..k]);
                at = std.math.add(u32, at, std.math.cast(u32, k) orelse return error.EFBIG) catch return error.EFBIG;
            }
        } else if (!std.mem.eql(u8, n, "com.apple.quarantine")) {
            const len = try sys.attrSize(fd, name);
            const v = std.heap.page_allocator.alloc(u8, len) catch return error.ENOMEM;
            defer std.heap.page_allocator.free(v);
            if (len > 0) h.update(v[0..try sys.readAttr(fd, name, v, 0)]);
        }
        add(&all, h.finalResult());
    }
    if (!sys.is_linux) {
        const r = try sys.darwinRules(fd, &s.rules);
        if (r.len > 0) {
            var h: Mark = undefined;
            Sha256.hash(r, &h, .{});
            add(&all, h);
        }
    }
    return all;
}

/// Whether `out` has all the attributes that `in` has, with the same values. What it
/// has besides does not matter. Linux only; on macOS `copy` compares them itself.
pub fn arrived(in: sys.fd_t, out: sys.fd_t) Error!bool {
    if (!sys.is_linux) return true;
    const s = struct {
        var list: [65536]u8 = undefined;
        var a: [65536]u8 = undefined;
        var b: [65536]u8 = undefined;
    };
    const names = listed(in, &s.list) catch |e| switch (e) {
        error.EOPNOTSUPP, error.ENOSYS => return true,
        else => return e,
    };
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| {
        if (n.len == 0 or isSystems(n)) continue;
        const name: [*:0]const u8 = @ptrCast(n.ptr);
        const x = try sys.getAttrFd(in, name, &s.a);
        const y = sys.getAttrFd(out, name, &s.b) catch |e| if (e == error.ENODATA or e == error.EOPNOTSUPP) return false else return e;
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

/// The order in which names are listed must not matter.
fn add(all: *Mark, one: Mark) void {
    for (all, one) |*x, y| x.* ^= y;
}

fn isSystems(n: []const u8) bool {
    const eql = std.mem.eql;
    if (!sys.is_linux) return eql(u8, n, "com.apple.provenance") or eql(u8, n, "com.apple.macl") or std.mem.startsWith(u8, n, "com.apple.lastuseddate");
    if (std.mem.startsWith(u8, n, "system.")) return !eql(u8, n, acl_access) and !eql(u8, n, acl_default);
    return eql(u8, n, "security.selinux") or eql(u8, n, "security.ima") or eql(u8, n, "security.evm");
}

const acl_access = "system.posix_acl_access";
const acl_default = "system.posix_acl_default";

test "a mark tells of any change to attributes" {
    const core = @import("core.zig");
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const a = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-mark-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    const x = try sys.open(a, .{ .mode = .rw, .create = true, .excl = true });
    defer sys.close(x);
    defer sys.unlinkAt(sys.cwd, a) catch {};
    const none = try mark(x);
    sys.setAttr(a, "user.one", "1", .nofollow) catch return error.SkipZigTest;
    const one = try mark(x);
    try std.testing.expect(!std.mem.eql(u8, &none, &one));
    try sys.setAttr(a, "user.one", "2", .nofollow);
    try std.testing.expect(!std.mem.eql(u8, &one, &try mark(x)));
    try sys.setAttr(a, "user.one", "1", .nofollow);
    try std.testing.expectEqualSlices(u8, &one, &try mark(x));
    try sys.setAttr(a, "user.two", "1", .nofollow);
    try std.testing.expect(!std.mem.eql(u8, &one, &try mark(x)));
}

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
    try std.testing.expect(try arrived(x, y));
    if (sys.is_linux) {
        try sys.setAttr(b, "user.zcu", "other", .nofollow);
        try std.testing.expect(!try arrived(x, y));
        try sys.dropAttrFd(y, "user.zcu");
        try std.testing.expect(!try arrived(x, y));
        try sys.setAttr(b, "user.zcu", "value\x00more", .nofollow);
        try sys.setAttr(b, "user.more", "1", .nofollow);
        try std.testing.expect(try arrived(x, y));
    }
    var v: [64]u8 = undefined;
    try std.testing.expectEqualStrings("value\x00more", try sys.getAttr(b, "user.zcu", &v, .nofollow));
}
