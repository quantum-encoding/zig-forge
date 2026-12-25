//! A LUKS2 volume: find a good header copy, try passphrases, describe the data segment.
const std = @import("std");
const Allocator = std.mem.Allocator;
const header = @import("header.zig");
const metadata = @import("metadata.zig");
const kdf = @import("kdf.zig");
const af = @import("af.zig");
const xts = @import("xts.zig");
const secret = @import("secret.zig");
const sector = @import("sector.zig");
const Hash = @import("hash.zig").Hash;
const Storage = @import("storage.zig").Storage;
const Entropy = @import("storage.zig").Entropy;
const SecretKey = secret.SecretKey;

/// cryptsetup's limit for a key file. Interactive passphrases there stop at 512 bytes.
pub const max_passphrase = 8 * 1024 * 1024;

/// What every operation borrows from the caller.
pub const Context = struct {
    /// Holds metadata, Argon2 memory and split keys. Whatever is secret is wiped before it is
    /// freed; give an allocator over locked memory to keep it out of swap too.
    gpa: Allocator,
    /// Only used to run Argon2's lanes. `std.Io.failing` runs them in sequence.
    io: std.Io = std.Io.failing,
    limits: kdf.Limits = .{},
};

pub const OpenError = header.Error || metadata.Error || Storage.Error;

pub const UnlockError = kdf.Error || Storage.Error || error{
    /// No usable slot accepted the passphrase.
    WrongPassphrase,
    NoSuchKeyslot,
    /// The slot exists but its type, cipher, hash or KDF is not supported.
    UnsupportedKeyslot,
    UnsupportedRequirements,
    PassphraseTooLong,
};

/// The state of the two header copies.
pub const Redundancy = enum {
    both,
    /// The secondary copy is missing, damaged or older.
    primary_only,
    /// The primary copy is missing, damaged or older.
    secondary_only,
};

pub const Volume = struct {
    ctx: Context,
    storage: Storage,
    binary: header.Binary,
    doc: metadata.Document,
    redundancy: Redundancy,

    /// Read and validate the header. Never writes: a damaged copy is reported in `redundancy`.
    pub fn open(ctx: Context, storage: Storage) OpenError!Volume {
        var first = load(ctx.gpa, storage, .primary, 0) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                var second = findSecondary(ctx.gpa, storage) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    // The primary's fault says more than "nothing found further in".
                    else => return err,
                };
                errdefer second.doc.deinit();
                try checkFits(storage, &second.doc);
                return .{ .ctx = ctx, .storage = storage, .binary = second.binary, .doc = second.doc, .redundancy = .secondary_only };
            },
        };
        var second = load(ctx.gpa, storage, .secondary, first.binary.hdr_size) catch |err| switch (err) {
            error.OutOfMemory => {
                first.doc.deinit();
                return err;
            },
            else => {
                errdefer first.doc.deinit();
                try checkFits(storage, &first.doc);
                return .{ .ctx = ctx, .storage = storage, .binary = first.binary, .doc = first.doc, .redundancy = .primary_only };
            },
        };
        // The newer copy wins; equal numbers mean equal content.
        const use_second = second.binary.seqid > first.binary.seqid;
        const same = second.binary.seqid == first.binary.seqid;
        var chosen = if (use_second) second else first;
        if (use_second) first.doc.deinit() else second.doc.deinit();
        errdefer chosen.doc.deinit();
        try checkFits(storage, &chosen.doc);
        return .{
            .ctx = ctx,
            .storage = storage,
            .binary = chosen.binary,
            .doc = chosen.doc,
            .redundancy = if (same) .both else if (use_second) .secondary_only else .primary_only,
        };
    }

    pub fn deinit(v: *Volume) void {
        v.doc.deinit();
        v.* = undefined;
    }

    pub fn label(v: *const Volume) []const u8 {
        return header.text(&v.binary.label);
    }
    pub fn subsystem(v: *const Volume) []const u8 {
        return header.text(&v.binary.subsystem);
    }
    pub fn uuid(v: *const Volume) []const u8 {
        return header.text(&v.binary.uuid);
    }

    /// Find the key slot `passphrase` opens and put the volume key in `key`. With `only` null,
    /// "prefer" slots are tried first and "ignore" slots not at all, as in cryptsetup.
    /// On error `key` is wiped.
    pub fn unlock(v: *const Volume, passphrase: []const u8, only: ?u5, key: *SecretKey) UnlockError!u5 {
        key.wipe();
        errdefer key.wipe();
        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;
        if (passphrase.len > max_passphrase) return error.PassphraseTooLong;
        if (only) |id| {
            const slot = v.doc.keyslot(id) orelse return error.NoSuchKeyslot;
            try v.unlockSlot(slot, passphrase, key);
            return id;
        }
        // A slot that cannot be tried must not hide one that can; but if nothing opens, why it
        // could not be tried is the better answer than "wrong passphrase".
        var reason: UnlockError = error.WrongPassphrase;
        for ([_]metadata.Priority{ .prefer, .normal }) |priority| {
            for (v.doc.keyslots.slice()) |*slot| {
                if (slot.priority != priority) continue;
                v.unlockSlot(slot, passphrase, key) catch |err| {
                    if (err == error.Canceled) return err;
                    if (err != error.WrongPassphrase) reason = err;
                    continue;
                };
                return slot.id;
            }
        }
        return reason;
    }

    fn unlockSlot(v: *const Volume, slot: *const metadata.Keyslot, passphrase: []const u8, key: *SecretKey) UnlockError!void {
        const how = slot.unlock orelse return error.UnsupportedKeyslot;
        const digest = v.doc.digestOfKeyslot(slot.id) orelse return error.UnsupportedKeyslot;
        const check = digest.check orelse return error.UnsupportedKeyslot;

        var wiping: secret.WipingAllocator = .{ .child = v.ctx.gpa };
        const gpa = wiping.allocator();

        var derived: SecretKey = .{ .len = slot.area.key_size };
        defer derived.wipe();
        try kdf.derive(v.ctx.gpa, v.ctx.io, how.kdf, v.ctx.limits, passphrase, &how.salt, derived.bytes[0..derived.len]);

        const material = try gpa.alloc(u8, af.splitSize(slot.key_size));
        defer gpa.free(material);
        try v.storage.read(slot.area.offset, material);
        cryptArea(false, derived.slice(), material);

        key.len = slot.key_size;
        af.merge(how.af_hash, material, key.bytes[0..key.len]);
        if (!try v.matches(&check, key)) {
            key.wipe();
            return error.WrongPassphrase;
        }
    }

    /// Whether `key` is the volume key a digest describes.
    fn matches(v: *const Volume, check: *const metadata.Digest.Check, key: *const SecretKey) kdf.Error!bool {
        var computed: [64]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &computed);
        const out = computed[0..check.digest_len];
        try kdf.derive(v.ctx.gpa, v.ctx.io, .{ .pbkdf2 = .{ .hash = check.hash, .iterations = check.iterations } }, v.ctx.limits, key.slice(), check.salt[0..check.salt_len], out);
        return secret.eqlConstantTime(out, check.digest[0..check.digest_len]);
    }

    pub const LayoutError = error{
        UnsupportedRequirements,
        /// More than one segment, or one that is not plain "crypt" (integrity, OPAL, linear).
        UnsupportedSegment,
        UnsupportedCipher,
        UnsupportedSectorSize,
    };

    /// Where the data is, for `CryptDevice.init`. `offset` 0 means the header is detached and
    /// the data is on another device; `isDetached` says so.
    pub fn layout(v: *const Volume) LayoutError!sector.Layout {
        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;
        if (v.doc.segments.len != 1) return error.UnsupportedSegment;
        const s = v.doc.segments.items[0];
        if (!std.mem.eql(u8, s.type, "crypt") or s.integrity) return error.UnsupportedSegment;
        if (!std.mem.eql(u8, s.encryption, xts.SectorCipher.name)) return error.UnsupportedCipher;
        if (s.sector_size > 4096 or !std.math.isPowerOfTwo(s.sector_size)) return error.UnsupportedSectorSize;
        return .{ .offset = s.offset, .size = s.size, .iv_tweak = s.iv_tweak, .sector_size = s.sector_size };
    }

    /// A detached header must never be used with its own storage as the data device: sector 0 of
    /// the data would be the header.
    pub fn isDetached(v: *const Volume) bool {
        for (v.doc.segments.slice()) |s| if (!s.backup and s.offset == 0) return true;
        return false;
    }
};

const Loaded = struct { binary: header.Binary, doc: metadata.Document };

fn load(gpa: Allocator, storage: Storage, copy: header.Copy, offset: u64) OpenError!Loaded {
    var raw: [header.bin_size]u8 = undefined;
    try storage.read(offset, &raw);
    const binary = try header.Binary.parse(&raw, copy, offset);
    const json_area = try gpa.alloc(u8, @intCast(binary.hdr_size - header.bin_size));
    defer gpa.free(json_area);
    try storage.read(offset + header.bin_size, json_area);
    try binary.verify(&raw, json_area);
    return .{ .binary = binary, .doc = try .parse(gpa, json_area, binary.hdr_size) };
}

fn findSecondary(gpa: Allocator, storage: Storage) OpenError!Loaded {
    for (header.sizes) |offset| {
        return load(gpa, storage, .secondary, offset) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
    }
    return error.NotLuks;
}

fn checkFits(storage: Storage, doc: *const metadata.Document) OpenError!void {
    if (doc.headerEnd() > try storage.size()) return error.EndOfStorage;
}

/// Encrypt or decrypt key slot material: 512-byte sectors numbered from 0 at the area's start.
fn cryptArea(comptime encrypting: bool, key: []const u8, material: []u8) void {
    var cipher = xts.SectorCipher.init(key) catch unreachable; // validated: 32 or 64 bytes
    defer cipher.wipe();
    cipher.sectors(encrypting, 512, 0, material, material) catch unreachable; // whole sectors by splitSize
}
