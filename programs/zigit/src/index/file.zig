// .git/index — the staging area.
//
// Wire layout:
//
//   "DIRC"            4 bytes  magic
//   version           4 bytes  big-endian, we only emit/parse v2
//   entry count       4 bytes  big-endian u32
//   entries           N bytes  IndexEntry × count, sorted by path
//   extensions        ?        we drop these on read, never write any
//   trailer          20 bytes  SHA-1 over everything before it
//
// We only know about v2. v3 added a flag bit, v4 prefix-compresses
// paths — both are deferred until a real use case appears. For our
// uses (round-tripping zigit's own writes + reading git's) v2 is
// sufficient.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const entry_mod = @import("entry.zig");
const Entry = entry_mod.Entry;

pub const signature = "DIRC";
pub const version: u32 = 2;
pub const trailer_size: usize = 20;

pub const Index = struct {
    allocator: std.mem.Allocator,
    /// Sorted by path, then stage; `append` leaves that to `save`.
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    /// Holds the paths, which stay where they are while it grows.
    paths: std.heap.ArenaAllocator,

    pub fn empty(allocator: std.mem.Allocator) Index {
        return .{ .allocator = allocator, .paths = .init(allocator) };
    }

    pub fn deinit(self: *Index) void {
        self.entries.deinit(self.allocator);
        self.paths.deinit();
        self.* = undefined;
    }

    /// Put `e` in place of everything the index has at its path, the sides of a conflict
    /// included. The path is copied.
    pub fn upsert(self: *Index, e: Entry) !void {
        var copy = e;
        copy.path = try self.paths.allocator().dupe(u8, e.path);
        const at = self.range(e.path);
        try self.entries.replaceRange(self.allocator, at.start, at.end - at.start, &.{copy});
    }

    /// Take out everything the index has at `path`. False if there was nothing.
    pub fn remove(self: *Index, path: []const u8) bool {
        const at = self.range(path);
        self.entries.replaceRangeAssumeCapacity(at.start, at.end - at.start, &.{});
        return at.end > at.start;
    }

    /// Add `e` at the end, for building an index in one go. The path is copied.
    pub fn append(self: *Index, e: Entry) !void {
        var copy = e;
        copy.path = try self.paths.allocator().dupe(u8, e.path);
        try self.entries.append(self.allocator, copy);
    }

    /// Put the entries in order after `append`.
    pub fn sort(self: *Index) void {
        sortEntries(self.entries.items);
    }

    /// Whether a merge left something for the user to decide.
    pub fn unmerged(self: *const Index) bool {
        for (self.entries.items) |e| if (e.stage() != 0) return true;
        return false;
    }

    fn range(self: *const Index, path: []const u8) struct { start: usize, end: usize } {
        const items = self.entries.items;
        const start = std.sort.lowerBound(Entry, items, path, struct {
            fn order(want: []const u8, x: Entry) std.math.Order {
                return std.mem.order(u8, want, x.path);
            }
        }.order);
        var end = start;
        while (end < items.len and std.mem.eql(u8, items[end].path, path)) end += 1;
        return .{ .start = start, .end = end };
    }

    /// Load .git/index from disk, or return an empty Index if the
    /// file is missing.
    pub fn load(allocator: std.mem.Allocator, io: Io, git_dir: Dir) !Index {
        const bytes = git_dir.readFileAlloc(io, "index", allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .empty(allocator),
            else => return err,
        };
        defer allocator.free(bytes);

        return try parse(allocator, bytes);
    }

    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Index {
        if (bytes.len < 12 + trailer_size) return error.IndexTooShort;
        if (!std.mem.eql(u8, bytes[0..4], signature)) return error.BadIndexSignature;

        const ver = std.mem.readInt(u32, bytes[4..8], .big);
        if (ver != 2) return error.UnsupportedIndexVersion;

        // Verify the SHA-1 trailer over everything before it.
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(bytes[0 .. bytes.len - trailer_size]);
        var computed: [20]u8 = undefined;
        hasher.final(&computed);
        const stored = bytes[bytes.len - trailer_size ..];
        if (!std.mem.eql(u8, &computed, stored)) return error.IndexChecksumMismatch;

        const count = std.mem.readInt(u32, bytes[8..12], .big);

        var index: Index = .empty(allocator);
        errdefer index.deinit();

        var offset: usize = 12;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const got = try entry_mod.read(bytes, offset);

            try index.append(got.entry);
            offset += got.advance;
        }
        // We deliberately ignore extensions between offset and the trailer.

        sortEntries(index.entries.items);
        return index;
    }

    /// Write to .git/index atomically: build the bytes in memory,
    /// write to .git/index.tmp, rename over .git/index.
    pub fn save(self: *Index, io: Io, git_dir: Dir) !void {
        sortEntries(self.entries.items);

        var allocating: std.Io.Writer.Allocating = try .initCapacity(
            self.allocator,
            12 + self.entries.items.len * 80 + trailer_size,
        );
        defer allocating.deinit();

        const w = &allocating.writer;
        try w.writeAll(signature);
        try w.writeInt(u32, version, .big);
        try w.writeInt(u32, @intCast(self.entries.items.len), .big);

        for (self.entries.items) |e| {
            try entry_mod.write(e, w);
        }

        // Append SHA-1 trailer over everything written so far.
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(allocating.written());
        var sha: [20]u8 = undefined;
        hasher.final(&sha);
        try w.writeAll(&sha);

        try git_dir.writeFile(io, .{ .sub_path = "index.tmp", .data = allocating.written() });
        try git_dir.rename("index.tmp", git_dir, "index", io);
    }
};

fn sortEntries(entries: []Entry) void {
    std.mem.sort(Entry, entries, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return switch (std.mem.order(u8, a.path, b.path)) {
                .lt => true,
                .gt => false,
                .eq => a.stage() < b.stage(),
            };
        }
    }.lt);
}

const testing = std.testing;

test "round-trip an empty index in memory" {
    var idx: Index = .empty(testing.allocator);
    defer idx.deinit();

    var allocating: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer allocating.deinit();
    const w = &allocating.writer;
    try w.writeAll(signature);
    try w.writeInt(u32, version, .big);
    try w.writeInt(u32, 0, .big);
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(allocating.written());
    var sha: [20]u8 = undefined;
    hasher.final(&sha);
    try w.writeAll(&sha);

    var parsed = try Index.parse(testing.allocator, allocating.written());
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.entries.items.len);
}

test "upsert inserts then replaces" {
    var idx: Index = .empty(testing.allocator);
    defer idx.deinit();

    var oid_a: @import("../object/oid.zig").Oid = undefined;
    @memset(&oid_a.bytes, 0xAA);
    var oid_b = oid_a;
    @memset(&oid_b.bytes, 0xBB);

    try idx.upsert(.{
        .ctime_s = 1, .ctime_ns = 0, .mtime_s = 1, .mtime_ns = 0,
        .dev = 0, .ino = 0, .mode = @intFromEnum(entry_mod.Mode.regular),
        .uid = 0, .gid = 0, .file_size = 5, .oid = oid_a,
        .flags = @intCast("foo".len), .path = "foo",
    });
    try testing.expectEqual(@as(usize, 1), idx.entries.items.len);

    try idx.upsert(.{
        .ctime_s = 2, .ctime_ns = 0, .mtime_s = 2, .mtime_ns = 0,
        .dev = 0, .ino = 0, .mode = @intFromEnum(entry_mod.Mode.regular),
        .uid = 0, .gid = 0, .file_size = 7, .oid = oid_b,
        .flags = @intCast("foo".len), .path = "foo",
    });
    try testing.expectEqual(@as(usize, 1), idx.entries.items.len);
    try testing.expectEqual(@as(u32, 7), idx.entries.items[0].file_size);
    try testing.expect(std.mem.eql(u8, &oid_b.bytes, &idx.entries.items[0].oid.bytes));
}

test "paths stay right while the index grows, and an entry takes the place of a conflict" {
    var idx: Index = .empty(testing.allocator);
    defer idx.deinit();
    const oid: @import("../object/oid.zig").Oid = .{ .bytes = @splat(1) };
    var buf: [32]u8 = undefined;
    for (0..2000) |i| try idx.upsert(.without(try std.fmt.bufPrint(&buf, "dir/{d:0>5}", .{(i * 7) % 2000}), 0o100644, oid, 0));
    for (idx.entries.items, 0..) |e, i| try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "dir/{d:0>5}", .{i}), e.path);

    try testing.expect(idx.remove("dir/00005"));
    try testing.expect(!idx.remove("dir/00005"));
    for ([_]u2{ 3, 1, 2 }) |stage| try idx.append(.without("dir/00005", 0o100644, oid, stage));
    sortEntries(idx.entries.items);
    try testing.expect(idx.unmerged());
    try testing.expectEqual(1, idx.entries.items[5].stage());
    try testing.expectEqual(3, idx.entries.items[7].stage());
    try idx.upsert(.without("dir/00005", 0o100644, oid, 0));
    try testing.expect(!idx.unmerged());
    try testing.expectEqual(2000, idx.entries.items.len);
}
