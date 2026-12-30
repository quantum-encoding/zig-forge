//! Making and signing a TUF repository. Signs with Ed25519 through std.crypto; where the seeds come
//! from is the caller's business.

const std = @import("std");
const json = @import("json.zig");
const limits = @import("limits.zig");
const keys = @import("keys.zig");
const time = @import("time.zig");
const tuf = @import("tuf.zig");
const manifest = @import("manifest.zig");
const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;

pub const Error = json.Error || error{ SigningFailed, TooManyTargets };

pub const Signer = struct {
    pair: Ed25519.KeyPair,
    id: []const u8,
    object: json.Value,

    pub fn fromSeed(arena: Allocator, seed: [32]u8) Error!Signer {
        const pair = Ed25519.KeyPair.generateDeterministic(seed) catch return error.SigningFailed;
        const k = try keys.ed25519Object(arena, pair.public_key.toBytes());
        return .{ .pair = pair, .id = k.id, .object = k.value };
    }
};

/// The public half of a key, for a root that names a key which is somewhere else.
pub const Public = struct {
    id: []const u8,
    object: json.Value,

    pub fn fromBytes(arena: Allocator, key: [32]u8) Error!Public {
        _ = Ed25519.PublicKey.fromBytes(key) catch return error.SigningFailed;
        const k = try keys.ed25519Object(arena, key);
        return .{ .id = k.id, .object = k.value };
    }
};

/// `absent` belong to the role and do not sign here. No key is in both.
pub const RoleKeys = struct { signers: []const Signer, threshold: usize, absent: []const Public = &.{} };

pub const RootInput = struct {
    version: i64,
    expires: i64,
    repository: ?[]const u8 = null,
    root: RoleKeys,
    timestamp: RoleKeys,
    snapshot: RoleKeys,
    targets: RoleKeys,
};

fn put(a: Allocator, o: *json.ObjectMap, key: []const u8, v: json.Value) Error!void {
    try o.put(a, key, v);
}

fn head(a: Allocator, kind: []const u8, version: i64, expires: i64) Error!json.ObjectMap {
    var o: json.ObjectMap = .empty;
    try put(a, &o, "_type", .{ .string = kind });
    try put(a, &o, "spec_version", .{ .string = tuf.spec_version });
    try put(a, &o, "version", .{ .integer = version });
    try put(a, &o, "expires", .{ .string = try a.dupe(u8, &time.format(expires)) });
    return o;
}

/// `signed` with one signature by each signer.
pub fn sign(a: Allocator, signed: json.Value, signers: []const Signer) Error![]u8 {
    const canonical = try json.canonical(a, signed);
    var sigs: json.Value = .{ .array = .init(a) };
    for (signers, 0..) |s, i| {
        for (signers[0..i]) |e| {
            if (std.mem.eql(u8, e.id, s.id)) break;
        } else {
            try sigs.array.append(try signature(a, canonical, s));
        }
    }
    return document(a, signed, sigs);
}

/// A signed document with one more signature, by a key that may be on another machine than the others.
pub fn cosign(a: Allocator, bytes: []const u8, by: Signer) Error![]u8 {
    const doc = try json.object(try json.parse(a, bytes));
    const signed = try json.get(doc, "signed");
    var sigs: json.Value = .{ .array = .init(a) };
    for (try json.getArray(doc, "signatures")) |s|
        if (!std.mem.eql(u8, try json.getString(try json.object(s), "keyid"), by.id)) try sigs.array.append(s);
    try sigs.array.append(try signature(a, try json.canonical(a, signed), by));
    return document(a, signed, sigs);
}

fn signature(a: Allocator, canonical: []const u8, by: Signer) Error!json.Value {
    const sig = by.pair.sign(canonical, null) catch return error.SigningFailed;
    var o: json.ObjectMap = .empty;
    try put(a, &o, "keyid", .{ .string = by.id });
    try put(a, &o, "sig", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(sig.toBytes(), .lower)) });
    return .{ .object = o };
}

fn document(a: Allocator, signed: json.Value, sigs: json.Value) Error![]u8 {
    var doc: json.ObjectMap = .empty;
    try put(a, &doc, "signatures", sigs);
    try put(a, &doc, "signed", signed);
    return json.stringify(a, json.Value{ .object = doc });
}

/// `also` are the signers of the root before this one, when its keys change.
pub fn root(a: Allocator, in: RootInput, also: []const Signer) Error![]u8 {
    var o = try head(a, "root", in.version, in.expires);
    try put(a, &o, "consistent_snapshot", .{ .bool = true });
    if (in.repository) |name| try put(a, &o, tuf.repository_field, .{ .string = name });
    var all: json.ObjectMap = .empty;
    var roles: json.ObjectMap = .empty;
    inline for (.{ "root", "timestamp", "snapshot", "targets" }) |name| {
        const r: RoleKeys = @field(in, name);
        var ids: json.Value = .{ .array = .init(a) };
        for (r.signers) |s| {
            try put(a, &all, s.id, s.object);
            try ids.array.append(.{ .string = s.id });
        }
        for (r.absent) |k| {
            try put(a, &all, k.id, k.object);
            try ids.array.append(.{ .string = k.id });
        }
        var role: json.ObjectMap = .empty;
        try put(a, &role, "keyids", ids);
        try put(a, &role, "threshold", .{ .integer = @intCast(r.threshold) });
        try put(a, &roles, name, .{ .object = role });
    }
    try put(a, &o, "keys", .{ .object = all });
    try put(a, &o, "roles", .{ .object = roles });
    return sign(a, .{ .object = o }, try std.mem.concat(a, Signer, &.{ in.root.signers, also }));
}

pub const PackageTarget = struct { info: manifest.Info, length: u64, sha256: [32]u8 };

pub fn targetPath(a: Allocator, info: manifest.Info) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ info.name, try info.fileName(a) });
}

pub fn targets(a: Allocator, version: i64, expires: i64, list: []const PackageTarget, by: RoleKeys) Error![]u8 {
    // No client reads more.
    if (list.len > limits.max_json_keys) return error.TooManyTargets;
    var o = try head(a, "targets", version, expires);
    var map: json.ObjectMap = .empty;
    for (list) |p| {
        var hashes: json.ObjectMap = .empty;
        try put(a, &hashes, "sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(p.sha256, .lower)) });
        var depends: json.Value = .{ .array = .init(a) };
        for (p.info.depends) |d| {
            var dep: json.ObjectMap = .empty;
            try put(a, &dep, "name", .{ .string = d.name });
            try put(a, &dep, "version", .{ .string = d.version });
            try depends.array.append(.{ .object = dep });
        }
        var info: json.ObjectMap = .empty;
        try put(a, &info, "name", .{ .string = p.info.name });
        try put(a, &info, "version", .{ .string = p.info.version });
        try put(a, &info, "arch", .{ .string = p.info.arch });
        try put(a, &info, "description", .{ .string = p.info.description });
        try put(a, &info, "system", .{ .bool = p.info.system });
        try put(a, &info, "depends", depends);
        var custom: json.ObjectMap = .empty;
        try put(a, &custom, "zpkg", .{ .object = info });
        var t: json.ObjectMap = .empty;
        try put(a, &t, "length", .{ .integer = @intCast(p.length) });
        try put(a, &t, "hashes", .{ .object = hashes });
        try put(a, &t, "custom", .{ .object = custom });
        try put(a, &map, try targetPath(a, p.info), .{ .object = t });
    }
    try put(a, &o, "targets", .{ .object = map });
    return sign(a, .{ .object = o }, by.signers);
}

fn metaFile(a: Allocator, version: i64, bytes: []const u8) Error!json.Value {
    var hashes: json.ObjectMap = .empty;
    try put(a, &hashes, "sha256", .{ .string = try a.dupe(u8, &json.hexDigest(bytes)) });
    var o: json.ObjectMap = .empty;
    try put(a, &o, "version", .{ .integer = version });
    try put(a, &o, "length", .{ .integer = @intCast(bytes.len) });
    try put(a, &o, "hashes", .{ .object = hashes });
    return .{ .object = o };
}

/// `kind` is "snapshot" over targets.json, or "timestamp" over snapshot.json.
fn over(a: Allocator, kind: []const u8, file: []const u8, version: i64, expires: i64, of: i64, bytes: []const u8, by: RoleKeys) Error![]u8 {
    var o = try head(a, kind, version, expires);
    var meta: json.ObjectMap = .empty;
    try put(a, &meta, file, try metaFile(a, of, bytes));
    try put(a, &o, "meta", .{ .object = meta });
    return sign(a, .{ .object = o }, by.signers);
}

pub fn snapshot(a: Allocator, version: i64, expires: i64, targets_version: i64, targets_bytes: []const u8, by: RoleKeys) Error![]u8 {
    return over(a, "snapshot", "targets.json", version, expires, targets_version, targets_bytes, by);
}

pub fn timestamp(a: Allocator, version: i64, expires: i64, snapshot_version: i64, snapshot_bytes: []const u8, by: RoleKeys) Error![]u8 {
    return over(a, "timestamp", "snapshot.json", version, expires, snapshot_version, snapshot_bytes, by);
}
