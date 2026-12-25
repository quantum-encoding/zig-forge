//! The files a torrent is made of, and the torrent.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Io = std.Io;
const Input = bt.create.Input;

pub const Problem = struct {
    /// The file the error is about.
    path: []const u8 = "",
};

/// Make a torrent of `given` and write it to `out`. What it needs until then is in `arena`.
pub fn create(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, given: []const u8, options: bt.create.Options, out: *Io.Writer, problem: *Problem) !void {
    problem.path = given;
    const cwd = Io.Dir.cwd();
    var o = options;
    var inputs: std.ArrayList(Input) = .empty;
    const st = try cwd.statFile(io, given, .{});
    var dir: ?Io.Dir = null;
    defer if (dir) |d| d.close(io);
    switch (st.kind) {
        .file => {
            o.single = true;
            try inputs.append(arena, .{ .path = "", .length = st.size, .executable = executable(st) });
        },
        .directory => {
            dir = try cwd.openDir(io, given, .{ .iterate = true });
            try walk(arena, io, dir.?, "", &inputs, 1, problem);
        },
        else => return error.NotAFile,
    }
    var c = try bt.create.Creator.init(gpa, inputs.items, o);
    defer c.deinit();
    const buffer = try arena.alloc(u8, 1 << 20);
    for (c.inputs) |i| {
        if (dir != null) problem.path = i.path;
        const file = if (dir) |d| try d.openFile(io, i.path, .{ .follow_symlinks = false }) else try cwd.openFile(io, given, .{});
        defer file.close(io);
        var at: u64 = 0;
        while (true) {
            const n = try file.readPositionalAll(io, buffer, at);
            if (n == 0) break;
            try c.write(buffer[0..n]);
            at += n;
        }
        try c.endFile();
    }
    problem.path = "";
    try c.finish(out);
}

fn executable(st: Io.File.Stat) bool {
    return st.permissions.toMode() & 0o111 != 0;
}

fn walk(arena: std.mem.Allocator, io: Io, dir: Io.Dir, below: []const u8, inputs: *std.ArrayList(Input), depth: usize, problem: *Problem) !void {
    if (depth == bt.limits.max_path_depth) return error.PathTooLong;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const joined = if (below.len == 0) try arena.dupe(u8, entry.name) else try std.mem.join(arena, "/", &.{ below, entry.name });
        problem.path = joined;
        const st = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        switch (st.kind) {
            .file => {
                if (inputs.items.len == bt.limits.max_files) return error.TooManyFiles;
                try inputs.append(arena, .{ .path = joined, .length = st.size, .executable = executable(st) });
            },
            .directory => {
                const child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try walk(arena, io, child, joined, inputs, depth + 1, problem);
            },
            .sym_link => return error.SymlinksUnsupported,
            else => return error.NotAFile,
        }
    }
}
