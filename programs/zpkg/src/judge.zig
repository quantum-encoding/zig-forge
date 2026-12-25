//! What tools/differential.py asks. One JSON object on each line of standard input, one line of answer:
//!   {"new": true, "root": TEXT}               a new client that trusts this root (no answer)
//!   {"now": SECONDS, "files": {NAME: TEXT}, "find": [PATH...]}   "ok VERSIONS FOUND..." or "no ERROR"
//!   {"canonical": TEXT}                       canonical JSON in hex, or "no ERROR"
//!   {"pattern": TEXT, "path": TEXT}           "true" or "false"
//!   {"tar": HEX}                              PATH KIND MODE SIZE TARGET SHA256 of each, or "no ERROR"
//!   {"image": FILE, "paths": [PATH...]}       SIZE:SHA256 of each file read from a filesystem image
//! TUF metadata is judged as `tuf.Updater` does it, with everything in memory.

const std = @import("std");
const tuf = @import("tuf.zig");
const json = @import("json.zig");
const tar = @import("tar.zig");
const ext4 = @import("ext4.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const Files = std.array_hash_map.String([]const u8);

const Judge = struct {
    gpa: Allocator,
    trusted: Files = .empty,
    offered: json.ObjectMap = .empty,

    fn of(ctx: *anyopaque) *Judge {
        return @ptrCast(@alignCast(ctx));
    }
    fn load(ctx: *anyopaque, arena: Allocator, role: []const u8) tuf.StoreError!?[]u8 {
        return try arena.dupe(u8, of(ctx).trusted.get(role) orelse return null);
    }
    fn save(ctx: *anyopaque, role: []const u8, bytes: []const u8) tuf.StoreError!void {
        const j = of(ctx);
        try j.trusted.put(j.gpa, try j.gpa.dupe(u8, role), try j.gpa.dupe(u8, bytes));
    }
    fn delete(ctx: *anyopaque, role: []const u8) tuf.StoreError!void {
        _ = of(ctx).trusted.orderedRemove(role);
    }
    fn metadata(ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) tuf.FetchError![]u8 {
        const v = of(ctx).offered.get(name) orelse return error.NotFound;
        if (v.string.len > max) return error.TooLarge;
        return arena.dupe(u8, v.string);
    }
    fn target(_: *anyopaque, _: []const u8, _: u64, _: *std.Io.Writer) tuf.FetchError!void {
        return error.NotFound;
    }
};

fn other(a: Allocator, io: std.Io, o: json.ObjectMap) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (o.get("canonical")) |t| {
        try out.print(a, "{x}", .{try json.canonical(a, try json.parse(a, t.string))});
    } else if (o.get("pattern")) |p| {
        try out.print(a, "{}", .{tuf.matchPath(p.string, o.get("path").?.string)});
    } else if (o.get("tar")) |t| {
        const bytes = try a.alloc(u8, t.string.len / 2);
        _ = try std.fmt.hexToBytes(bytes, t.string);
        var in: std.Io.Reader = .fixed(bytes);
        var r: tar.Reader = .{ .in = &in };
        while (try r.next()) |h| {
            try out.print(a, "{x} {t} {o} {d} {x} ", .{ h.path, h.kind, h.mode, h.size, h.target });
            try digest(a, &out, &r);
        }
    } else if (o.get("image")) |name| {
        const file = try std.Io.Dir.cwd().openFile(io, name.string, .{});
        defer file.close(io);
        var image: Image = .{ .io = io, .file = file };
        const v: ext4.Volume = try .open(.{ .ctx = &image, .read = Image.read });
        for (o.get("paths").?.array.items) |p| {
            const inode = v.find(p.string) catch |e| {
                try out.print(a, "{t} ", .{e});
                continue;
            };
            const bytes = try a.alloc(u8, @intCast(@min(inode.size, 1 << 24)));
            try v.read(inode, 0, bytes);
            try out.print(a, "{d}:{s} ", .{ inode.size, json.hexDigest(bytes) });
        }
    } else return error.Unknown;
    return out.items;
}

fn digest(a: Allocator, out: *std.ArrayList(u8), r: *tar.Reader) !void {
    var sha: Sha256 = .init(.{});
    var buf: [700]u8 = undefined;
    while (true) {
        const n = try r.read(&buf);
        if (n == 0) break;
        sha.update(buf[0..n]);
    }
    try out.print(a, "{x} ", .{sha.finalResult()});
}

const Image = struct {
    io: std.Io,
    file: std.Io.File,

    fn read(ctx: *anyopaque, offset: u64, buf: []u8) bool {
        const i: *Image = @ptrCast(@alignCast(ctx));
        return (i.file.readPositionalAll(i.io, buf, offset) catch return false) == buf.len;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var in_buf: [1 << 16]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var j: Judge = .{ .gpa = gpa };
    while (true) {
        var line: std.Io.Writer.Allocating = .init(gpa);
        _ = in.interface.streamDelimiter(&line.writer, '\n') catch |e| if (e == error.EndOfStream) return else return e;
        in.interface.toss(1);
        const o = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, line.written(), .{})).object;
        if (o.contains("new")) {
            j.trusted = .empty;
            try Judge.save(&j, "root", o.get("root").?.string);
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena.deinit();
        if (!o.contains("files")) {
            const text = other(arena.allocator(), init.io, o) catch |e| try std.fmt.allocPrint(gpa, "no {t}", .{e});
            try out.interface.print("{s}\n", .{text});
            try out.interface.flush();
            continue;
        }
        j.offered = o.get("files").?.object;
        var u: tuf.Updater = .{
            .arena = arena.allocator(),
            .fetcher = .{ .ctx = &j, .metadata = Judge.metadata, .target = Judge.target },
            .store = .{ .ctx = &j, .load = Judge.load, .save = Judge.save, .delete = Judge.delete },
            .now = o.get("now").?.integer,
            .policy = .{ .ed25519_only = false },
        };
        const w = &out.interface;
        if (u.refresh()) |_| {
            try w.print("ok {d}.{d}.{d}.{d}", .{ u.root.version, u.timestamp.version, u.snapshot.version, u.targets.version });
            for (o.get("find").?.array.items) |p| {
                if (u.find(p.string)) |t| try w.print(" {d}", .{t.length}) else |e| try w.print(" {t}", .{e});
            }
        } else |e| try w.print("no {t}", .{e});
        try w.writeAll("\n");
        try w.flush();
    }
}
