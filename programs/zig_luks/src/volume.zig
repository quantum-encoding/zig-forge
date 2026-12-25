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
    /// The slot holds some other key, not this volume's ("unbound" in cryptsetup). Reading or
    /// writing the data with it would only produce noise.
    UnboundKeyslot,
    UnsupportedRequirements,
    PassphraseTooLong,
};

pub const UpdateError = UnlockError || metadata.Error || Entropy.Error || error{
    /// The header on disk is not the one this volume was opened from.
    ConcurrentUpdate,
    MetadataTooLarge,
    NoSpaceForKeyslot,
    NoFreeKeyslot,
    KeyslotInUse,
    /// Removing the last slot makes the data unreadable for good.
    LastKeyslot,
    /// Costs below the floor cryptsetup enforces, or SHA-1.
    WeakKdf,
    EmptyPassphrase,
    /// The key given does not belong to this volume.
    WrongVolumeKey,
};

/// How a new key slot protects the volume key. The defaults are cryptsetup's, except that its
/// memory cost adapts to the machine and this one does not.
pub const SlotOptions = struct {
    kdf: kdf.Kdf = .{ .argon2 = .{ .time = 4, .memory_kib = 1024 * 1024, .lanes = 4 } },
    af_hash: Hash = .sha256,

    fn check(o: SlotOptions, passphrase: []const u8) UpdateError!void {
        if (passphrase.len == 0) return error.EmptyPassphrase;
        if (passphrase.len > max_passphrase) return error.PassphraseTooLong;
        if (o.af_hash == .sha1) return error.WeakKdf;
        switch (o.kdf) {
            .pbkdf2 => |p| if (p.iterations < 1000 or p.hash == .sha1) return error.WeakKdf,
            .argon2 => |a| if (a.time < 4 or a.memory_kib < 32) return error.WeakKdf,
        }
    }
};

pub const FormatError = UpdateError || error{ InvalidOptions, StorageTooSmall };

pub const FormatOptions = struct {
    slot: SlotOptions = .{},
    /// Volume key bytes: 64 for AES-256, 32 for AES-128.
    key_size: u32 = 64,
    sector_size: u32 = 4096,
    /// Size of one header copy: a power of two from 16 KiB to 4 MiB.
    metadata_size: u64 = 0x4000,
    /// Null: everything between the header copies and the data (or 16 MiB when detached).
    keyslots_size: ?u64 = null,
    /// Where the data starts. 0 makes a detached header: the data is on another device.
    data_offset: u64 = 16 * 1024 * 1024,
    label: []const u8 = "",
    subsystem: []const u8 = "",
    /// Null: a random version 4 UUID.
    uuid: ?[36]u8 = null,
};

/// The volume key is random, so its digest needs no stretching; the count only matches what
/// other implementations expect to see.
const digest_iterations = 100_000;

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
            if (!v.doc.isBound(id)) return error.UnboundKeyslot;
            try v.unlockSlot(slot, passphrase, key);
            return id;
        }
        // A slot that cannot be tried must not hide one that can; but if nothing opens, why it
        // could not be tried is the better answer than "wrong passphrase".
        var reason: UnlockError = error.WrongPassphrase;
        for ([_]metadata.Priority{ .prefer, .normal }) |priority| {
            for (v.doc.keyslots.slice()) |*slot| {
                if (slot.priority != priority or !v.doc.isBound(slot.id)) continue;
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
        try cryptArea(false, derived.slice(), material);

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
        try kdf.derive(v.ctx.gpa, v.ctx.io, .{ .pbkdf2 = .{ .hash = check.hash, .iterations = check.iterations } }, v.ctx.limits, key.slice(), &check.salt, out);
        return secret.eqlConstantTime(out, check.digest[0..check.digest_len]);
    }

    // ---- updates ----
    //
    // Every update writes new key material into unused space first, then the header copies one
    // after the other with a sync after each. Whatever instant the power fails, one copy is
    // complete and everything it refers to is on disk. If an update returns an error the state
    // on disk may be the old or the new one, both usable: open the volume again before going on.

    /// Add a passphrase. `key` is the volume key from `unlock`. Returns the slot used.
    pub fn addKey(v: *Volume, entropy: Entropy, key: *const SecretKey, passphrase: []const u8, id: ?u5, options: SlotOptions) UpdateError!u5 {
        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;
        try options.check(passphrase);
        const digest = v.doc.dataDigest() orelse return error.WrongVolumeKey;
        const check = digest.check orelse return error.UnsupportedKeyslot;
        if (!try v.matches(&check, key)) return error.WrongVolumeKey;
        const slot = id orelse try v.doc.freeKeyslotId();
        if (v.doc.keyslot(slot) != null) return error.KeyslotInUse;
        try v.writeSlot(entropy, slot, digest.id, key, passphrase, options);
        return slot;
    }

    /// Replace the passphrase of the slot `old` opens (or of slot `only`), keeping its number.
    /// The new material goes to unused space, so the old passphrase works until the new one does.
    pub fn changeKey(v: *Volume, entropy: Entropy, old: []const u8, only: ?u5, new: []const u8, options: SlotOptions) UpdateError!u5 {
        try options.check(new);
        var key: SecretKey = .{};
        defer key.wipe();
        const slot = try v.unlock(old, only, &key);
        const area = v.doc.keyslot(slot).?.area;
        try v.writeSlot(entropy, slot, v.doc.digestOfKeyslot(slot).?.id, &key, new, options);
        try v.wipe(entropy, area.offset, area.size);
        return slot;
    }

    /// Destroy a slot. Its material is overwritten before the header forgets it, so that a crash
    /// in between leaves a slot that opens nothing rather than one that was only delisted.
    /// Header backups made earlier still hold it.
    pub fn removeKey(v: *Volume, entropy: Entropy, id: u5, options: struct { allow_last: bool = false }) UpdateError!void {
        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;
        const slot = v.doc.keyslot(id) orelse return error.NoSuchKeyslot;
        if (!options.allow_last) {
            const others = for (v.doc.keyslots.slice()) |k| {
                if (k.id != id and k.unlock != null and v.doc.isBound(k.id)) break true;
            } else false;
            if (!others) return error.LastKeyslot;
        }
        const area = slot.area;
        var next = try v.doc.clone(v.ctx.gpa);
        errdefer next.deinit();
        try next.removeKeyslot(id);
        try v.checkWritable(&next);
        try v.checkCurrent();
        try v.wipe(entropy, area.offset, area.size);
        try v.commit(entropy, &next);
    }

    /// Rewrite both header copies when one is damaged or stale, and overwrite key slot space
    /// that no slot refers to, where an interrupted update may have left material.
    pub fn repair(v: *Volume, entropy: Entropy) UpdateError!void {
        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;
        if (v.redundancy != .both) {
            var next = try v.doc.clone(v.ctx.gpa);
            errdefer next.deinit();
            try v.commit(entropy, &next);
        } else try v.checkCurrent();
        var at = 2 * v.doc.hdr_size;
        while (at < v.doc.headerEnd()) {
            // The nearest slot at or after `at` ends this gap.
            var gap_end = v.doc.headerEnd();
            var next_at = gap_end;
            for (v.doc.keyslots.slice()) |k| if (k.area.offset >= at and k.area.offset < gap_end) {
                gap_end = k.area.offset;
                next_at = k.area.offset + k.area.size;
            };
            try v.wipe(entropy, at, gap_end - at);
            at = next_at;
        }
    }

    /// Copy both header copies and the key slot area to `out`, in cryptsetup's backup format.
    /// The backup opens the volume with today's passphrases for ever, whatever is changed later.
    pub fn backup(v: *const Volume, out: Storage) (Storage.Error || error{ HeaderDamaged, ConcurrentUpdate, OutOfMemory })!void {
        if (v.redundancy != .both) return error.HeaderDamaged;
        try v.checkCurrent();
        try copyRange(v.ctx.gpa, v.storage, out, 0, v.doc.headerEnd());
        try out.sync();
    }

    fn writeSlot(v: *Volume, entropy: Entropy, id: u5, digest: u5, key: *const SecretKey, passphrase: []const u8, options: SlotOptions) UpdateError!void {
        var wiping: secret.WipingAllocator = .{ .child = v.ctx.gpa };
        const gpa = wiping.allocator();
        const size = af.splitSize(key.len);
        var n: metadata.Document.NewKeyslot = .{
            .key_size = @intCast(key.len),
            .area_key_size = max_area_key,
            .area_offset = undefined,
            .area_size = std.mem.alignForward(u64, size, 4096),
            .af_hash = options.af_hash,
            .kdf = options.kdf,
            .salt = undefined,
        };
        n.area_offset = try v.doc.findArea(n.area_size);
        try entropy.fill(&n.salt);

        // Everything that can fail for want of room fails before the first write.
        var next = try v.doc.clone(v.ctx.gpa);
        errdefer next.deinit();
        try next.putKeyslot(id, digest, n);
        try v.checkWritable(&next);
        try v.checkCurrent();

        var derived: SecretKey = .{ .len = max_area_key };
        defer derived.wipe();
        try kdf.derive(v.ctx.gpa, v.ctx.io, n.kdf, v.ctx.limits, passphrase, &n.salt, derived.bytes[0..derived.len]);
        const material = try gpa.alloc(u8, size);
        defer gpa.free(material);
        try af.split(n.af_hash, key.slice(), material, entropy);
        try cryptArea(true, derived.slice(), material);
        try v.storage.write(n.area_offset, material);
        try v.storage.sync();
        try v.commit(entropy, &next);
    }

    /// Whether `next` can be written at all, asked before anything on the storage changes.
    fn checkWritable(v: *const Volume, next: *const metadata.Document) error{ OutOfMemory, MetadataTooLarge }!void {
        const area = try v.ctx.gpa.alloc(u8, @intCast(next.hdr_size - header.bin_size));
        defer v.ctx.gpa.free(area);
        try next.render(area);
        _ = try nextSeqid(v.binary.seqid);
    }

    /// The copy this volume was read from must still be there with the same sequence number, and
    /// the other must not hold a newer header, which an update that failed half way leaves.
    /// This narrows, not closes, the window for two writers; the caller holds a lock for that.
    fn checkCurrent(v: *const Volume) (Storage.Error || error{ ConcurrentUpdate, OutOfMemory })!void {
        const copy: header.Copy = if (v.redundancy == .secondary_only) .secondary else .primary;
        const offset = if (copy == .primary) 0 else v.binary.hdr_size;
        var raw: [header.bin_size]u8 = undefined;
        try v.storage.read(offset, &raw);
        const now = header.Binary.parse(&raw, copy, offset) catch return error.ConcurrentUpdate;
        if (now.seqid != v.binary.seqid or !std.mem.eql(u8, &now.uuid, &v.binary.uuid) or !std.mem.eql(u8, &now.salt, &v.binary.salt))
            return error.ConcurrentUpdate;
        var other = load(v.ctx.gpa, v.storage, copy.other(), if (copy == .primary) v.binary.hdr_size else 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // damaged, which `redundancy` already says
        };
        defer other.doc.deinit();
        if (other.binary.seqid > v.binary.seqid) return error.ConcurrentUpdate;
    }

    /// Write `next` as the volume's metadata and take it over. On error `next` stays the caller's.
    fn commit(v: *Volume, entropy: Entropy, next: *metadata.Document) UpdateError!void {
        try v.checkCurrent();
        // The first write must not hit the only good copy.
        const first: header.Copy = if (v.redundancy == .primary_only) .secondary else .primary;
        const binary = try writeCopies(v.ctx.gpa, v.storage, entropy, v.binary, next, first);
        v.doc.deinit();
        v.doc = next.*;
        v.binary = binary;
        v.redundancy = .both;
    }

    fn wipe(v: *const Volume, entropy: Entropy, offset: u64, size: u64) (Storage.Error || Entropy.Error)!void {
        var buf: [4096]u8 = undefined;
        var done: u64 = 0;
        while (done < size) {
            const n: usize = @intCast(@min(buf.len, size - done));
            try entropy.fill(buf[0..n]);
            try v.storage.write(offset + done, buf[0..n]);
            done += n;
        }
        if (size != 0) try v.storage.sync();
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

/// Key slots are always encrypted with AES-256, whatever the volume key's size.
const max_area_key = 64;

/// Write both header copies, `first` first, each complete and durable before the next. Returns
/// the binary header of the primary, with the new sequence number.
fn writeCopies(
    gpa: Allocator,
    storage: Storage,
    entropy: Entropy,
    old: header.Binary,
    doc: *const metadata.Document,
    first: header.Copy,
) (Storage.Error || Entropy.Error || error{ OutOfMemory, MetadataTooLarge })!header.Binary {
    const copy_bytes = try gpa.alloc(u8, @intCast(doc.hdr_size));
    defer gpa.free(copy_bytes);
    const json_area = copy_bytes[header.bin_size..];
    try doc.render(json_area);
    var binary = old;
    binary.seqid = try nextSeqid(old.seqid);
    binary.hdr_size = doc.hdr_size;
    var salts: [2][64]u8 = undefined;
    try entropy.fill(std.mem.asBytes(&salts));
    for ([_]header.Copy{ first, first.other() }) |copy| {
        binary.salt = salts[@backingInt(copy)];
        binary.serialize(copy, json_area, copy_bytes[0..header.bin_size]);
        try storage.write(if (copy == .primary) 0 else doc.hdr_size, copy_bytes);
        try storage.sync();
    }
    binary.salt = salts[@backingInt(header.Copy.primary)];
    return binary;
}

/// 2^64 updates cannot happen; a hostile header can still claim they did.
fn nextSeqid(seqid: u64) error{MetadataTooLarge}!u64 {
    return std.math.add(u64, seqid, 1) catch error.MetadataTooLarge;
}

fn copyRange(gpa: Allocator, from: Storage, to: Storage, start: u64, end: u64) (Storage.Error || error{OutOfMemory})!void {
    const buf = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(buf);
    var at = start;
    while (at < end) {
        const n: usize = @intCast(@min(buf.len, end - at));
        try from.read(at, buf[0..n]);
        try to.write(at, buf[0..n]);
        at += n;
    }
}

/// Create a volume on `storage`, destroying what its first `data_offset` bytes held. The data
/// area itself is not touched: until it is written, reads through it return noise.
pub fn format(ctx: Context, storage: Storage, entropy: Entropy, passphrase: []const u8, o: FormatOptions) FormatError!Volume {
    try o.slot.check(passphrase);
    try kdf.check(o.slot.kdf, ctx.limits);
    if (o.key_size != 32 and o.key_size != 64) return error.InvalidOptions;
    if (o.sector_size < 512 or o.sector_size > 4096 or !std.math.isPowerOfTwo(o.sector_size)) return error.InvalidOptions;
    if (std.mem.indexOfScalar(u64, &header.sizes, o.metadata_size) == null) return error.InvalidOptions;
    if (o.data_offset % 4096 != 0) return error.InvalidOptions;
    if (o.label.len > 47 or o.subsystem.len > 47) return error.InvalidOptions;
    if (std.mem.indexOfScalar(u8, o.label, 0) != null or std.mem.indexOfScalar(u8, o.subsystem, 0) != null) return error.InvalidOptions;
    const detached = o.data_offset == 0;
    const keyslots_size = o.keyslots_size orelse
        if (detached) 16 * 1024 * 1024 else @min(o.data_offset -| 2 * o.metadata_size, metadata.max_keyslots_area);
    if (keyslots_size > metadata.max_keyslots_area or keyslots_size % 4096 != 0) return error.InvalidOptions;
    const header_end = 2 * o.metadata_size + keyslots_size;
    if (keyslots_size < std.mem.alignForward(u64, af.splitSize(o.key_size), 4096)) return error.InvalidOptions;
    if (!detached and header_end > o.data_offset) return error.InvalidOptions;
    const needed = if (detached) header_end else std.math.add(u64, o.data_offset, o.sector_size) catch return error.InvalidOptions;
    if (try storage.size() < needed) return error.StorageTooSmall;

    var key: SecretKey = .{ .len = o.key_size };
    defer key.wipe();
    try entropy.fill(key.bytes[0..key.len]);
    // XTS with equal halves is broken. Only a failed random source produces them.
    if (secret.eqlConstantTime(key.bytes[0 .. key.len / 2], key.bytes[key.len / 2 .. key.len])) return error.EntropyUnavailable;

    var n: metadata.Document.NewVolume = .{
        .hdr_size = o.metadata_size,
        .keyslots_size = keyslots_size,
        .data_offset = o.data_offset,
        .sector_size = o.sector_size,
        .digest_hash = .sha256,
        .digest_iterations = digest_iterations,
        .digest_salt = undefined,
        .digest = undefined,
    };
    try entropy.fill(&n.digest_salt);
    var digest: [32]u8 = undefined;
    try kdf.derive(ctx.gpa, ctx.io, .{ .pbkdf2 = .{ .hash = .sha256, .iterations = digest_iterations } }, .{}, key.slice(), &n.digest_salt, &digest);
    n.digest = &digest;

    var binary: header.Binary = .{
        .hdr_size = o.metadata_size,
        .seqid = 0,
        .label = @splat(0),
        .checksum_hash = .sha256,
        .salt = undefined,
        .uuid = @splat(0),
        .subsystem = @splat(0),
    };
    @memcpy(binary.label[0..o.label.len], o.label);
    @memcpy(binary.subsystem[0..o.subsystem.len], o.subsystem);
    binary.uuid[0..36].* = o.uuid orelse try randomUuid(entropy);

    var doc = try metadata.Document.create(ctx.gpa, n);
    errdefer doc.deinit();

    // Zero everything before the data: an older volume's key slots, and its second header copy,
    // which could otherwise be found again at another offset if ours were ever damaged.
    const zeros: [4096]u8 = @splat(0);
    var at: u64 = 0;
    while (at < @max(header_end, o.data_offset)) : (at += zeros.len) try storage.write(at, &zeros);
    try storage.sync();

    binary = try writeCopies(ctx.gpa, storage, entropy, binary, &doc, .primary);
    var v: Volume = .{ .ctx = ctx, .storage = storage, .binary = binary, .doc = doc, .redundancy = .both };
    try v.writeSlot(entropy, 0, 0, &key, passphrase, o.slot);
    return v;
}

fn randomUuid(entropy: Entropy) Entropy.Error![36]u8 {
    var b: [16]u8 = undefined;
    try entropy.fill(&b);
    b[6] = b[6] & 0x0f | 0x40; // version 4
    b[8] = b[8] & 0x3f | 0x80; // RFC 9562 variant
    const hex = std.fmt.bytesToHex(b, .lower);
    return (hex[0..8] ++ "-" ++ hex[8..12] ++ "-" ++ hex[12..16] ++ "-" ++ hex[16..20] ++ "-" ++ hex[20..32]).*;
}

pub const RestoreError = OpenError || Entropy.Error || error{
    MetadataTooLarge,
    /// The backup is of another volume, or its layout differs, so its data offset or key cannot
    /// be right for this one.
    BackupMismatch,
    /// The volume has no readable header to compare with; pass `force` if the backup is its own.
    NothingToCompare,
};

/// Write a header backup (this library's or cryptsetup's) back to `storage`. Every key slot
/// becomes what it was at the time of the backup, removed passphrases included.
///
/// A crash during a restore can leave neither state usable; the backup is still there, so run
/// it again (with `force` if no header survived).
pub fn restore(ctx: Context, storage: Storage, backup: Storage, entropy: Entropy, options: struct { force: bool = false }) RestoreError!void {
    var source = try Volume.open(ctx, backup);
    defer source.deinit();
    var binary = source.binary;
    if (Volume.open(ctx, storage)) |opened| {
        var current = opened;
        defer current.deinit();
        const same = std.mem.eql(u8, &current.binary.uuid, &source.binary.uuid) and
            current.doc.hdr_size == source.doc.hdr_size and
            current.doc.keyslots_size == source.doc.keyslots_size and
            current.doc.segments.items[0].offset == source.doc.segments.items[0].offset;
        if (!same and !options.force) return error.BackupMismatch;
        // Newer than both copies on disk, so that after a crash between the two header writes
        // the old header does not win against the restored one.
        binary.seqid = @max(binary.seqid, current.binary.seqid);
    } else |err| switch (err) {
        error.OutOfMemory, error.InputOutput => return err,
        else => if (!options.force) return error.NothingToCompare,
    }
    // An attached header must leave at least the start of the data on the device.
    const end = source.doc.headerEnd();
    if (try storage.size() < @max(end, source.doc.segments.items[0].offset)) return error.EndOfStorage;
    try copyRange(ctx.gpa, backup, storage, 2 * source.doc.hdr_size, end);
    try storage.sync();
    _ = try writeCopies(ctx.gpa, storage, entropy, binary, &source.doc, .primary);
}

/// Encrypt or decrypt key slot material: 512-byte sectors numbered from 0 at the area's start.
/// Slots with other key sizes were already marked unusable when the metadata was parsed.
fn cryptArea(comptime encrypting: bool, key: []const u8, material: []u8) error{UnsupportedKeyslot}!void {
    var cipher = xts.SectorCipher.init(key) catch return error.UnsupportedKeyslot;
    defer cipher.wipe();
    cipher.sectors(encrypting, 512, 0, material, material) catch return error.UnsupportedKeyslot;
}
