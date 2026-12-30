//! Signing targets metadata on a machine apart from the one that serves the repository. The signer
//! believes nothing the server says: it compares a proposal with the list it signed last, and with
//! packages it has itself.

const std = @import("std");
const json = @import("json.zig");
const tuf = @import("tuf.zig");
const repo = @import("repo.zig");
const manifest = @import("manifest.zig");
const version = @import("version.zig");
const Allocator = std.mem.Allocator;
const PackageTarget = repo.PackageTarget;

pub const Error = tuf.Error || repo.Error || manifest.Error || error{
    /// A target without a package's description, or without a SHA-256.
    NotAPackage,
    /// Something in the proposal that `propose` never writes, such as a delegation.
    NotPlain,
    TargetRemoved,
    TargetChanged,
    VersionExists,
    /// A new target of which the signer has no package.
    NotInHand,
    /// The signer has a package that is not among the new targets.
    NotProposed,
    /// A first root without a name.
    NoName,
    /// A key that a root gives more than one role.
    TwoRoles,
};

/// The packages that a targets file lists.
pub fn packages(a: Allocator, t: tuf.Targets) Error![]const PackageTarget {
    const out = try a.alloc(PackageTarget, t.targets.count());
    for (t.targets.values(), out) |target, *p| {
        const custom = target.custom orelse return error.NotAPackage;
        p.* = .{
            .info = try .parse(a, try json.object(custom.get("zpkg") orelse return error.NotAPackage)),
            .length = target.length,
            .sha256 = target.hashes.sha256 orelse return error.NotAPackage,
        };
    }
    return out;
}

pub fn proposal(a: Allocator, number: i64, expires: i64, list: []const PackageTarget) Error![]u8 {
    return repo.targets(a, number, expires, list, .{ .signers = &.{}, .threshold = 1 });
}

/// Whether one machine could be offered both as the same version of the same package.
pub fn clash(p: manifest.Info, q: manifest.Info) Error!bool {
    if (!std.mem.eql(u8, p.name, q.name)) return false;
    if (!std.mem.eql(u8, p.arch, q.arch) and !std.mem.eql(u8, p.arch, "any") and !std.mem.eql(u8, q.arch, "any")) return false;
    const x = version.parse(p.version) catch return error.InvalidManifest;
    const y = version.parse(q.version) catch return error.InvalidManifest;
    return version.order(x, y) == .eq;
}

fn same(p: PackageTarget, q: PackageTarget) bool {
    return p.info.eql(q.info) and p.length == q.length and std.mem.eql(u8, &p.sha256, &q.sha256);
}

fn samePath(p: PackageTarget, q: PackageTarget) bool {
    return std.mem.eql(u8, p.info.name, q.info.name) and std.mem.eql(u8, p.info.version, q.info.version) and std.mem.eql(u8, p.info.arch, q.info.arch);
}

fn signedPart(a: Allocator, bytes: []const u8) Error![]u8 {
    return json.canonical(a, try json.get(try json.object(try json.parse(a, bytes)), "signed"));
}

pub const Review = struct {
    /// Everything proposed.
    list: []const PackageTarget,
    /// What of it was not in the list signed last.
    new: []const PackageTarget,
};

/// `blame` is set to the package an error is about, if it is about one.
pub fn review(a: Allocator, bytes: []const u8, last: []const PackageTarget, blame: *?manifest.Info) Error!Review {
    // Nobody has signed it, and nothing here rests on who wrote it.
    const t = try tuf.loadTargets(a, .empty, .{ .keyids = &.{}, .threshold = 0 }, bytes, .strict);
    const list = try packages(a, t);
    const plain = try proposal(a, t.version, t.expires, list);
    if (!std.mem.eql(u8, try signedPart(a, bytes), try signedPart(a, plain))) return error.NotPlain;

    for (last) |old| {
        blame.* = old.info;
        for (list) |p| {
            if (!samePath(old, p)) continue;
            if (!same(old, p)) return error.TargetChanged;
            break;
        } else return error.TargetRemoved;
    }
    var new: std.ArrayList(PackageTarget) = .empty;
    for (list, 0..) |p, i| {
        for (last) |old| {
            if (samePath(old, p)) break;
        } else {
            blame.* = p.info;
            for (list, 0..) |q, k| if (k != i and try clash(p.info, q.info)) return error.VersionExists;
            try new.append(a, p);
        }
    }
    blame.* = null;
    return .{ .list = list, .new = new.items };
}

/// What a signer was shown, whatever the time: the repository, and the canonical signed part with
/// 1970 for its end.
pub fn digest(a: Allocator, repository: ?[]const u8, number: i64, list: []const PackageTarget) Error![64]u8 {
    return json.hexDigest(try std.mem.concat(a, u8, &.{ repository orelse "", "\n", try signedPart(a, try proposal(a, number, 0, list)) }));
}

/// The highest version in `list` that a machine could have in place of `i`.
pub fn highest(list: []const PackageTarget, i: manifest.Info) Error!?[]const u8 {
    var out: ?[]const u8 = null;
    for (list) |p| {
        if (!std.mem.eql(u8, p.info.name, i.name)) continue;
        if (!std.mem.eql(u8, p.info.arch, i.arch) and !std.mem.eql(u8, p.info.arch, "any") and !std.mem.eql(u8, i.arch, "any")) continue;
        if (out == null or try lower(out.?, p.info.version)) out = p.info.version;
    }
    return out;
}

pub fn lower(x: []const u8, y: []const u8) Error!bool {
    return version.order(version.parse(x) catch return error.InvalidManifest, version.parse(y) catch return error.InvalidManifest) == .lt;
}

/// The keys that `root` gives `role`.
pub fn publics(a: Allocator, root: tuf.Root, role: tuf.Role) Error![]const repo.Public {
    const out = try a.alloc(repo.Public, role.keyids.len);
    for (role.keyids, out) |id, *k| {
        const key = root.keys.get(id) orelse return error.NotPlain;
        k.* = try .fromBytes(a, try json.unhex(32, key.public));
    }
    return out;
}

/// A root that nobody has to have signed yet, if it says nothing but what `draftRoot` writes.
pub fn reviewRoot(a: Allocator, bytes: []const u8) Error!tuf.Root {
    const root = try tuf.readRoot(a, bytes);
    var in: repo.RootInput = .{ .version = root.version, .expires = root.expires, .repository = root.repository, .root = undefined, .timestamp = undefined, .snapshot = undefined, .targets = undefined };
    inline for (.{ "root", "timestamp", "snapshot", "targets" }) |name| {
        const role = @field(root, name);
        if (role.threshold > role.keyids.len) return error.NotPlain;
        @field(in, name) = .{ .signers = &.{}, .threshold = role.threshold, .absent = try publics(a, root, role) };
    }
    if (!std.mem.eql(u8, try signedPart(a, bytes), try signedPart(a, try draftRoot(a, in)))) return error.NotPlain;
    if (root.repository) |n| if (!manifest.validName(n)) return error.NotPlain;
    var held: usize = 0;
    inline for (.{ "root", "timestamp", "snapshot", "targets" }) |name| held += @field(root, name).keyids.len;
    // Each key is there for a role, and none is there twice under one id: `NotPlain` has seen to it.
    if (held != root.keys.count()) return error.TwoRoles;
    return root;
}

pub fn draftRoot(a: Allocator, in: repo.RootInput) Error![]u8 {
    return repo.root(a, in, &.{});
}

/// Whether machines that have `last` could take `new`, once it is signed.
pub fn follows(last: ?tuf.Root, new: tuf.Root) Error!void {
    if (last) |l| {
        if (new.version != l.version + 1) return error.VersionMismatch;
        if (!tuf.sameRepository(l.repository, new.repository)) return error.OtherRepository;
    } else {
        if (new.version != 1) return error.VersionMismatch;
        if (new.repository == null) return error.NoName;
    }
}

/// A key that both have, for whatever role and however it is written there. The id is the one in `x`.
pub fn shared(a: Allocator, x: tuf.Root, y: tuf.Root) ?[]const u8 {
    for (x.keys.keys(), x.keys.values()) |id, k| {
        const itself = k.identity(a) orelse continue;
        for (y.keys.values()) |other| if (std.mem.eql(u8, itself, other.identity(a) orelse continue)) return id;
    }
    return null;
}

pub fn rootDigest(a: Allocator, bytes: []const u8) Error![64]u8 {
    return json.hexDigest(try signedPart(a, bytes));
}

/// The new targets are exactly the packages the signer has read.
pub fn inHand(new: []const PackageTarget, have: []const PackageTarget, blame: *?manifest.Info) Error!void {
    for (new) |p| {
        blame.* = p.info;
        for (have) |q| {
            if (same(p, q)) break;
        } else return error.NotInHand;
    }
    for (have) |q| {
        blame.* = q.info;
        for (new) |p| {
            if (same(p, q)) break;
        } else return error.NotProposed;
    }
    blame.* = null;
}
