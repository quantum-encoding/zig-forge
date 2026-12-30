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
