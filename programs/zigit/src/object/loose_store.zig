// Loose-object store rooted at .git/objects/.
//
//   .git/objects/ab/cdef0123...    ← oid hex split: first 2 chars =
//                                     directory, remaining 38 = filename
//   contents = zlib(  "<kind> <size>\x00" || payload  )
//
// Read path: read file → zlib-inflate → check SHA-1 against the oid →
// split header at \x00 → parse "<kind> <size>" → return payload bytes
// (caller-owned).
//
// Write path: build header in front of payload → SHA-1 → zlib-deflate
// in memory → write to a temp file in the same directory and rename
// into place (atomic on every sane filesystem). Writing is a no-op
// if the file already exists — git is content-addressed, the bytes
// are the same.

const std = @import("std");
const zig_inflate = @import("zig_inflate");
const Io = std.Io;
const Dir = Io.Dir;
const oid_mod = @import("oid.zig");
const kind_mod = @import("kind.zig");
const pack_store = @import("../pack/store.zig");
const Oid = oid_mod.Oid;
const OidPrefix = oid_mod.OidPrefix;
const Kind = kind_mod.Kind;
const PackStore = pack_store.PackStore;

pub const LoadedObject = struct {
    kind: Kind,
    payload: []u8,

    pub fn deinit(self: *LoadedObject, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
        self.* = undefined;
    }
};

/// Largest object read from a loose file, whose inflated size nothing states
/// before it is inflated.
const max_loose_object = 4 * 1024 * 1024 * 1024;

pub const DecodeError = error{ OutOfMemory, CorruptObject, ObjectTooLarge, MalformedObject, UnknownKind, SizeMismatch };

/// Parse the contents of the loose file named `oid`. The object must hash to
/// its name, so damage to the file is an error whatever part it hits.
pub fn decode(allocator: std.mem.Allocator, compressed: []const u8, oid: Oid) DecodeError!LoadedObject {
    const bytes = zig_inflate.decodeAlloc(allocator, compressed, .zlib, max_loose_object) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.ObjectTooLarge,
        else => error.CorruptObject,
    };
    defer allocator.free(bytes);

    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    if (!std.mem.eql(u8, &digest, &oid.bytes)) return error.CorruptObject;

    // "<kind> <size>\x00" || payload
    const nul = std.mem.indexOfScalar(u8, bytes, 0) orelse return error.MalformedObject;
    const header = bytes[0..nul];
    const space = std.mem.indexOfScalar(u8, header, ' ') orelse return error.MalformedObject;
    const kind = Kind.parse(header[0..space]) orelse return error.UnknownKind;
    const size = std.fmt.parseInt(usize, header[space + 1 ..], 10) catch return error.MalformedObject;
    const payload = bytes[nul + 1 ..];
    if (payload.len != size) return error.SizeMismatch;
    return .{ .kind = kind, .payload = try allocator.dupe(u8, payload) };
}

pub const LooseStore = struct {
    /// Owned by the caller (Repository); we just borrow the handle.
    objects_dir: Dir,
    io: Io,
    /// Optional fallback for read-only lookups when an object isn't
    /// in the loose store. Owned by the Repository — we just hold a
    /// pointer. Writes always go to loose; we don't pack-write yet.
    packs: ?*PackStore = null,

    pub fn init(objects_dir: Dir, io: Io) LooseStore {
        return .{ .objects_dir = objects_dir, .io = io };
    }

    pub fn initWithPacks(objects_dir: Dir, io: Io, packs: *PackStore) LooseStore {
        return .{ .objects_dir = objects_dir, .io = io, .packs = packs };
    }

    pub fn write(self: *LooseStore, allocator: std.mem.Allocator, kind: Kind, payload: []const u8, oid: Oid) !void {
        var hex: [40]u8 = undefined;
        oid.toHex(&hex);

        // Make sure ab/ exists.
        try self.objects_dir.createDirPath(self.io, hex[0..2]);

        // Skip if it's already there — content-addressed, byte-identical.
        var path_buf: [50]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });

        if (self.objects_dir.access(self.io, path, .{})) {
            return; // already stored
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // Build the framed header.
        var header_buf: [32]u8 = undefined;
        const header = try std.fmt.bufPrint(
            &header_buf,
            "{s} {d}\x00",
            .{ kind.name(), payload.len },
        );

        // zlib-deflate (header || payload) into memory. Compress requires
        // at least 8 bytes of buffer capacity at init time.
        var compressed: std.Io.Writer.Allocating = try .initCapacity(allocator, 64);
        defer compressed.deinit();

        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var compress = try std.compress.flate.Compress.init(
            &compressed.writer,
            &window,
            .zlib,
            .default,
        );
        try compress.writer.writeAll(header);
        try compress.writer.writeAll(payload);
        try compress.finish();

        const compressed_bytes = compressed.written();

        // Atomic rename: write into ab/.tmp.<rand>, then rename to final name.
        var rand_bytes: [8]u8 = undefined;
        self.io.random(&rand_bytes);
        const rand_suffix = std.mem.readInt(u64, &rand_bytes, .little);
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = try std.fmt.bufPrint(
            &tmp_name_buf,
            "{s}/.tmp.{x}",
            .{ hex[0..2], rand_suffix },
        );

        try self.objects_dir.writeFile(self.io, .{ .sub_path = tmp_name, .data = compressed_bytes });
        try self.objects_dir.rename(tmp_name, self.objects_dir, path, self.io);
    }

    pub fn read(self: *LooseStore, allocator: std.mem.Allocator, oid: Oid) !LoadedObject {
        var hex: [40]u8 = undefined;
        oid.toHex(&hex);

        var path_buf: [50]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });

        // Read entire compressed file (loose objects are individually small).
        const compressed = self.objects_dir.readFileAlloc(
            self.io,
            path,
            allocator,
            .unlimited,
        ) catch |err| switch (err) {
            error.FileNotFound => {
                // Loose miss → consult packs if we have any.
                if (self.packs) |ps| {
                    if (try ps.read(allocator, oid)) |loaded| return loaded;
                }
                return error.ObjectNotFound;
            },
            else => return err,
        };
        defer allocator.free(compressed);

        return decode(allocator, compressed, oid);
    }

    /// Resolve a 4-40 char hex prefix to a single Oid.
    /// Errors if zero or more than one object matches across loose
    /// objects + packs (when packs are wired in).
    pub fn resolvePrefix(self: *LooseStore, hex: []const u8) !Oid {
        const prefix = try OidPrefix.fromHex(hex);

        if (hex.len == 40) return Oid.fromHex(hex);

        var found: ?Oid = null;

        var subdir_name: [2]u8 = undefined;
        std.mem.copyForwards(u8, &subdir_name, hex[0..2]);

        // Loose lookup — open ab/ if it exists, scan its filenames.
        if (self.objects_dir.openDir(self.io, &subdir_name, .{ .iterate = true })) |subdir_open| {
            var subdir = subdir_open;
            defer subdir.close(self.io);

            var it = subdir.iterate();
            while (try it.next(self.io)) |entry| {
                if (entry.kind != .file) continue;
                if (entry.name.len != 38) continue;

                var full_hex: [40]u8 = undefined;
                std.mem.copyForwards(u8, full_hex[0..2], &subdir_name);
                std.mem.copyForwards(u8, full_hex[2..], entry.name);

                const candidate = Oid.fromHex(&full_hex) catch continue;
                if (!prefix.matches(candidate)) continue;

                if (found) |prev| {
                    if (!prev.eql(candidate)) return error.AmbiguousOidPrefix;
                } else {
                    found = candidate;
                }
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // Pack lookup — every pack contributes its own matches.
        if (self.packs) |ps| {
            var ambiguous = false;
            if (ps.matchPrefix(prefix, &ambiguous)) |hit| {
                if (ambiguous) return error.AmbiguousOidPrefix;
                if (found) |prev| {
                    if (!prev.eql(hit)) return error.AmbiguousOidPrefix;
                } else {
                    found = hit;
                }
            }
        }

        return found orelse error.ObjectNotFound;
    }
};

const testing = std.testing;

test "round-trip a blob via tmp loose store" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = LooseStore.init(tmp.dir, io);

    const payload = "hello, zigit\n";
    const oid = try computeOid(.blob, payload);
    try store.write(allocator, .blob, payload, oid);

    var loaded = try store.read(allocator, oid);
    defer loaded.deinit(allocator);

    try testing.expectEqual(Kind.blob, loaded.kind);
    try testing.expectEqualStrings(payload, loaded.payload);
}

test "a damaged loose object is an error, whichever byte is damaged" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = LooseStore.init(tmp.dir, testing.io);
    const oid = try computeOid(.blob, "pay alice 100\n");
    try store.write(allocator, .blob, "pay alice 100\n", oid);
    var hex: [40]u8 = undefined;
    oid.toHex(&hex);
    var path_buf: [50]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });
    const good = try tmp.dir.readFileAlloc(testing.io, path, allocator, .unlimited);
    defer allocator.free(good);
    const bad = try allocator.dupe(u8, good);
    defer allocator.free(bad);

    for (0..good.len) |i| {
        @memcpy(bad, good);
        bad[i] ^= 0x01;
        if (decode(allocator, bad, oid)) |loaded| {
            var l = loaded;
            defer l.deinit(allocator);
            try testing.expectEqualStrings("pay alice 100\n", l.payload);
        } else |_| {}
        try testing.expectError(error.CorruptObject, decode(allocator, good[0..i], oid));
    }
    bad[bad.len - 1] = good[good.len - 1] ^ 0x01;
    @memcpy(bad[0 .. bad.len - 1], good[0 .. good.len - 1]);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bad });
    try testing.expectError(error.CorruptObject, store.read(allocator, oid));

    // A whole, valid object under another object's name.
    const other = try computeOid(.blob, "other\n");
    try testing.expectError(error.CorruptObject, decode(allocator, good, other));
}

test "write is a no-op on duplicate oid" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = LooseStore.init(tmp.dir, io);
    const payload = "double tap\n";
    const oid = try computeOid(.blob, payload);

    try store.write(allocator, .blob, payload, oid);
    try store.write(allocator, .blob, payload, oid);

    var loaded = try store.read(allocator, oid);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings(payload, loaded.payload);
}

test "resolvePrefix unique hit" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = LooseStore.init(tmp.dir, io);
    const oid = try computeOid(.blob, "abc");
    try store.write(allocator, .blob, "abc", oid);

    var hex: [40]u8 = undefined;
    oid.toHex(&hex);

    const resolved = try store.resolvePrefix(hex[0..6]);
    try testing.expect(resolved.eql(oid));
}

test "resolvePrefix miss returns ObjectNotFound" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = LooseStore.init(tmp.dir, testing.io);
    try testing.expectError(
        error.ObjectNotFound,
        store.resolvePrefix("deadbeef"),
    );
}

// External anchor: git's content-addressing is `SHA1("<kind> <len>\0" || payload)`.
// The values below are git's own published constants / `git hash-object` output
// (a third-party implementation the author did not write), so this pins the loose
// object oid to real git rather than to our own roundtrip.
test "computeOid matches real git hash-object (external anchor)" {
    // The two universal git magic constants: empty blob and empty tree.
    const empty_blob = try computeOid(.blob, "");
    var hex: [40]u8 = undefined;
    empty_blob.toHex(&hex);
    try testing.expectEqualStrings("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", &hex);

    const empty_tree = try computeOid(.tree, "");
    empty_tree.toHex(&hex);
    try testing.expectEqualStrings("4b825dc642cb6eb9a060e54bf8d69288fbee4904", &hex);

    // Non-empty blobs (`printf '%s' … | git hash-object -t blob --stdin`).
    (try computeOid(.blob, "hello")).toHex(&hex);
    try testing.expectEqualStrings("b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0", &hex);

    (try computeOid(.blob, "hello, zigit\n")).toHex(&hex);
    try testing.expectEqualStrings("2288ce5897d77ae86988aed4bef90c2a8eaa5db3", &hex);
}

// Re-defined locally to avoid a circular import with object/mod.zig.
fn computeOid(kind: Kind, payload: []const u8) !Oid {
    var hasher = std.crypto.hash.Sha1.init(.{});
    var header_buf: [32]u8 = undefined;
    const header = try std.fmt.bufPrint(
        &header_buf,
        "{s} {d}\x00",
        .{ kind.name(), payload.len },
    );
    hasher.update(header);
    hasher.update(payload);
    var bytes: [20]u8 = undefined;
    hasher.final(&bytes);
    return .{ .bytes = bytes };
}
