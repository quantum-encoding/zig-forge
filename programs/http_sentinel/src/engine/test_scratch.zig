// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Scratch directories for tests that touch the filesystem.
//!
//! Rooted in $TMPDIR (else /tmp), never under the source tree:
//! `std.testing.tmpDir` lands in `.zig-cache/tmp` inside the repo, and these
//! fixtures include symlinks pointing out of the scratch dir.

const std = @import("std");

pub const Scratch = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Absolute real path of the scratch root.
    path: [:0]u8,
    dir: std.Io.Dir,

    pub fn init(allocator: std.mem.Allocator, label: []const u8) !Scratch {
        const io = std.testing.io;

        const base = std.testing.environ.getAlloc(allocator, "TMPDIR") catch
            try allocator.dupe(u8, "/tmp");
        defer allocator.free(base);

        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);

        const spelled = try std.fmt.allocPrint(allocator, "{s}/http-sentinel-test-{s}-{s}", .{
            std.mem.trimEnd(u8, base, "/"), label, &rand_hex,
        });
        defer allocator.free(spelled);

        try std.Io.Dir.createDirAbsolute(io, spelled, .default_dir);
        const real = try std.Io.Dir.realPathFileAbsoluteAlloc(io, spelled, allocator);
        errdefer allocator.free(real);

        try assertOutsideTree(allocator, io, real);

        const dir = try std.Io.Dir.openDirAbsolute(io, real, .{});
        return .{ .allocator = allocator, .io = io, .path = real, .dir = dir };
    }

    pub fn deinit(self: *Scratch) void {
        self.dir.close(self.io);
        if (std.fs.path.dirname(self.path)) |parent_path| {
            if (std.Io.Dir.openDirAbsolute(self.io, parent_path, .{})) |parent| {
                var p = parent;
                p.deleteTree(self.io, std.fs.path.basename(self.path)) catch {};
                p.close(self.io);
            } else |_| {}
        }
        self.allocator.free(self.path);
    }

    /// Absolute path of `sub_path` inside the scratch dir. Caller frees.
    pub fn join(self: *const Scratch, sub_path: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.path, sub_path });
    }
};

/// Refuse a scratch root that resolved inside the working tree or a Zig cache.
fn assertOutsideTree(allocator: std.mem.Allocator, io: std.Io, real: []const u8) !void {
    if (std.mem.indexOf(u8, real, "/.zig-cache/") != null) return error.ScratchInsideTree;
    const cwd_real = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_real);
    const root = std.mem.trimEnd(u8, cwd_real, "/");
    if (root.len == 0) return;
    if (std.mem.startsWith(u8, real, root) and (real.len == root.len or real[root.len] == '/'))
        return error.ScratchInsideTree;
}
