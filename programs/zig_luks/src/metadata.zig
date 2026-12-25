//! The LUKS2 JSON metadata: parse it with hard bounds, validate it, and give a typed view.
//!
//! The parsed tree is kept next to the typed view, so that an update writes back every field it
//! does not understand (tokens, flags, labels of future versions) unchanged.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Hash = @import("hash.zig").Hash;
const Kdf = @import("kdf.zig").Kdf;
const header = @import("header.zig");
const af = @import("af.zig");
const xts = @import("xts.zig");

pub const max_keyslots = 32;
pub const max_segments = 32;
pub const max_digests = 32;
pub const max_keyslots_area = 128 * 1024 * 1024;
pub const salt_size = 32;

/// Bounds on the JSON text beyond its size: real headers nest 5 deep and hold a few hundred
/// tokens. They keep a 4 MiB hostile header from turning into gigabytes of tree or deep recursion.
const max_depth = 32;
const max_json_tokens = 1 << 16;

pub const Error = error{ InvalidMetadata, OutOfMemory };

pub const Priority = enum(u2) { ignore = 0, normal = 1, prefer = 2 };

pub const Area = struct {
    offset: u64,
    size: u64,
    key_size: u32 = 0,
    /// Null when the cipher is one this library does not have.
    cipher_ok: bool = false,
    encryption: []const u8 = "",
};

pub const Keyslot = struct {
    id: u5,
    type: []const u8,
    key_size: u32,
    priority: Priority,
    area: Area,
    /// Set for slots this library can use; null when the slot's type, KDF, hash or cipher is
    /// unknown here. Such slots are listed and preserved, never tried.
    unlock: ?Unlock,

    pub const Unlock = struct { af_hash: Hash, kdf: Kdf, salt: [salt_size]u8 };
};

pub const Digest = struct {
    id: u5,
    keyslots: u32,
    segments: u32,
    /// Null when the type or hash is unknown here.
    check: ?Check,

    pub const Check = struct {
        hash: Hash,
        iterations: u32,
        salt: [salt_size]u8,
        digest: [64]u8,
        digest_len: u8,
    };
};

pub const Segment = struct {
    id: u5,
    type: []const u8,
    offset: u64,
    /// Null: to the end of the device ("dynamic").
    size: ?u64,
    iv_tweak: u64 = 0,
    encryption: []const u8 = "",
    sector_size: u32 = 0,
    integrity: bool = false,
    backup: bool = false,
};

fn List(comptime T: type, comptime n: usize) type {
    return struct {
        items: [n]T = undefined,
        len: usize = 0,

        pub fn slice(l: *const @This()) []const T {
            return l.items[0..l.len];
        }
        fn add(l: *@This(), item: T) error{InvalidMetadata}!void {
            if (l.len == n) return error.InvalidMetadata;
            l.items[l.len] = item;
            l.len += 1;
        }
    };
}

/// One parsed and validated header copy. Strings point into the document's arena.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    root: Value,
    hdr_size: u64,
    keyslots_size: u64,
    keyslots: List(Keyslot, max_keyslots) = .{},
    digests: List(Digest, max_digests) = .{},
    segments: List(Segment, max_segments) = .{},
    token_count: usize = 0,
    /// "mandatory" requirements. All are unknown here, so any entry forbids use and change.
    requirements: []const Value = &.{},

    /// Parse the JSON area of a header copy `hdr_size` bytes long.
    pub fn parse(gpa: Allocator, json_area: []const u8, hdr_size: u64) Error!Document {
        const end = std.mem.indexOfScalar(u8, json_area, 0) orelse return error.InvalidMetadata;
        if (!std.mem.allEqual(u8, json_area[end..], 0)) return error.InvalidMetadata;
        const json = json_area[0..end];
        if (json.len == 0 or json[0] != '{') return error.InvalidMetadata;
        try checkShape(gpa, json);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const root = std.json.parseFromSliceLeaky(Value, arena.allocator(), json, .{
            .duplicate_field_behavior = .@"error",
            .parse_numbers = false,
            .allocate = .alloc_always,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidMetadata;
        return fromTree(arena, root, hdr_size);
    }

    /// Validate a tree that lives in `arena`, taking the arena over on success only.
    fn fromTree(arena: std.heap.ArenaAllocator, root: Value, hdr_size: u64) Error!Document {
        var d: Document = .{ .arena = arena, .root = root, .hdr_size = hdr_size, .keyslots_size = 0 };
        try d.validate();
        return d;
    }

    pub fn deinit(d: *Document) void {
        d.arena.deinit();
        d.* = undefined;
    }

    /// First byte after both header copies and the key slot area.
    pub fn headerEnd(d: *const Document) u64 {
        return 2 * d.hdr_size + d.keyslots_size;
    }

    pub fn keyslot(d: *const Document, id: u5) ?*const Keyslot {
        for (d.keyslots.items[0..d.keyslots.len]) |*k| if (k.id == id) return k;
        return null;
    }

    pub fn digestOfKeyslot(d: *const Document, id: u5) ?*const Digest {
        for (d.digests.items[0..d.digests.len]) |*g| if (g.keyslots >> id & 1 == 1) return g;
        return null;
    }

    /// The digest of the key that segment 0, the data, is encrypted with. When several digests
    /// name the segment the first in the file counts, as in cryptsetup.
    pub fn dataDigest(d: *const Document) ?*const Digest {
        for (d.digests.items[0..d.digests.len]) |*g| if (g.segments & 1 == 1) return g;
        return null;
    }

    /// Whether slot `id` holds the key of the data.
    pub fn isBound(d: *const Document, id: u5) bool {
        const g = d.dataDigest() orelse return false;
        return g.keyslots >> id & 1 == 1;
    }

    /// Write the JSON text, NUL-padded, into a whole JSON area.
    pub fn render(d: *const Document, json_area: []u8) error{MetadataTooLarge}!void {
        @memset(json_area, 0);
        // The last byte stays zero: a full area without a terminator is invalid.
        var w: std.Io.Writer = .fixed(json_area[0 .. json_area.len - 1]);
        std.json.Stringify.value(d.root, .{}, &w) catch return error.MetadataTooLarge;
    }

    // ---- changes: made on a copy, validated, then written by the volume ----

    /// An independent copy with every field, known or not, to change and then commit.
    pub fn clone(d: *const Document, gpa: Allocator) (Error || error{MetadataTooLarge})!Document {
        const area = try gpa.alloc(u8, @intCast(d.hdr_size - header.bin_size));
        defer gpa.free(area);
        try d.render(area);
        return parse(gpa, area, d.hdr_size);
    }

    pub const NewKeyslot = struct {
        key_size: u32,
        area_key_size: u32,
        area_offset: u64,
        area_size: u64,
        af_hash: Hash,
        kdf: Kdf,
        salt: [salt_size]u8,
    };

    /// Add slot `id` to digest `digest_id`, or replace the slot's key material description. A
    /// replaced slot keeps its other fields (priority) and its digest.
    pub fn putKeyslot(d: *Document, id: u5, digest_id: u5, n: NewKeyslot) Error!void {
        const a = d.arena.allocator();
        const slots = &d.root.object.getPtr("keyslots").?.object;
        const name = try std.fmt.allocPrint(a, "{d}", .{id});
        const gop = try slots.getOrPut(a, name);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .object = .empty };
            const digest = d.root.object.getPtr("digests").?.object.getPtr(try std.fmt.allocPrint(a, "{d}", .{digest_id})) orelse return error.InvalidMetadata;
            // A new list, because a parsed array still names the allocator it was parsed with.
            const refs = &digest.object.getPtr("keyslots").?.array;
            const grown = try a.alloc(Value, refs.items.len + 1);
            @memcpy(grown[0..refs.items.len], refs.items);
            grown[refs.items.len] = .{ .string = name };
            refs.items = grown;
            refs.capacity = grown.len;
        }
        const slot = &gop.value_ptr.object;
        try slot.put(a, "type", .{ .string = "luks2" });
        try slot.put(a, "key_size", try number(a, n.key_size));
        try slot.put(a, "af", try tree(a, &.{
            .{ "type", .{ .string = "luks1" } },
            .{ "stripes", try number(a, af.stripes) },
            .{ "hash", .{ .string = n.af_hash.name() } },
        }));
        try slot.put(a, "area", try tree(a, &.{
            .{ "type", .{ .string = "raw" } },
            .{ "offset", try decimalString(a, n.area_offset) },
            .{ "size", try decimalString(a, n.area_size) },
            .{ "encryption", .{ .string = xts.SectorCipher.name } },
            .{ "key_size", try number(a, n.area_key_size) },
        }));
        const salt = try base64(a, &n.salt);
        try slot.put(a, "kdf", switch (n.kdf) {
            .pbkdf2 => |p| try tree(a, &.{
                .{ "type", .{ .string = "pbkdf2" } },
                .{ "hash", .{ .string = p.hash.name() } },
                .{ "iterations", try number(a, p.iterations) },
                .{ "salt", salt },
            }),
            .argon2 => |p| try tree(a, &.{
                .{ "type", .{ .string = @tagName(p.variant) } },
                .{ "time", try number(a, p.time) },
                .{ "memory", try number(a, p.memory_kib) },
                .{ "cpus", try number(a, p.lanes) },
                .{ "salt", salt },
            }),
        });
        try d.refresh();
    }

    /// Remove slot `id` and every reference to it from digests and tokens. The tokens stay.
    pub fn removeKeyslot(d: *Document, id: u5) Error!void {
        const name = try std.fmt.allocPrint(d.arena.allocator(), "{d}", .{id});
        _ = d.root.object.getPtr("keyslots").?.object.orderedRemove(name);
        for ([_][]const u8{ "digests", "tokens" }) |section| {
            for (d.root.object.getPtr(section).?.object.values()) |*v| {
                const refs = &v.object.getPtr("keyslots").?.array;
                var i: usize = 0;
                while (i < refs.items.len) {
                    if (std.mem.eql(u8, refs.items[i].string, name)) _ = refs.orderedRemove(i) else i += 1;
                }
            }
        }
        try d.refresh();
    }

    pub const NewVolume = struct {
        hdr_size: u64,
        keyslots_size: u64,
        data_offset: u64,
        sector_size: u32,
        digest_hash: Hash,
        digest_iterations: u32,
        digest_salt: [salt_size]u8,
        digest: []const u8,
    };

    /// Metadata with one data segment, one digest and no key slot yet.
    pub fn create(gpa: Allocator, n: NewVolume) Error!Document {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const none: Value = .{ .array = .init(a) };
        var segment_refs: std.json.Array = .init(a);
        try segment_refs.append(.{ .string = "0" });
        const root = try tree(a, &.{
            .{ "keyslots", .{ .object = .empty } },
            .{ "tokens", .{ .object = .empty } },
            .{ "segments", try tree(a, &.{.{ "0", try tree(a, &.{
                .{ "type", .{ .string = "crypt" } },
                .{ "offset", try decimalString(a, n.data_offset) },
                .{ "size", .{ .string = "dynamic" } },
                .{ "iv_tweak", .{ .string = "0" } },
                .{ "encryption", .{ .string = xts.SectorCipher.name } },
                .{ "sector_size", try number(a, n.sector_size) },
            }) }}) },
            .{ "digests", try tree(a, &.{.{ "0", try tree(a, &.{
                .{ "type", .{ .string = "pbkdf2" } },
                .{ "keyslots", none },
                .{ "segments", .{ .array = segment_refs } },
                .{ "hash", .{ .string = n.digest_hash.name() } },
                .{ "iterations", try number(a, n.digest_iterations) },
                .{ "salt", try base64(a, &n.digest_salt) },
                .{ "digest", try base64(a, n.digest) },
            }) }}) },
            .{ "config", try tree(a, &.{
                .{ "json_size", try decimalString(a, n.hdr_size - header.bin_size) },
                .{ "keyslots_size", try decimalString(a, n.keyslots_size) },
            }) },
        });
        return fromTree(arena, root, n.hdr_size);
    }

    /// Rebuild the typed view from the tree, applying every check a header from disk gets.
    fn refresh(d: *Document) Error!void {
        d.keyslots = .{};
        d.digests = .{};
        d.segments = .{};
        d.requirements = &.{};
        try d.validate();
    }

    /// The first gap of `size` bytes in the key slot area, 4096-aligned.
    pub fn findArea(d: *const Document, size: u64) error{NoSpaceForKeyslot}!u64 {
        var at = 2 * d.hdr_size;
        search: while (at <= d.headerEnd() and size <= d.headerEnd() - at) {
            for (d.keyslots.slice()) |k| {
                const end = k.area.offset + k.area.size;
                if (at < end and k.area.offset < at + size) {
                    at = std.mem.alignForward(u64, end, 4096);
                    continue :search;
                }
            }
            return at;
        }
        return error.NoSpaceForKeyslot;
    }

    pub fn freeKeyslotId(d: *const Document) error{NoFreeKeyslot}!u5 {
        for (0..max_keyslots) |i| if (d.keyslot(@intCast(i)) == null) return @intCast(i);
        return error.NoFreeKeyslot;
    }

    // ---- validation ----

    fn validate(d: *Document) Error!void {
        const root = d.root.object;
        const config = try object(root, "config");
        const keyslots = try object(root, "keyslots");
        const tokens = try object(root, "tokens");
        const digests = try object(root, "digests");
        const segments = try object(root, "segments");

        try d.validateRequirements(config);
        try d.validateConfig(config);

        for (keyslots.keys(), keyslots.values()) |key, v| try d.keyslots.add(try parseKeyslot(try index(key), try asObject(v)));

        // `index` leaves no more than 32 names.
        for (tokens.keys(), tokens.values()) |key, v| {
            _ = try index(key);
            const t = try asObject(v);
            _ = try string(t, "type");
            _ = try references(t, "keyslots", keyslots);
        }
        d.token_count = tokens.count();

        for (digests.keys(), digests.values()) |key, v| try d.digests.add(try parseDigest(try index(key), try asObject(v), keyslots, segments));
        for (segments.keys(), segments.values()) |key, v| try d.segments.add(try parseSegment(try index(key), try asObject(v)));

        try d.validateAreas();
        try d.validateSegments();

        // Every key slot belongs to exactly one digest: with none its key could not be checked,
        // with two it would be ambiguous which volume key it holds.
        for (d.keyslots.slice()) |k| {
            var owners: usize = 0;
            for (d.digests.slice()) |g| owners += g.keyslots >> k.id & 1;
            if (owners != 1) return error.InvalidMetadata;
        }
    }

    fn validateRequirements(d: *Document, config: std.json.ObjectMap) Error!void {
        const v = config.get("requirements") orelse return;
        const mandatory = (try asObject(v)).get("mandatory") orelse return;
        const items = try asArray(mandatory);
        for (items) |i| if (i != .string) return error.InvalidMetadata;
        d.requirements = items;
    }

    fn validateConfig(d: *Document, config: std.json.ObjectMap) Error!void {
        if (try decimal(config, "json_size") != d.hdr_size - header.bin_size) return error.InvalidMetadata;
        d.keyslots_size = try decimal(config, "keyslots_size");
        if (d.keyslots_size > max_keyslots_area or d.keyslots_size % 4096 != 0) return error.InvalidMetadata;
        if (config.get("flags")) |f| for (try asArray(f)) |i| if (i != .string) return error.InvalidMetadata;
    }

    fn validateAreas(d: *const Document) Error!void {
        const all = d.keyslots.slice();
        for (all, 0..) |k, i| {
            const a = k.area;
            const end = std.math.add(u64, a.offset, a.size) catch return error.InvalidMetadata;
            // Key material is read and written in whole 512-byte sectors.
            if (a.offset % 512 != 0 or a.size % 512 != 0) return error.InvalidMetadata;
            if (a.size == 0 or a.offset < 2 * d.hdr_size or end > d.headerEnd()) return error.InvalidMetadata;
            // Ends cannot overflow for earlier entries: they passed the check above.
            for (all[0..i]) |o| if (a.offset < o.area.offset + o.area.size and o.area.offset < end) return error.InvalidMetadata;
        }
    }

    fn validateSegments(d: *const Document) Error!void {
        const all = d.segments.slice();
        // Keys run 0..n-1 with every backup segment after every regular one.
        var regular: usize = 0;
        for (all) |s| {
            if (s.id >= all.len) return error.InvalidMetadata;
            if (!s.backup) regular += 1;
        }
        if (regular == 0) return error.InvalidMetadata;
        var minimum: u64 = std.math.maxInt(u64);
        for (all) |s| {
            if (s.backup != (s.id >= regular)) return error.InvalidMetadata;
            if (std.mem.eql(u8, s.type, "crypt")) {
                var owners: usize = 0;
                for (d.digests.slice()) |g| owners += g.segments >> s.id & 1;
                if (owners == 0) return error.InvalidMetadata;
            }
            if (s.backup) continue;
            minimum = @min(minimum, s.offset);
            if (s.size == null and s.id != regular - 1) return error.InvalidMetadata;
            // cryptsetup loads a segment that runs past 2^64, and so does this; `CryptDevice` then
            // refuses it because no device is that large.
            const end = if (s.size) |n| s.offset +| n else std.math.maxInt(u64);
            for (all) |o| {
                if (o.id == s.id or o.backup) continue;
                if (o.offset >= s.offset and o.offset < end) return error.InvalidMetadata;
            }
        }
        // Offset 0 means a detached header; otherwise the data starts after the header.
        if (minimum != 0 and minimum < d.headerEnd()) return error.InvalidMetadata;
    }
};

/// Walk the tokens once, before any tree is built, to bound depth and count.
fn checkShape(gpa: Allocator, json: []const u8) Error!void {
    var scanner: std.json.Scanner = .initCompleteInput(gpa, json);
    defer scanner.deinit();
    var depth: usize = 0;
    var tokens: usize = 0;
    while (true) {
        const token = scanner.next() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidMetadata;
        tokens += 1;
        if (tokens > max_json_tokens) return error.InvalidMetadata;
        switch (token) {
            .object_begin, .array_begin => {
                depth += 1;
                if (depth > max_depth) return error.InvalidMetadata;
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => return,
            else => {},
        }
    }
}

// ---- building trees; everything lives in the document's arena ----

fn number(a: Allocator, n: u32) Allocator.Error!Value {
    return .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{n}) };
}
fn decimalString(a: Allocator, n: u64) Allocator.Error!Value {
    return .{ .string = try std.fmt.allocPrint(a, "{d}", .{n}) };
}
fn base64(a: Allocator, bytes: []const u8) Allocator.Error!Value {
    const encoder = std.base64.standard.Encoder;
    return .{ .string = encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes) };
}
const Field = struct { []const u8, Value };
fn tree(a: Allocator, fields: []const Field) Allocator.Error!Value {
    var o: std.json.ObjectMap = .empty;
    for (fields) |f| try o.put(a, f[0], f[1]);
    return .{ .object = o };
}

// ---- field access: every one of these fails closed ----

fn asObject(v: Value) error{InvalidMetadata}!std.json.ObjectMap {
    return if (v == .object) v.object else error.InvalidMetadata;
}
fn asArray(v: Value) error{InvalidMetadata}![]const Value {
    return if (v == .array) v.array.items else error.InvalidMetadata;
}
fn object(o: std.json.ObjectMap, name: []const u8) error{InvalidMetadata}!std.json.ObjectMap {
    return asObject(o.get(name) orelse return error.InvalidMetadata);
}
/// No field of LUKS2 may be an empty string.
fn string(o: std.json.ObjectMap, name: []const u8) error{InvalidMetadata}![]const u8 {
    const v = o.get(name) orelse return error.InvalidMetadata;
    return if (v == .string and v.string.len != 0) v.string else error.InvalidMetadata;
}
fn digits(comptime T: type, s: []const u8) error{InvalidMetadata}!T {
    // parseInt alone would take "+1" and "1_0".
    if (s.len == 0) return error.InvalidMetadata;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidMetadata;
    return std.fmt.parseInt(T, s, 10) catch error.InvalidMetadata;
}
/// A 64-bit value, which LUKS2 stores as a decimal string.
fn decimal(o: std.json.ObjectMap, name: []const u8) error{InvalidMetadata}!u64 {
    return digits(u64, try string(o, name));
}
/// A 32-bit value, which LUKS2 stores as a JSON integer.
fn integer(o: std.json.ObjectMap, name: []const u8) error{InvalidMetadata}!u32 {
    const v = o.get(name) orelse return error.InvalidMetadata;
    return if (v == .number_string) digits(u32, v.number_string) else error.InvalidMetadata;
}
fn index(key: []const u8) error{InvalidMetadata}!u5 {
    const n = try digits(u5, key);
    // "0" and "00" would be two names for one slot.
    if (key.len > 1 and key[0] == '0') return error.InvalidMetadata;
    return n;
}

/// An array of names of members of `target`, as a bit set.
fn references(o: std.json.ObjectMap, name: []const u8, target: std.json.ObjectMap) error{InvalidMetadata}!u32 {
    var set: u32 = 0;
    for (try asArray(o.get(name) orelse return error.InvalidMetadata)) |v| {
        if (v != .string or !target.contains(v.string)) return error.InvalidMetadata;
        set |= @as(u32, 1) << try index(v.string);
    }
    return set;
}

fn decodeBase64(text: []const u8, out: *[64]u8) error{InvalidMetadata}!u8 {
    const decoder = std.base64.standard.Decoder;
    const n = decoder.calcSizeForSlice(text) catch return error.InvalidMetadata;
    if (n > out.len) return error.InvalidMetadata;
    decoder.decode(out[0..n], text) catch return error.InvalidMetadata;
    return @intCast(n);
}

fn parseKeyslot(id: u5, o: std.json.ObjectMap) error{InvalidMetadata}!Keyslot {
    const area = try object(o, "area");
    _ = try string(area, "type");
    var k: Keyslot = .{
        .id = id,
        .type = try string(o, "type"),
        .key_size = try integer(o, "key_size"),
        .priority = .normal,
        .area = .{ .offset = try decimal(area, "offset"), .size = try decimal(area, "size") },
        .unlock = null,
    };
    if (o.get("priority") != null) {
        const p = try integer(o, "priority");
        if (p > 2) return error.InvalidMetadata;
        k.priority = @fromBackingInt(@intCast(p));
    }
    if (!std.mem.eql(u8, k.type, "luks2")) return k;

    if (!std.mem.eql(u8, try string(area, "type"), "raw")) return error.InvalidMetadata;
    k.area.encryption = try string(area, "encryption");
    k.area.key_size = try integer(area, "key_size");
    k.area.cipher_ok = std.mem.eql(u8, k.area.encryption, xts.SectorCipher.name) and validKeySize(k.area.key_size);

    const split = try object(o, "af");
    if (!std.mem.eql(u8, try string(split, "type"), "luks1")) return error.InvalidMetadata;
    const af_hash = Hash.parse(try string(split, "hash"));
    const stripes = try integer(split, "stripes");

    const kdf = try object(o, "kdf");
    const kind = try string(kdf, "type");
    var salt: [64]u8 = undefined;
    const salt_len = try decodeBase64(try string(kdf, "salt"), &salt);
    const params: ?Kdf = if (std.mem.eql(u8, kind, "pbkdf2")) blk: {
        const hash = Hash.parse(try string(kdf, "hash"));
        const iterations = try integer(kdf, "iterations");
        break :blk if (hash) |h| .{ .pbkdf2 = .{ .hash = h, .iterations = iterations } } else null;
    } else if (std.meta.stringToEnum(Kdf.Variant, kind)) |variant| .{ .argon2 = .{
        .variant = variant,
        .time = try integer(kdf, "time"),
        .memory_kib = try integer(kdf, "memory"),
        .lanes = try integer(kdf, "cpus"),
    } } else null;

    // From here on nothing is malformed; it is usable or it is not.
    if (af_hash == null or params == null or !k.area.cipher_ok or !validKeySize(k.key_size)) return k;
    if (stripes != af.stripes or salt_len != salt_size) return k;
    if (af.splitSize(k.key_size) > k.area.size) return error.InvalidMetadata;
    k.unlock = .{ .af_hash = af_hash.?, .kdf = params.?, .salt = salt[0..salt_size].* };
    return k;
}

fn validKeySize(n: u32) bool {
    return n == 32 or n == 64;
}

fn parseDigest(id: u5, o: std.json.ObjectMap, keyslots: std.json.ObjectMap, segments: std.json.ObjectMap) error{InvalidMetadata}!Digest {
    var g: Digest = .{
        .id = id,
        .keyslots = try references(o, "keyslots", keyslots),
        .segments = try references(o, "segments", segments),
        .check = null,
    };
    if (!std.mem.eql(u8, try string(o, "type"), "pbkdf2")) return g;
    const hash = Hash.parse(try string(o, "hash"));
    var c: Digest.Check = undefined;
    c.iterations = try integer(o, "iterations");
    var salt: [64]u8 = undefined;
    if (try decodeBase64(try string(o, "salt"), &salt) != salt_size) return error.InvalidMetadata;
    c.salt = salt[0..salt_size].*;
    c.digest_len = try decodeBase64(try string(o, "digest"), &c.digest);
    c.hash = hash orelse return g;
    // A short digest would accept wrong keys. 20 bytes is what a converted LUKS1 header has.
    if (c.digest_len != 20 and c.digest_len != c.hash.digestLength()) return error.InvalidMetadata;
    g.check = c;
    return g;
}

fn parseSegment(id: u5, o: std.json.ObjectMap) error{InvalidMetadata}!Segment {
    var s: Segment = .{
        .id = id,
        .type = try string(o, "type"),
        .offset = try decimal(o, "offset"),
        .size = null,
    };
    if (!std.mem.eql(u8, try string(o, "size"), "dynamic")) {
        s.size = try decimal(o, "size");
        if (s.size.? == 0 or s.size.? % 512 != 0) return error.InvalidMetadata;
    }
    if (s.offset % 512 != 0) return error.InvalidMetadata;
    if (o.get("flags")) |f| for (try asArray(f)) |i| {
        if (i != .string) return error.InvalidMetadata;
        if (std.mem.startsWith(u8, i.string, "backup-")) s.backup = true;
    };
    if (std.mem.eql(u8, s.type, "crypt")) {
        s.iv_tweak = try decimal(o, "iv_tweak");
        s.encryption = try string(o, "encryption");
        s.sector_size = try integer(o, "sector_size");
        if (s.sector_size == 0 or s.sector_size % 512 != 0) return error.InvalidMetadata;
        if (s.size) |n| if (n % s.sector_size != 0) return error.InvalidMetadata;
        if (o.get("integrity")) |i| {
            _ = try asObject(i);
            s.integrity = true;
        }
    }
    return s;
}
