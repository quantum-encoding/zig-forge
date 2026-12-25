//! Certificates that can be replaced while the server runs. Every connection keeps the set it
//! started with until it closes; new connections get the newest.

const std = @import("std");
const tls = @import("zig_tls");

pub const LiveTls = struct {
    gpa: std.mem.Allocator,
    /// All settings but the credentials. What it points at must outlive the server.
    base: tls.Config,
    lock: std.atomic.Mutex = .unlocked,
    current: *Set,

    /// One set of credentials and the memory behind it.
    pub const Set = struct {
        config: tls.Config,
        arena: std.heap.ArenaAllocator,
        credentials: []tls.Credential,
        /// One for being `current`, one for each connection.
        refs: std.atomic.Value(usize) = .init(1),
        gpa: std.mem.Allocator,

        pub fn release(set: *Set) void {
            if (set.refs.fetchSub(1, .acq_rel) != 1) return;
            for (set.credentials) |*c| c.key.wipe();
            const gpa = set.gpa;
            set.arena.deinit();
            gpa.destroy(set);
        }
    };

    /// Starts without a certificate: clients get an alert until the first `replace`.
    /// `gpa` is used from every worker thread.
    pub fn init(gpa: std.mem.Allocator, base: tls.Config) std.mem.Allocator.Error!LiveTls {
        return .{ .gpa = gpa, .base = base, .current = try make(gpa, base, .init(gpa), &.{}) };
    }

    /// Only after the server has stopped.
    pub fn deinit(l: *LiveTls) void {
        l.current.release();
        l.* = undefined;
    }

    /// Serve new connections with these credentials. Takes over `arena`, in which they and all
    /// they point at were allocated, and wipes the keys when the last connection that uses
    /// them has closed. On an error the caller still owns the arena.
    pub fn replace(l: *LiveTls, arena: std.heap.ArenaAllocator, credentials: []tls.Credential) std.mem.Allocator.Error!void {
        const next = try make(l.gpa, l.base, arena, credentials);
        l.acquireLock();
        const old = l.current;
        l.current = next;
        l.lock.unlock();
        old.release();
    }

    /// The newest set, for one connection. Give it back with `release`.
    pub fn acquire(l: *LiveTls) *Set {
        l.acquireLock();
        defer l.lock.unlock();
        _ = l.current.refs.fetchAdd(1, .monotonic);
        return l.current;
    }

    // Held for a few instructions at a time.
    fn acquireLock(l: *LiveTls) void {
        while (!l.lock.tryLock()) std.Thread.yield() catch {};
    }

    fn make(gpa: std.mem.Allocator, base: tls.Config, arena: std.heap.ArenaAllocator, credentials: []tls.Credential) !*Set {
        const set = try gpa.create(Set);
        set.* = .{ .config = base, .arena = arena, .credentials = credentials, .gpa = gpa };
        set.config.credentials = credentials;
        return set;
    }
};

/// A certificate chain and key in files, loaded again when they change.
pub const Files = struct {
    live: *LiveTls,
    io: std.Io,
    chain_path: []const u8,
    /// May be the same file as `chain_path`.
    key_path: []const u8,
    seen: ?[2]Id = null,

    /// A file is replaced by renaming a new one over it, so its inode says most.
    const Id = struct { inode: u64, size: u64, mtime: i96 };

    /// Load the files if they have changed since the last successful load. True if there is a
    /// new certificate. After an error the old one stays in use; try again a little later:
    /// two files that belong together may have been replaced only by half.
    pub fn poll(f: *Files) !bool {
        const ids: [2]Id = .{ try f.id(f.chain_path), try f.id(f.key_path) };
        if (f.seen) |s| if (std.meta.eql(s, ids)) return false;
        var arena: std.heap.ArenaAllocator = .init(f.live.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const chain = try f.read(a, f.chain_path);
        const key = try f.read(a, f.key_path);
        defer std.crypto.secureZero(u8, key);
        defer std.crypto.secureZero(u8, chain); // it may hold the key as well
        const list = try a.alloc(tls.Credential, 1);
        list[0] = try .fromPem(a, chain, key);
        errdefer list[0].key.wipe();
        try f.live.replace(arena, list);
        f.seen = ids;
        return true;
    }

    fn id(f: *Files, path: []const u8) !Id {
        const st = try std.Io.Dir.cwd().statFile(f.io, path, .{});
        if (st.kind != .file) return error.NotAFile;
        return .{ .inode = @intCast(st.inode), .size = st.size, .mtime = st.mtime.nanoseconds };
    }

    fn read(f: *Files, a: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(f.io, path, a, .limited(tls.credentials.max_pem_len));
    }
};

const testing = std.testing;
const test_keys = @import("zig_tls_test_keys");

fn load(live: *LiveTls, chain: []const u8, key: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const list = try arena.allocator().alloc(tls.Credential, 1);
    list[0] = try .fromPem(arena.allocator(), chain, key);
    try live.replace(arena, list);
}

test "a set lives until its last connection closes" {
    var live: LiveTls = try .init(testing.allocator, .{ .entropy = tls.system.entropy, .credentials = &.{} });
    defer live.deinit();
    const none = live.acquire();
    defer none.release();
    try testing.expectEqual(0, none.config.credentials.len);

    try load(&live, test_keys.p256_cert, test_keys.p256_pkcs8);
    const a = live.acquire();
    const b = live.acquire();
    try testing.expectEqual(a, b);
    try load(&live, test_keys.ed25519_cert, test_keys.ed25519);
    try testing.expect(a.config.credentials[0].key == .ecdsa_p256); // still whole
    a.release();
    try testing.expect(b.config.credentials[0].key == .ecdsa_p256);
    b.release(); // the testing allocator reports it if this does not free the set
    const c = live.acquire();
    defer c.release();
    try testing.expect(c.config.credentials[0].key == .ed25519);
}

test "taking and replacing sets from several threads" {
    // Its own allocator: many threads free here.
    var live: LiveTls = try .init(std.heap.smp_allocator, .{ .entropy = tls.system.entropy, .credentials = &.{} });
    defer live.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        fn run(l: *LiveTls, done: *std.atomic.Value(bool), bad: *std.atomic.Value(usize)) void {
            while (!done.load(.acquire)) {
                const set = l.acquire();
                defer set.release();
                for (set.config.credentials) |c| if (c.names[0][0] != 'n') {
                    _ = bad.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    var bad: std.atomic.Value(usize) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &live, &stop, &bad });
    for (0..20_000) |_| {
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        const a = arena.allocator();
        const list = try a.alloc(tls.Credential, 1);
        list[0] = .{ .chain = &.{}, .key = .{ .external = undefined }, .names = try a.dupe([]const u8, &.{try a.dupe(u8, "name")}) };
        try live.replace(arena, list);
    }
    stop.store(true, .release);
    for (threads) |t| t.join();
    try testing.expectEqual(0, bad.load(.monotonic));
    try testing.expectEqual(1, live.current.refs.load(.monotonic));
}
