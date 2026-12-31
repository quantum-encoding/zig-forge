//! TUF 1.0.37 metadata and client workflow (section 5 of the specification).
//! No I/O of its own: the caller gives a `Fetcher`, a `MetaStore` and the time.

const std = @import("std");
const json = @import("json.zig");
const keys = @import("keys.zig");
const time = @import("time.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;

pub const Policy = keys.Policy;
pub const spec_version = "1.0.37";

pub const Error = json.Error || error{
    /// Fewer valid signatures than the role's threshold.
    Unsigned,
    /// A version lower than one already trusted, or not the one asked for.
    Rollback,
    VersionMismatch,
    HashMismatch,
    Expired,
    /// A root for another repository, or one that no longer says which it is for.
    OtherRepository,
    /// A repository's name or a key id that a terminal would take for more than text.
    NotShowable,
    WrongType,
    UnsupportedSpecVersion,
    TooLarge,
    TargetNotFound,
    NoTrustedRoot,
};

pub const FetchError = error{ NotFound, TooLarge, FetchFailed, OutOfMemory };
pub const StoreError = error{ StoreFailed, NoSpaceLeft, OutOfMemory };

/// Gets files of the repository. Names are ready to be put behind the base URL: percent-encoded.
pub const Fetcher = struct {
    ctx: *anyopaque,
    /// The metadata file `name`, at most `max` bytes. A longer one is `TooLarge`.
    metadata: *const fn (ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) FetchError![]u8,
    /// Write target `name` to `out`; stop with `TooLarge` after `max` bytes.
    target: *const fn (ctx: *anyopaque, name: []const u8, max: u64, out: *std.Io.Writer) FetchError!void,
};

/// Keeps the trusted metadata, byte for byte. `role` is safe as part of a file name. A name with "+" in
/// front is a record of the client's own: no role's name has one, once quoted.
pub const MetaStore = struct {
    ctx: *anyopaque,
    load: *const fn (ctx: *anyopaque, arena: Allocator, role: []const u8) StoreError!?[]u8,
    save: *const fn (ctx: *anyopaque, role: []const u8, bytes: []const u8) StoreError!void,
    delete: *const fn (ctx: *anyopaque, role: []const u8) StoreError!void,
};

pub const Role = struct {
    keyids: []const []const u8,
    threshold: usize,
};

pub const Hashes = struct {
    sha256: ?[32]u8 = null,
    sha512: ?[64]u8 = null,

    /// At least one algorithm must be known, and every known one must match.
    pub fn check(h: Hashes, bytes: []const u8) Error!void {
        var hasher: Hasher = .{};
        hasher.update(bytes);
        try hasher.finish(h);
    }
};

pub const Hasher = struct {
    a: std.crypto.hash.sha2.Sha256 = .init(.{}),
    b: std.crypto.hash.sha2.Sha512 = .init(.{}),

    pub fn update(h: *Hasher, bytes: []const u8) void {
        h.a.update(bytes);
        h.b.update(bytes);
    }

    pub fn finish(h: *Hasher, want: Hashes) Error!void {
        if (want.sha256 == null and want.sha512 == null) return error.HashMismatch;
        if (want.sha256) |w| if (!std.mem.eql(u8, &w, &h.a.finalResult())) return error.HashMismatch;
        if (want.sha512) |w| if (!std.mem.eql(u8, &w, &h.b.finalResult())) return error.HashMismatch;
    }
};

pub const MetaFile = struct {
    version: i64,
    length: ?u64 = null,
    hashes: ?Hashes = null,

    fn parse(v: json.Value) Error!MetaFile {
        const o = try json.object(v);
        return .{
            .version = try json.getInt(o, "version", 1),
            .length = if (o.contains("length")) @intCast(try json.getInt(o, "length", 0)) else null,
            .hashes = if (o.get("hashes")) |h| try parseHashes(h) else null,
        };
    }

    fn check(m: MetaFile, bytes: []const u8) Error!void {
        // Whatever the fetcher makes of `limit`.
        if (m.hashes == null and bytes.len > limits.max_unhashed) return error.TooLarge;
        if (m.length) |n| {
            if (bytes.len > n) return error.TooLarge;
            if (bytes.len < n) return error.HashMismatch;
        }
        if (m.hashes) |h| try h.check(bytes);
    }

    fn limit(m: MetaFile, max: usize) usize {
        const most = if (m.hashes == null) @min(max, limits.max_unhashed) else max;
        return @intCast(@min(m.length orelse most, most));
    }
};

fn parseHashes(v: json.Value) Error!Hashes {
    const o = try json.object(v);
    if (o.count() == 0) return error.InvalidJson;
    var h: Hashes = .{};
    if (o.get("sha256")) |s| h.sha256 = try json.unhex(32, try json.string(s));
    if (o.get("sha512")) |s| h.sha512 = try json.unhex(64, try json.string(s));
    return h;
}

const KeyMap = std.array_hash_map.String(keys.Key);

pub const Root = struct {
    version: i64,
    expires: i64,
    consistent_snapshot: bool,
    /// Which repository it is for. No part of TUF.
    repository: ?[]const u8,
    keys: KeyMap,
    root: Role,
    timestamp: Role,
    snapshot: Role,
    targets: Role,
};

pub const Timestamp = struct { version: i64, expires: i64, snapshot: MetaFile };

pub const Snapshot = struct {
    version: i64,
    expires: i64,
    /// By file name: "targets.json", "ROLE.json".
    meta: std.array_hash_map.String(MetaFile),
};

pub const Target = struct { length: u64, hashes: Hashes, custom: ?json.ObjectMap };

pub const Delegation = struct {
    name: []const u8,
    role: Role,
    terminating: bool,
    paths: ?[]const []const u8,
    path_hash_prefixes: ?[]const []const u8,

    /// Whether this delegation speaks for `target`.
    pub fn covers(d: Delegation, target: []const u8) bool {
        if (d.paths) |patterns| {
            for (patterns) |p| if (matchPath(p, target)) return true;
        }
        if (d.path_hash_prefixes) |prefixes| {
            const digest = json.hexDigest(target);
            for (prefixes) |p| if (std.mem.startsWith(u8, &digest, p)) return true;
        }
        return false;
    }
};

pub const Targets = struct {
    version: i64,
    expires: i64,
    targets: std.array_hash_map.String(Target),
    keys: KeyMap,
    delegations: []const Delegation,
};

/// `*` and `?` as in glob(7): neither matches a slash, and `?` is one character however many bytes
/// UTF-8 needs for it. No other character is special.
pub fn matchPath(pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (s < path.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = s;
            p += 1;
        } else if (p < pattern.len and pattern[p] == '?' and path[s] != '/') {
            p += 1;
            s = behind(path, s);
        } else if (p < pattern.len and pattern[p] == path[s]) {
            p += 1;
            s += 1;
        } else if (star != null and path[mark] != '/') {
            mark = behind(path, mark);
            s = mark;
            p = star.? + 1;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Where the character that starts at `i` ends.
fn behind(text: []const u8, i: usize) usize {
    return @min(text.len, i + (std.unicode.utf8ByteSequenceLength(text[i]) catch 1));
}

/// A signed document whose signatures have not been looked at yet.
const Envelope = struct {
    signed: json.ObjectMap,
    canonical: []const u8,
    signatures: std.array_hash_map.String([]const u8),

    fn parse(arena: Allocator, bytes: []const u8, type_name: []const u8) Error!Envelope {
        const o = try json.object(try json.parse(arena, bytes));
        const signed = try json.get(o, "signed");
        const list = try json.getArray(o, "signatures");
        if (list.len > limits.max_signatures) return error.InvalidJson;
        var sigs: std.array_hash_map.String([]const u8) = .empty;
        for (list) |item| {
            const s = try json.object(item);
            // Two signatures with one key id are not allowed (spec 4.2.1).
            const entry = try sigs.getOrPut(arena, try json.getString(s, "keyid"));
            if (entry.found_existing) return error.InvalidJson;
            entry.value_ptr.* = try json.getString(s, "sig");
        }
        const body = try json.object(signed);
        if (!std.mem.eql(u8, try json.getString(body, "_type"), type_name)) return error.WrongType;
        // "clients MUST verify that spec_version matches": the major version decides.
        const spec = try json.getString(body, "spec_version");
        if (!supported(spec)) return error.UnsupportedSpecVersion;
        return .{ .signed = body, .canonical = try json.canonical(arena, signed), .signatures = sigs };
    }

    /// 1.MINOR or 1.MINOR.PATCH.
    fn supported(spec: []const u8) bool {
        var it = std.mem.splitScalar(u8, spec, '.');
        if (!std.mem.eql(u8, it.first(), "1")) return false;
        var n: usize = 0;
        while (it.next()) |part| : (n += 1) {
            if (part.len == 0) return false;
            for (part) |c| if (!std.ascii.isDigit(c)) return false;
        }
        return n == 1 or n == 2;
    }

    /// A threshold of different keys of `role` must have signed.
    fn verify(e: Envelope, arena: Allocator, known: KeyMap, role: Role) Error!void {
        var good: std.ArrayList([]const u8) = .empty;
        ids: for (role.keyids) |id| {
            const sig = e.signatures.get(id) orelse continue;
            const key = known.get(id) orelse continue;
            // One key under two ids is still one key, however it is spelt.
            const itself = key.identity(arena) orelse continue;
            for (good.items) |seen| if (std.mem.eql(u8, seen, itself)) continue :ids;
            if (key.verify(arena, e.canonical, sig)) try good.append(arena, itself);
        }
        if (good.items.len < role.threshold) return error.Unsigned;
    }

    fn version(e: Envelope) Error!i64 {
        return json.getInt(e.signed, "version", 1);
    }

    fn expires(e: Envelope) Error!i64 {
        return time.parse(try json.getString(e.signed, "expires")) orelse error.InvalidJson;
    }
};

fn parseKeys(arena: Allocator, v: json.ObjectMap, policy: Policy) Error!KeyMap {
    if (v.count() > limits.max_keys) return error.InvalidJson;
    var map: KeyMap = .empty;
    for (v.keys(), v.values()) |id, k| try map.put(arena, id, try keys.Key.parse(arena, id, k, policy));
    return map;
}

fn parseRole(arena: Allocator, o: json.ObjectMap) Error!Role {
    const list = try json.getArray(o, "keyids");
    if (list.len > limits.max_keyids_per_role) return error.InvalidJson;
    const ids = try arena.alloc([]const u8, list.len);
    for (list, 0..) |v, i| {
        ids[i] = try json.string(v);
        if (!showableId(ids[i])) return error.NotShowable;
        for (ids[0..i]) |earlier| if (std.mem.eql(u8, earlier, ids[i])) return error.InvalidJson;
    }
    return .{ .keyids = ids, .threshold = @intCast(try json.getInt(o, "threshold", 1)) };
}

/// Printable ASCII without a space. A person who is to sign a root is shown its roles' ids, those without a key too.
fn showableId(id: []const u8) bool {
    if (id.len == 0 or id.len > limits.max_key_id) return false;
    for (id) |c| if (c <= ' ' or c > '~') return false;
    return true;
}

/// Printable ASCII too.
fn parseRepository(signed: json.ObjectMap) Error!?[]const u8 {
    if (!signed.contains(repository_field)) return null;
    const name = try json.getString(signed, repository_field);
    if (name.len == 0 or name.len > limits.max_repository) return error.NotShowable;
    for (name) |c| if (c < ' ' or c > '~') return error.NotShowable;
    return name;
}

fn parseRoot(arena: Allocator, e: Envelope, policy: Policy) Error!Root {
    const roles = try json.getObject(e.signed, "roles");
    return .{
        .version = try e.version(),
        .expires = try e.expires(),
        .consistent_snapshot = try json.getBool(e.signed, "consistent_snapshot", false),
        .repository = try parseRepository(e.signed),
        .keys = try parseKeys(arena, try json.getObject(e.signed, "keys"), policy),
        .root = try parseRole(arena, try json.getObject(roles, "root")),
        .timestamp = try parseRole(arena, try json.getObject(roles, "timestamp")),
        .snapshot = try parseRole(arena, try json.getObject(roles, "snapshot")),
        .targets = try parseRole(arena, try json.getObject(roles, "targets")),
    };
}

pub fn sameRepository(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse return b == null, b orelse return false);
}

/// What `bytes` says, whoever wrote it: for the eyes of somebody who is to sign it.
pub fn readRoot(arena: Allocator, bytes: []const u8) Error!Root {
    if (bytes.len > limits.max_root) return error.TooLarge;
    return parseRoot(arena, try Envelope.parse(arena, bytes, "root"), .strict);
}

/// A root that is signed by its own keys, as the first one has to be.
pub fn loadRoot(arena: Allocator, bytes: []const u8, policy: Policy) Error!Root {
    if (bytes.len > limits.max_root) return error.TooLarge;
    const e = try Envelope.parse(arena, bytes, "root");
    const root = try parseRoot(arena, e, policy);
    try e.verify(arena, root.keys, root.root);
    return root;
}

pub const repository_field = "x-zpkg-repository";

/// Spec 5.3.4 and 5.3.5: signed by the old root and by itself, one version on. And for the same
/// repository, or without a name like the one before.
pub fn nextRoot(arena: Allocator, trusted: Root, bytes: []const u8, policy: Policy) Error!Root {
    if (bytes.len > limits.max_root) return error.TooLarge;
    const e = try Envelope.parse(arena, bytes, "root");
    try e.verify(arena, trusted.keys, trusted.root);
    const root = try parseRoot(arena, e, policy);
    try e.verify(arena, root.keys, root.root);
    if (root.version != trusted.version + 1) return error.Rollback;
    if (!sameRepository(trusted.repository, root.repository)) return error.OtherRepository;
    return root;
}

pub fn loadTimestamp(arena: Allocator, root: Root, bytes: []const u8) Error!Timestamp {
    if (bytes.len > limits.max_timestamp) return error.TooLarge;
    const e = try Envelope.parse(arena, bytes, "timestamp");
    try e.verify(arena, root.keys, root.timestamp);
    const meta = try json.getObject(e.signed, "meta");
    return .{
        .version = try e.version(),
        .expires = try e.expires(),
        .snapshot = try MetaFile.parse(try json.get(meta, "snapshot.json")),
    };
}

pub fn loadSnapshot(arena: Allocator, root: Root, bytes: []const u8) Error!Snapshot {
    if (bytes.len > limits.max_snapshot) return error.TooLarge;
    const e = try Envelope.parse(arena, bytes, "snapshot");
    try e.verify(arena, root.keys, root.snapshot);
    const meta = try json.getObject(e.signed, "meta");
    var map: std.array_hash_map.String(MetaFile) = .empty;
    for (meta.keys(), meta.values()) |name, v| try map.put(arena, name, try MetaFile.parse(v));
    if (!map.contains("targets.json")) return error.InvalidJson;
    return .{ .version = try e.version(), .expires = try e.expires(), .meta = map };
}

pub fn loadTargets(arena: Allocator, known: KeyMap, role: Role, bytes: []const u8, policy: Policy) Error!Targets {
    if (bytes.len > limits.max_targets) return error.TooLarge;
    const e = try Envelope.parse(arena, bytes, "targets");
    try e.verify(arena, known, role);

    const list = try json.getObject(e.signed, "targets");
    var map: std.array_hash_map.String(Target) = .empty;
    try map.ensureTotalCapacity(arena, list.count());
    for (list.keys(), list.values()) |path, v| {
        const o = try json.object(v);
        map.putAssumeCapacity(path, .{
            .length = @intCast(try json.getInt(o, "length", 0)),
            .hashes = try parseHashes(try json.get(o, "hashes")),
            .custom = if (o.get("custom")) |c| try json.object(c) else null,
        });
    }

    var known_here: KeyMap = .empty;
    var delegations: std.ArrayList(Delegation) = .empty;
    if (e.signed.get("delegations")) |v| {
        const d = try json.object(v);
        known_here = try parseKeys(arena, try json.getObject(d, "keys"), policy);
        const roles = try json.getArray(d, "roles");
        if (roles.len > limits.max_delegated_roles) return error.InvalidJson;
        for (roles) |r| {
            const o = try json.object(r);
            const name = try json.getString(o, "name");
            if (name.len == 0 or name.len > limits.max_role_name) return error.InvalidJson;
            for ([_][]const u8{ "root", "timestamp", "snapshot", "targets" }) |top|
                if (std.mem.eql(u8, name, top)) return error.InvalidJson;
            for (delegations.items) |earlier| if (std.mem.eql(u8, earlier.name, name)) return error.InvalidJson;
            const paths = try stringList(arena, o, "paths");
            const prefixes = try stringList(arena, o, "path_hash_prefixes");
            if ((paths == null) == (prefixes == null)) return error.InvalidJson;
            try delegations.append(arena, .{
                .name = name,
                .role = try parseRole(arena, o),
                .terminating = try json.getBool(o, "terminating", false),
                .paths = paths,
                .path_hash_prefixes = prefixes,
            });
        }
    }
    return .{
        .version = try e.version(),
        .expires = try e.expires(),
        .targets = map,
        .keys = known_here,
        .delegations = delegations.items,
    };
}

fn stringList(arena: Allocator, o: json.ObjectMap, key: []const u8) Error!?[]const []const u8 {
    if (!o.contains(key)) return null;
    const list = try json.getArray(o, key);
    const out = try arena.alloc([]const u8, list.len);
    for (list, out) |v, *s| s.* = try json.string(v);
    return out;
}

/// `name` with everything but RFC 3986's unreserved characters percent-encoded.
pub fn quote(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try out.append(arena, c),
        else => try out.print(arena, "%{X:0>2}", .{c}),
    };
    return out.items;
}

/// The name a target is stored under: its digest in front of the last part of the path when
/// snapshots are consistent. Slashes stay, all else is quoted.
pub fn targetFileName(arena: Allocator, consistent: bool, path: []const u8, hashes: Hashes) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    var parts = std.mem.splitScalar(u8, path[0 .. slash orelse 0], '/');
    if (slash != null) while (parts.next()) |p| {
        try out.appendSlice(arena, try quote(arena, p));
        try out.append(arena, '/');
    };
    if (consistent) {
        if (hashes.sha256) |h| {
            try out.appendSlice(arena, &std.fmt.bytesToHex(h, .lower));
        } else if (hashes.sha512) |h| try out.appendSlice(arena, &std.fmt.bytesToHex(h, .lower));
        try out.append(arena, '.');
    }
    try out.appendSlice(arena, try quote(arena, if (slash) |s| path[s + 1 ..] else path));
    return out.items;
}

pub const Updater = struct {
    /// Holds everything learnt; the caller frees it when done with the updater.
    arena: Allocator,
    fetcher: Fetcher,
    store: MetaStore,
    /// The fixed update start time (spec 5.1).
    now: i64,
    policy: Policy = .strict,

    root: Root = undefined,
    timestamp: Timestamp = undefined,
    snapshot: Snapshot = undefined,
    targets: Targets = undefined,
    refreshed: bool = false,

    const AnyError = Error || FetchError || StoreError;

    /// Sections 5.2 to 5.6.6.
    pub fn refresh(u: *Updater) AnyError!void {
        u.refreshed = false;
        try u.updateRoot();
        try u.updateTimestamp();
        try u.updateSnapshot();
        try u.updateTargets();
        u.refreshed = true;
    }

    /// What is stored, without the network: for commands that only look things up. Expiry is not
    /// checked, so nothing may be downloaded on the strength of it.
    pub fn loadStored(u: *Updater) AnyError!void {
        u.root = try loadRoot(u.arena, try u.store.load(u.store.ctx, u.arena, "root") orelse return error.NoTrustedRoot, u.policy);
        u.timestamp = try loadTimestamp(u.arena, u.root, try u.stored("timestamp"));
        const snapshot = try u.stored("snapshot");
        try u.timestamp.snapshot.check(snapshot);
        u.snapshot = try loadSnapshot(u.arena, u.root, snapshot);
        const targets = try u.stored("targets");
        try u.snapshot.meta.get("targets.json").?.check(targets);
        u.targets = try loadTargets(u.arena, u.root.keys, u.root.targets, targets, u.policy);
    }

    fn stored(u: *Updater, role: []const u8) AnyError![]u8 {
        return try u.store.load(u.store.ctx, u.arena, role) orelse error.TargetNotFound;
    }

    fn updateRoot(u: *Updater) AnyError!void {
        const first = try u.store.load(u.store.ctx, u.arena, "root") orelse return error.NoTrustedRoot;
        u.root = try loadRoot(u.arena, first, u.policy);

        var due = try u.recoveryDue();
        var n: usize = 0;
        while (n < limits.max_root_rotations) : (n += 1) {
            const name = try std.fmt.allocPrint(u.arena, "{d}.root.json", .{u.root.version + 1});
            const bytes = u.fetcher.metadata(u.fetcher.ctx, u.arena, name, limits.max_root) catch |e| switch (e) {
                error.NotFound => break,
                else => return e,
            };
            const new = try nextRoot(u.arena, u.root, bytes, u.policy);
            if (due == null and !(sameKeys(u.root.timestamp, new.timestamp) and sameKeys(u.root.snapshot, new.snapshot))) {
                try u.store.save(u.store.ctx, recovery, try std.fmt.allocPrint(u.arena, "{d}", .{new.version}));
                due = new.version;
            }
            u.root = new;
            try u.store.save(u.store.ctx, "root", bytes);
        }
        if (u.root.expires <= u.now) return error.Expired;
        // 5.3.11: recover from a fast-forward attack.
        if (due) |since| if (since <= u.root.version) {
            try u.store.delete(u.store.ctx, "timestamp");
            try u.store.delete(u.store.ctx, "snapshot");
            try u.store.delete(u.store.ctx, recovery);
        };
    }

    /// The version of the first root that replaced timestamp or snapshot keys and whose step 5.3.11 is
    /// not done. Written before that root is, because a refresh can end between any two steps.
    const recovery = "+recovery";

    fn recoveryDue(u: *Updater) AnyError!?i64 {
        const text = try u.store.load(u.store.ctx, u.arena, recovery) orelse return null;
        // Unreadable: doing it once too often is the lesser evil.
        return std.fmt.parseInt(i64, text, 10) catch 1;
    }

    fn sameKeys(a: Role, b: Role) bool {
        if (a.keyids.len != b.keyids.len) return false;
        outer: for (a.keyids) |x| {
            for (b.keyids) |y| if (std.mem.eql(u8, x, y)) continue :outer;
            return false;
        }
        return true;
    }

    fn updateTimestamp(u: *Updater) AnyError!void {
        var trusted: ?Timestamp = null;
        if (try u.store.load(u.store.ctx, u.arena, "timestamp")) |bytes| {
            trusted = loadTimestamp(u.arena, u.root, bytes) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => null, // signed by keys since replaced
            };
        }
        const bytes = try u.fetcher.metadata(u.fetcher.ctx, u.arena, "timestamp.json", limits.max_timestamp);
        const new = try loadTimestamp(u.arena, u.root, bytes);
        if (trusted) |old| {
            if (new.version < old.version) return error.Rollback;
            if (new.version == old.version) {
                if (old.expires <= u.now) return error.Expired;
                u.timestamp = old;
                return;
            }
            if (new.snapshot.version < old.snapshot.version) return error.Rollback;
        }
        if (new.expires <= u.now) return error.Expired;
        try u.store.save(u.store.ctx, "timestamp", bytes);
        u.timestamp = new;
    }

    fn updateSnapshot(u: *Updater) AnyError!void {
        const want = u.timestamp.snapshot;
        var trusted: ?Snapshot = null;
        if (try u.store.load(u.store.ctx, u.arena, "snapshot")) |bytes| {
            if (loadSnapshot(u.arena, u.root, bytes)) |s| {
                trusted = s;
                if (s.version == want.version) if (want.check(bytes)) {
                    if (s.expires <= u.now) return error.Expired;
                    u.snapshot = s;
                    return;
                } else |_| {};
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        }
        const name = try u.metaName("snapshot", want.version);
        const bytes = try u.fetcher.metadata(u.fetcher.ctx, u.arena, name, want.limit(limits.max_snapshot));
        try want.check(bytes);
        const new = try loadSnapshot(u.arena, u.root, bytes);
        if (new.version != want.version) return error.VersionMismatch;
        if (trusted) |old| for (old.meta.keys(), old.meta.values()) |file, m| {
            const now_listed = new.meta.get(file) orelse return error.Rollback;
            if (now_listed.version < m.version) return error.Rollback;
        };
        if (new.expires <= u.now) return error.Expired;
        try u.store.save(u.store.ctx, "snapshot", bytes);
        u.snapshot = new;
    }

    fn updateTargets(u: *Updater) AnyError!void {
        u.targets = try u.loadTargetsRole("targets", u.root.keys, u.root.targets);
    }

    /// A targets role as the snapshot names it, checked against whoever delegates to it.
    fn loadTargetsRole(u: *Updater, role: []const u8, known: KeyMap, by: Role) AnyError!Targets {
        const quoted = try quote(u.arena, role);
        const want = u.snapshot.meta.get(try std.fmt.allocPrint(u.arena, "{s}.json", .{role})) orelse return error.TargetNotFound;
        const slot = try slotName(u.arena, quoted);
        if (try u.store.load(u.store.ctx, u.arena, slot)) |bytes| cached: {
            want.check(bytes) catch break :cached;
            const t = loadTargets(u.arena, known, by, bytes, u.policy) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => break :cached,
            };
            if (t.version != want.version) break :cached;
            if (t.expires <= u.now) return error.Expired;
            return t;
        }
        const bytes = try u.fetcher.metadata(u.fetcher.ctx, u.arena, try u.metaName(quoted, want.version), want.limit(limits.max_targets));
        try want.check(bytes);
        const t = try loadTargets(u.arena, known, by, bytes, u.policy);
        if (t.version != want.version) return error.VersionMismatch;
        if (t.expires <= u.now) return error.Expired;
        try u.store.save(u.store.ctx, slot, bytes);
        return t;
    }

    /// File names have a length limit that role names, once quoted, may pass.
    fn slotName(arena: Allocator, quoted: []const u8) Allocator.Error![]const u8 {
        if (quoted.len <= 180) return quoted;
        return arena.dupe(u8, &json.hexDigest(quoted));
    }

    fn metaName(u: *Updater, quoted: []const u8, version: i64) Allocator.Error![]const u8 {
        if (!u.root.consistent_snapshot) return std.fmt.allocPrint(u.arena, "{s}.json", .{quoted});
        return std.fmt.allocPrint(u.arena, "{d}.{s}.json", .{ version, quoted });
    }

    /// Section 5.6.7: depth first, in the order of the delegations.
    pub fn find(u: *Updater, path: []const u8) AnyError!Target {
        std.debug.assert(u.refreshed);
        var visited: std.array_hash_map.String(void) = .empty;
        return try u.search(path, u.targets, &visited) orelse error.TargetNotFound;
    }

    const Outcome = union(enum) { found: Target, nothing, stop };

    fn search(u: *Updater, path: []const u8, top: Targets, visited: *std.array_hash_map.String(void)) AnyError!?Target {
        return switch (try u.walk(path, top, visited)) {
            .found => |t| t,
            .nothing, .stop => null,
        };
    }

    fn walk(u: *Updater, path: []const u8, t: Targets, visited: *std.array_hash_map.String(void)) AnyError!Outcome {
        if (t.targets.get(path)) |found| return .{ .found = found };
        for (t.delegations) |d| {
            if (!d.covers(path)) continue;
            const seen = try visited.getOrPut(u.arena, d.name);
            if (!seen.found_existing) {
                if (visited.count() > limits.max_delegations_visited) return .stop;
                const child = try u.loadTargetsRole(d.name, t.keys, d.role);
                switch (try u.walk(path, child, visited)) {
                    .found => |f| return .{ .found = f },
                    .stop => return .stop,
                    .nothing => {},
                }
            }
            if (d.terminating) return .stop;
        }
        return .nothing;
    }

    /// Fetch a target found by `find` into `out`. When this fails, what was written is worthless.
    pub fn download(u: *Updater, path: []const u8, target: Target, out: *std.Io.Writer) AnyError!void {
        std.debug.assert(u.refreshed);
        const name = try targetFileName(u.arena, u.root.consistent_snapshot, path, target.hashes);
        var buffer: [4096]u8 = undefined;
        var check: Checking = .init(out, &buffer);
        u.fetcher.target(u.fetcher.ctx, name, target.length, &check.writer) catch |e| return e;
        check.writer.flush() catch return error.FetchFailed;
        if (check.count > target.length) return error.TooLarge;
        if (check.count < target.length) return error.HashMismatch;
        try check.hasher.finish(target.hashes);
    }
};

/// Hashes and counts what passes through.
const Checking = struct {
    out: *std.Io.Writer,
    hasher: Hasher = .{},
    count: u64 = 0,
    writer: std.Io.Writer,

    fn init(out: *std.Io.Writer, buffer: []u8) Checking {
        return .{ .out = out, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn put(c: *Checking, bytes: []const u8) std.Io.Writer.Error!void {
        try c.out.writeAll(bytes);
        c.hasher.update(bytes);
        c.count += bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const c: *Checking = @alignCast(@fieldParentPtr("writer", w));
        try c.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try c.put(d);
            n += d.len;
        }
        for (0..splat) |_| {
            try c.put(data[data.len - 1]);
            n += data[data.len - 1].len;
        }
        return n;
    }
};
