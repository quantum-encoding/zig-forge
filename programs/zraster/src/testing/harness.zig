//! The headless test harness shared by zraster, zfont and zui (GUI_SPEC §3.7): golden frames
//! as a SHA-256 of the pixels plus a PNG dump in `goldens/`.
//!
//! The expected hashes live in `goldens/manifest.txt` (`name WxH sha256`), embedded into the
//! test binary at compile time. A normal run only compares; `-Dupdate-goldens=true` rewrites
//! the PNGs and the manifest. Look at the PNGs before committing them.
//!
//! Host-only: it writes files through libc. The library cores never import it.

const std = @import("std");
const zr = @import("zraster");
const png = @import("png");

pub const Surface = zr.Surface;

pub const Scene = struct {
    name: []const u8,
    width: u32,
    height: u32,
    render: *const fn (std.mem.Allocator, Surface) anyerror!void,
};

/// SHA-256 of the visible pixels, row by row, each pixel as 4 little-endian bytes
/// (B, G, R, A). Stride padding is not hashed.
pub fn pixelHash(s: Surface) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var y: u32 = 0;
    while (y < s.height) : (y += 1) {
        for (s.row(y)) |p| {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, p, .little);
            h.update(&b);
        }
    }
    return h.finalResult();
}

pub fn hexDigest(h: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(h, .lower);
}

pub const Entry = struct { width: u32, height: u32, hash: []const u8 };

/// The manifest line for `name`, if any.
pub fn lookup(manifest: []const u8, name: []const u8) ?Entry {
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const n = f.next() orelse continue;
        if (!std.mem.eql(u8, n, name)) continue;
        const size = f.next() orelse return null;
        const hash = f.next() orelse return null;
        const x = std.mem.indexOfScalar(u8, size, 'x') orelse return null;
        return .{
            .width = std.fmt.parseInt(u32, size[0..x], 10) catch return null,
            .height = std.fmt.parseInt(u32, size[x + 1 ..], 10) catch return null,
            .hash = hash,
        };
    }
    return null;
}

/// PNG of the surface composited over black (the premultiplied colour channels as they are).
pub fn encodePng(allocator: std.mem.Allocator, s: Surface) ![]u8 {
    const rgb = try allocator.alloc(u8, @as(usize, s.width) * s.height * 3);
    defer allocator.free(rgb);
    var i: usize = 0;
    var y: u32 = 0;
    while (y < s.height) : (y += 1) {
        for (s.row(y)) |p| {
            rgb[i] = zr.color.red(p);
            rgb[i + 1] = zr.color.green(p);
            rgb[i + 2] = zr.color.blue(p);
            i += 3;
        }
    }
    return png.encodePng(allocator, rgb, s.width, s.height);
}

pub fn writeFile(path: []const u8, bytes: []const u8) !void {
    var buf: [1024]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const f = std.c.fopen(@ptrCast(&buf), "wb") orelse return error.OpenFailed;
    defer _ = std.c.fclose(f);
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, f) != bytes.len) return error.WriteFailed;
}

/// Render every scene and compare with the manifest, or (`update`) rewrite `dir`'s PNGs and
/// manifest. Prints `golden NAME differs` for each mismatch, then fails.
pub fn check(allocator: std.mem.Allocator, scenes: []const Scene, manifest: []const u8, update: bool, dir: []const u8) !void {
    return checkIn(allocator, scenes, manifest, update, dir, "manifest.txt", true);
}

/// The same by hashes alone, in `file`: for pictures too large to keep, of what others show small.
pub fn checkHashes(allocator: std.mem.Allocator, scenes: []const Scene, manifest: []const u8, update: bool, dir: []const u8, file: []const u8) !void {
    return checkIn(allocator, scenes, manifest, update, dir, file, false);
}

fn checkIn(allocator: std.mem.Allocator, scenes: []const Scene, manifest: []const u8, update: bool, dir: []const u8, file: []const u8, pictures: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var failures: usize = 0;
    for (scenes) |sc| {
        var s = try Surface.init(allocator, sc.width, sc.height);
        defer s.deinit(allocator);
        try sc.render(allocator, s);
        const hex = hexDigest(pixelHash(s));
        if (update) {
            if (pictures) {
                const bytes = try encodePng(allocator, s);
                defer allocator.free(bytes);
                var path: [512]u8 = undefined;
                try writeFile(try std.fmt.bufPrint(&path, "{s}/{s}.png", .{ dir, sc.name }), bytes);
            }
            var line: [256]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&line, "{s} {d}x{d} {s}\n", .{ sc.name, sc.width, sc.height, &hex }));
            continue;
        }
        const want = lookup(manifest, sc.name) orelse {
            std.debug.print("golden {s} differs: not in the manifest (run with -Dupdate-goldens=true)\n", .{sc.name});
            failures += 1;
            continue;
        };
        if (want.width != sc.width or want.height != sc.height or !std.mem.eql(u8, want.hash, &hex)) {
            std.debug.print("golden {s} differs: want {d}x{d} {s}, got {d}x{d} {s}\n", .{ sc.name, want.width, want.height, want.hash, sc.width, sc.height, &hex });
            failures += 1;
        }
    }
    if (update) {
        var path: [512]u8 = undefined;
        try writeFile(try std.fmt.bufPrint(&path, "{s}/{s}", .{ dir, file }), out.items);
        return;
    }
    if (failures != 0) return error.GoldenMismatch;
}
