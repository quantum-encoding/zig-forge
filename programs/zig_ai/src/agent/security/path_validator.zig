// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Path validation and sandbox enforcement
//! Ensures all file operations stay within the sandbox root

const std = @import("std");

pub const PathError = error{
    PathOutsideSandbox,
    PathContainsNullByte,
    PathTooLong,
    InvalidPath,
    SymlinkLoop,
    AccessDenied,
};

pub const PathValidator = struct {
    sandbox_root: []const u8,
    allocator: std.mem.Allocator,

    /// Canonical sandbox root (resolved)
    canonical_root: []const u8,

    /// Both lists with their links resolved, relative ones below the root.
    writable: []const []const u8,
    readonly: []const []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        sandbox_root: []const u8,
        writable_paths: []const []const u8,
        readonly_paths: []const []const u8,
    ) !PathValidator {
        // Canonicalize sandbox root
        const canonical = try canonicalizePath(allocator, sandbox_root);
        errdefer allocator.free(canonical);
        const writable = try resolveAll(allocator, canonical, writable_paths);
        errdefer freeAll(allocator, writable);
        const readonly = try resolveAll(allocator, canonical, readonly_paths);

        return PathValidator{
            .sandbox_root = sandbox_root,
            .allocator = allocator,
            .canonical_root = canonical,
            .writable = writable,
            .readonly = readonly,
        };
    }

    pub fn deinit(self: *PathValidator) void {
        self.allocator.free(self.canonical_root);
        freeAll(self.allocator, self.writable);
        freeAll(self.allocator, self.readonly);
    }

    fn resolveAll(allocator: std.mem.Allocator, root: []const u8, paths: []const []const u8) ![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (out.items) |p| allocator.free(p);
            out.deinit(allocator);
        }
        for (paths) |p| {
            const full = try std.fs.path.resolve(allocator, &.{ root, p });
            defer allocator.free(full);
            const real = try canonicalizePath(allocator, full);
            errdefer allocator.free(real);
            try out.append(allocator, real);
        }
        return out.toOwnedSlice(allocator);
    }

    fn freeAll(allocator: std.mem.Allocator, paths: []const []const u8) void {
        for (paths) |p| allocator.free(p);
        allocator.free(paths);
    }

    /// Validate a path is within the sandbox and return its canonical form
    pub fn validatePath(self: *const PathValidator, path: []const u8) ![]const u8 {
        // Check for null bytes
        if (std.mem.indexOfScalar(u8, path, 0) != null) {
            return PathError.PathContainsNullByte;
        }

        // Resolve path relative to sandbox root if not absolute
        const full_path = if (path.len > 0 and path[0] == '/') blk: {
            break :blk try self.allocator.dupe(u8, path);
        } else blk: {
            break :blk try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.canonical_root, path });
        };
        defer self.allocator.free(full_path);

        // Canonicalize
        const canonical = try canonicalizePath(self.allocator, full_path);
        errdefer self.allocator.free(canonical);

        // Check if within sandbox
        if (!isPathWithinRoot(canonical, self.canonical_root)) {
            return PathError.PathOutsideSandbox;
        }

        return canonical;
    }

    /// Like validatePath, for what is done to the name itself, such as deleting: where the
    /// last part is a link, the result is the link and not what it points to.
    pub fn validateEntry(self: *const PathValidator, path: []const u8) ![]const u8 {
        const name = std.fs.path.basename(path);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return self.validatePath(path);
        if (std.mem.indexOfScalar(u8, path, 0) != null) return PathError.PathContainsNullByte;

        const full = try std.fs.path.join(self.allocator, &.{ if (path[0] == '/') "/" else self.canonical_root, std.fs.path.dirname(path) orelse "." });
        defer self.allocator.free(full);
        const parent = try canonicalizePath(self.allocator, full);
        defer self.allocator.free(parent);
        const entry = try std.fs.path.join(self.allocator, &.{ parent, name });
        errdefer self.allocator.free(entry);
        if (!isPathWithinRoot(entry, self.canonical_root)) return PathError.PathOutsideSandbox;
        return entry;
    }

    /// Whether a read-only path lies at or below this one.
    pub fn holdsReadonly(self: *const PathValidator, canonical_path: []const u8) bool {
        for (self.readonly) |p| if (isPathWithinRoot(p, canonical_path)) return true;
        return false;
    }

    /// Check if a validated path is writable
    pub fn isWritable(self: *const PathValidator, canonical_path: []const u8) bool {
        for (self.readonly) |p| if (isPathWithinRoot(canonical_path, p)) return false;

        // If writable_paths is empty, entire sandbox is writable
        if (self.writable.len == 0) {
            return true;
        }

        // Check if path is under any writable path
        for (self.writable) |writable| {
            if (isPathWithinRoot(canonical_path, writable)) {
                return true;
            }
        }

        return false;
    }
};

extern "c" fn fdopen(fd: c_int, mode: [*:0]const u8) ?*std.c.FILE;

/// Opens one of the agent's own files in the sandbox, to write or to append. Commands can put
/// a link in its place that leads anywhere, and that is not followed.
pub fn openOwn(allocator: std.mem.Allocator, path: []const u8, how: enum { write, append }) !*std.c.FILE {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const fd = std.c.open(path_z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = how == .write,
        .APPEND = how == .append,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    return fdopen(fd, if (how == .write) "wb" else "ab") orelse {
        _ = std.c.close(fd);
        return error.OpenFailed;
    };
}

pub fn isLink(path: [*:0]const u8) bool {
    var buf: [1]u8 = undefined;
    return std.c.readlink(path, &buf, buf.len) >= 0;
}

/// Canonicalize a path (resolve ., .., symlinks)
/// Caller owns returned memory
pub fn canonicalizePath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    // Use realpath via C for proper symlink resolution
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    defer allocator.free(path_z);
    @memcpy(path_z, path);

    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const result = std.c.realpath(path_z.ptr, &resolved_buf);

    if (result == null) return canonicalizeMissing(allocator, path);

    const resolved = std.mem.span(result.?);
    return allocator.dupe(u8, resolved);
}

/// A path that doesn't exist yet: what exists of it is resolved with its links, for the
/// kernel will follow those when the file is made.
fn canonicalizeMissing(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const plain = try manualCanonicalize(allocator, path);
    defer allocator.free(plain);
    const plain_z = try allocator.dupeSentinel(u8, plain, 0);
    defer allocator.free(plain_z);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.c.realpath(plain_z.ptr, &buf)) |r| return allocator.dupe(u8, std.mem.span(r));
    // Only what isn't there may be missing: a link to nowhere, or one in a circle, is there.
    if (std.c.readlink(plain_z.ptr, &buf, buf.len) >= 0) return PathError.InvalidPath;

    const parent = std.fs.path.dirname(plain) orelse return allocator.dupe(u8, plain);
    const above = try canonicalizeMissing(allocator, parent);
    defer allocator.free(above);
    return std.fs.path.join(allocator, &.{ above, std.fs.path.basename(plain) });
}

/// Resolves . and .. by the text alone.
fn manualCanonicalize(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var components: std.ArrayListUnmanaged([]const u8) = .empty;
    defer components.deinit(allocator);

    const is_absolute = path.len > 0 and path[0] == '/';

    var iter = std.mem.splitScalar(u8, path, '/');
    while (iter.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) {
            continue;
        } else if (std.mem.eql(u8, component, "..")) {
            if (components.items.len > 0) {
                _ = components.pop();
            }
        } else {
            try components.append(allocator, component);
        }
    }

    // Build result
    var result: std.ArrayListUnmanaged(u8) = .empty;
    defer result.deinit(allocator);

    if (is_absolute) {
        try result.append(allocator, '/');
    }

    for (components.items, 0..) |comp, i| {
        if (i > 0) {
            try result.append(allocator, '/');
        }
        try result.appendSlice(allocator, comp);
    }

    if (result.items.len == 0) {
        return allocator.dupe(u8, if (is_absolute) "/" else ".");
    }

    return result.toOwnedSlice(allocator);
}

/// Check if path is within root directory
fn isPathWithinRoot(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';

    // Path must start with root
    if (!std.mem.startsWith(u8, path, root)) {
        return false;
    }

    // If path is exactly root, it's valid
    if (path.len == root.len) {
        return true;
    }

    // If path is longer, next char must be /
    // This prevents /home/user matching /home/user2
    if (path.len > root.len) {
        return path[root.len] == '/';
    }

    return false;
}

// Tests
test "path within root" {
    try std.testing.expect(isPathWithinRoot("/home/user/work", "/home/user"));
    try std.testing.expect(isPathWithinRoot("/home/user", "/home/user"));
    try std.testing.expect(!isPathWithinRoot("/home/user2", "/home/user"));
    try std.testing.expect(!isPathWithinRoot("/etc/passwd", "/home/user"));
}

test "manual canonicalize" {
    const allocator = std.testing.allocator;

    const result1 = try manualCanonicalize(allocator, "/home/user/../user/./work");
    defer allocator.free(result1);
    try std.testing.expectEqualStrings("/home/user/work", result1);

    const result2 = try manualCanonicalize(allocator, "foo/bar/../baz");
    defer allocator.free(result2);
    try std.testing.expectEqualStrings("foo/baz", result2);
}

test "a link in the sandbox is no way out for a file that doesn't exist yet" {
    const a = std.testing.allocator;
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    const base = try std.fmt.allocPrintSentinel(a, "{s}/zig-ai-paths.{d}", .{ std.mem.trimEnd(u8, tmp, "/"), std.c.getpid() }, 0);
    defer a.free(base);
    const made = [_][]const u8{ "", "/root", "/root/dir", "/outside" };
    for (made) |d| {
        const p = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ base, d }, 0);
        defer a.free(p);
        try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(p, 0o700));
    }
    const links = [_][2][]const u8{ .{ "../outside", "/root/out" }, .{ "../outside/new", "/root/dangling" }, .{ "dir", "/root/in" } };
    for (links) |l| {
        const target = try a.dupeSentinel(u8, l[0], 0);
        defer a.free(target);
        const p = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ base, l[1] }, 0);
        defer a.free(p);
        try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(target, p));
    }
    defer {
        for ([_][]const u8{ "/root/out", "/root/dangling", "/root/in" }) |d| {
            const p = std.fmt.allocPrintSentinel(a, "{s}{s}", .{ base, d }, 0) catch unreachable;
            defer a.free(p);
            _ = std.c.unlink(p);
        }
        var i = made.len;
        while (i > 0) {
            i -= 1;
            const p = std.fmt.allocPrintSentinel(a, "{s}{s}", .{ base, made[i] }, 0) catch unreachable;
            defer a.free(p);
            _ = std.c.rmdir(p);
        }
    }
    const root = try std.fmt.allocPrint(a, "{s}/root", .{base});
    defer a.free(root);
    var v = try PathValidator.init(a, root, &.{}, &.{});
    defer v.deinit();
    for ([_][]const u8{ "out", "out/new", "out/a/b", "dir/../out/new", "dangling", "dangling/x", "in/../../x", "../x" }) |p| {
        if (v.validatePath(p)) |got| {
            defer a.free(got);
            std.debug.print("{s} -> {s}\n", .{ p, got });
            return error.Escaped;
        } else |_| {}
    }
    for ([_][2][]const u8{ .{ "new", "/new" }, .{ "in/new", "/dir/new" }, .{ "a/b/c", "/a/b/c" }, .{ "dir/./x/../y", "/dir/y" } }) |c| {
        const got = try v.validatePath(c[0]);
        defer a.free(got);
        try std.testing.expect(std.mem.startsWith(u8, got, v.canonical_root));
        try std.testing.expectEqualStrings(c[1], got[v.canonical_root.len..]);
    }
}
