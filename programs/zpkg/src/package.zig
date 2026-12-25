//! Building a package from a directory, and unpacking one into the store.

const std = @import("std");
const vfs = @import("vfs.zig");
const tar = @import("tar.zig");
const manifest = @import("manifest.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = manifest.Error || tar.Error || vfs.Error || error{
    /// The archive is not what its manifest says.
    ManifestMismatch,
    WriteFailed,
};

/// The files below `dir`, hashed, as a manifest lists them. Modes are normalised to 755 and 644 by
/// the owner's execute bit, so that the umask of whoever builds does not show.
pub fn scan(arena: Allocator, fs: vfs.Fs, dir: []const u8) Error![]manifest.File {
    var files: std.ArrayList(manifest.File) = .empty;
    try scanDir(arena, fs, dir, "", &files, 0);
    std.mem.sort(manifest.File, files.items, {}, struct {
        fn lt(_: void, a: manifest.File, b: manifest.File) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lt);
    return files.items;
}

fn scanDir(arena: Allocator, fs: vfs.Fs, root: []const u8, below: []const u8, out: *std.ArrayList(manifest.File), depth: usize) Error!void {
    if (depth > limits.max_path_depth) return error.InvalidManifest;
    const dir = if (below.len == 0) root else try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, below });
    for (try fs.list(arena, dir)) |e| {
        if (out.items.len >= limits.max_files) return error.InvalidManifest;
        const path = if (below.len == 0) e.name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ below, e.name });
        const real = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, path });
        const st = try fs.lstat(real) orelse return error.FileNotFound;
        switch (st.kind) {
            .dir => {
                try out.append(arena, .{ .path = path, .kind = .dir, .mode = 0o755 });
                try scanDir(arena, fs, root, path, out, depth + 1);
            },
            .link => try out.append(arena, .{ .path = path, .kind = .link, .mode = 0o777, .target = try fs.readLink(arena, real) }),
            .file => {
                const got = try hashFile(fs, real);
                try out.append(arena, .{ .path = path, .kind = .file, .mode = if (st.mode & 0o100 != 0) 0o755 else 0o644, .size = got.size, .sha256 = got.sha256 });
            },
            .other => return error.Unsupported,
        }
    }
}

pub fn hashFile(fs: vfs.Fs, path: []const u8) vfs.Error!struct { size: u64, sha256: [32]u8 } {
    const h = try fs.openRead(path);
    defer fs.close(h);
    var sha: Sha256 = .init(.{});
    var buf: [16384]u8 = undefined;
    var at: u64 = 0;
    while (true) {
        const n = try fs.read(h, at, &buf);
        if (n == 0) return .{ .size = at, .sha256 = sha.finalResult() };
        sha.update(buf[0..n]);
        at += n;
    }
}

/// Write the archive of `m`, whose files are below `dir`.
pub fn build(arena: Allocator, fs: vfs.Fs, dir: []const u8, m: manifest.Manifest, out: *std.Io.Writer) Error!void {
    const text = try m.encode(arena);
    try out.writeAll(&try tar.encodeHeader(.{ .path = manifest.member, .kind = .file, .mode = 0o644, .size = text.len }));
    try out.writeAll(text);
    try padTo(out, text.len);
    for (m.files) |f| {
        try out.writeAll(&try tar.encodeHeader(.{ .path = f.path, .kind = f.kind, .mode = f.mode, .size = f.size, .target = f.target }));
        if (f.kind != .file) continue;
        const h = try fs.openRead(try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, f.path }));
        defer fs.close(h);
        var sha: Sha256 = .init(.{});
        var buf: [16384]u8 = undefined;
        var at: u64 = 0;
        while (at < f.size) {
            const n = try fs.read(h, at, buf[0..@intCast(@min(buf.len, f.size - at))]);
            if (n == 0) return error.ManifestMismatch; // changed since it was scanned
            sha.update(buf[0..n]);
            try out.writeAll(buf[0..n]);
            at += n;
        }
        if (!std.mem.eql(u8, &sha.finalResult(), &f.sha256.?)) return error.ManifestMismatch;
        try padTo(out, f.size);
    }
    try out.splatByteAll(0, 2 * tar.block);
}

fn padTo(out: *std.Io.Writer, size: u64) Error!void {
    try out.splatByteAll(0, @intCast((tar.block - size % tar.block) % tar.block));
}

/// Read the manifest, which must be the first member.
pub fn readManifest(arena: Allocator, r: *tar.Reader) Error!struct { manifest: manifest.Manifest, bytes: []const u8 } {
    const h = try r.next() orelse return error.InvalidManifest;
    if (h.kind != .file or !std.mem.eql(u8, h.path, manifest.member) or h.size > limits.max_manifest) return error.InvalidManifest;
    const bytes = try arena.alloc(u8, @intCast(h.size));
    if (try r.read(bytes) != bytes.len) return error.Truncated;
    return .{ .manifest = try .parse(arena, bytes), .bytes = bytes };
}

pub const Unpacked = struct { manifest: manifest.Manifest, manifest_sha256: [32]u8 };

/// Unpack into `dest`, which must not exist yet. Everything is flushed when this returns, except the
/// entry of `dest` in its own directory. With no `dest` the archive is only checked.
pub fn unpack(arena: Allocator, fs: vfs.Fs, in: *std.Io.Reader, dest: ?[]const u8) Error!Unpacked {
    var r: tar.Reader = .{ .in = in };
    const first = try readManifest(arena, &r);
    const m = first.manifest;
    if (dest) |d| {
        try fs.mkdirNew(d);
        try fs.mkdirNew(try std.fmt.allocPrint(arena, "{s}/" ++ manifest.reserved, .{d}));
        try fs.writeNew(try std.fmt.allocPrint(arena, "{s}/" ++ manifest.member, .{d}), 0o644, first.bytes);
        try fs.syncDir(try std.fmt.allocPrint(arena, "{s}/" ++ manifest.reserved, .{d}));
    }
    var buf: [16384]u8 = undefined;
    for (m.files) |f| {
        const h = try r.next() orelse return error.ManifestMismatch;
        if (h.kind != f.kind or h.mode != f.mode or h.size != f.size) return error.ManifestMismatch;
        if (!std.mem.eql(u8, h.path, f.path) or !std.mem.eql(u8, h.target, f.target)) return error.ManifestMismatch;
        const path = if (dest) |d| try std.fmt.allocPrint(arena, "{s}/{s}", .{ d, f.path }) else null;
        switch (f.kind) {
            .dir => if (path) |p| try fs.mkdirNew(p),
            .link => if (path) |p| try fs.symlink(f.target, p),
            .file => {
                const out = if (path) |p| try fs.createNew(p, f.mode) else null;
                defer if (out) |o| fs.close(o);
                var sha: Sha256 = .init(.{});
                var at: u64 = 0;
                while (true) {
                    const n = try r.read(&buf);
                    if (n == 0) break;
                    sha.update(buf[0..n]);
                    if (out) |o| try fs.write(o, at, buf[0..n]);
                    at += n;
                }
                if (!std.mem.eql(u8, &sha.finalResult(), &f.sha256.?)) return error.ManifestMismatch;
                if (out) |o| try fs.sync(o);
            },
        }
    }
    if (try r.next() != null) return error.ManifestMismatch;
    if (dest) |d| {
        for (m.files) |f| if (f.kind == .dir) try fs.syncDir(try std.fmt.allocPrint(arena, "{s}/{s}", .{ d, f.path }));
        try fs.syncDir(d);
    }
    var sha: [32]u8 = undefined;
    Sha256.hash(first.bytes, &sha, .{});
    return .{ .manifest = m, .manifest_sha256 = sha };
}
