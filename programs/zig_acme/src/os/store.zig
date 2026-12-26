//! Where keys and certificates live: one directory, mode 0700 when this makes it.
//!
//!     account.key       the account's private key, 0600
//!     <name>.pem        private key and chain in one file, so that both change in one rename
//!     .<name>.retry     when a failed attempt may be repeated
//!     .lock             held while a process works on the directory
//!
//! Files are written beside their place, synced, and renamed over it.

const std = @import("std");
const acme = @import("zig_acme");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    lock_file: Io.File,

    const max_file = acme.limits.max_chain_pem + 64 * 1024;

    pub fn open(io: Io, path: []const u8) !Store {
        // The parents, if missing, get the usual mode; only the last is private.
        if (std.fs.path.dirname(path)) |parent| if (!std.mem.eql(u8, parent, "/")) try Io.Dir.cwd().createDirPath(io, parent);
        Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
        const dir = try Io.Dir.cwd().openDir(io, path, .{});
        errdefer dir.close(io);
        const st = try dir.statFile(io, ".", .{});
        // Others who can write here can replace the keys, and its owner can always make that so. A
        // group may be let in to read.
        if (try ownerOf(dir) != std.c.geteuid()) return error.DirectoryOwnedByAnother;
        if (st.permissions.toMode() & 0o022 != 0) return error.DirectoryWritableByOthers;
        const lock_file = dir.createFile(io, ".lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) }) catch |e| return switch (e) {
            error.WouldBlock => error.DirectoryInUse,
            else => e,
        };
        return .{ .io = io, .dir = dir, .lock_file = lock_file };
    }

    fn ownerOf(dir: Io.Dir) error{StatFailed}!std.posix.uid_t {
        if (@import("builtin").os.tag == .linux) {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &st);
            return if (linux.errno(rc) == .SUCCESS and st.mask.UID) st.uid else error.StatFailed;
        }
        var st: std.c.Stat = undefined;
        return if (std.c.fstat(dir.handle, &st) == 0) st.uid else error.StatFailed;
    }

    pub fn close(s: *Store) void {
        s.lock_file.close(s.io);
        s.dir.close(s.io);
    }

    /// The account's key, made at the first call.
    pub fn accountKey(s: *Store, gpa: Allocator, entropy: acme.tls.Entropy) !acme.KeyPair {
        if (try s.read(gpa, "account.key")) |text| {
            defer free(gpa, text);
            return acme.keys.fromPem(gpa, text);
        }
        var key = acme.keys.generate(entropy);
        errdefer acme.keys.wipe(&key);
        const text = try acme.keys.toPem(gpa, &key);
        defer free(gpa, text);
        try s.write("account.key", text);
        return key;
    }

    /// Key and chain of the certificate filed under `name`; free with `free`.
    pub fn readCertificate(s: *Store, gpa: Allocator, name: []const u8) !?[]u8 {
        var buf: FileName = undefined;
        return s.read(gpa, try fileName(&buf, "", name, ".pem"));
    }

    /// Seconds since that file was written; 0 if the clock says it is still to come.
    pub fn certificateAge(s: *Store, name: []const u8, now: i64) !u64 {
        var buf: FileName = undefined;
        const st = try s.dir.statFile(s.io, try fileName(&buf, "", name, ".pem"), .{});
        return @intCast(@max(0, now -| st.mtime.toSeconds()));
    }

    pub fn writeCertificate(s: *Store, gpa: Allocator, name: []const u8, issued: *const acme.Issued) !void {
        const text = try std.mem.concat(gpa, u8, &.{ issued.key_pem, issued.chain.pem });
        defer free(gpa, text);
        var buf: FileName = undefined;
        try s.write(try fileName(&buf, "", name, ".pem"), text);
    }

    pub const Retry = struct { failures: u32 = 0, not_before: i64 = 0 };

    /// What a restart must not forget, or a program that is started again and again would run
    /// into the server's limits. A damaged file counts as none.
    pub fn readRetry(s: *Store, gpa: Allocator, name: []const u8) !Retry {
        var buf: FileName = undefined;
        const text = try s.read(gpa, try fileName(&buf, ".", name, ".retry")) orelse return .{};
        defer free(gpa, text);
        const parsed = std.json.parseFromSlice(Retry, gpa, text, .{}) catch return .{};
        defer parsed.deinit();
        return parsed.value;
    }

    pub fn writeRetry(s: *Store, name: []const u8, retry: Retry) !void {
        var buf: FileName = undefined;
        const path = try fileName(&buf, ".", name, ".retry");
        if (retry.failures == 0) return s.dir.deleteFile(s.io, path) catch |e| if (e == error.FileNotFound) {} else e;
        var text: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&text);
        try std.json.Stringify.value(retry, .{}, &w);
        try s.write(path, w.buffered());
    }

    /// Wipes: it may be a key.
    pub fn free(gpa: Allocator, text: []u8) void {
        std.crypto.secureZero(u8, text);
        gpa.free(text);
    }

    const FileName = [acme.limits.max_name + 16]u8;

    fn fileName(buf: *FileName, before: []const u8, name: []const u8, after: []const u8) ![]const u8 {
        try acme.names.check(name); // no slash, no leading dot
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ before, name, after });
    }

    fn read(s: *Store, gpa: Allocator, path: []const u8) !?[]u8 {
        return s.dir.readFileAlloc(s.io, path, gpa, .limited(max_file)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    /// Mode 0600. If the file exists and its group may read it, that is kept; the group itself
    /// is the directory's when that has its setgid bit.
    fn write(s: *Store, path: []const u8, bytes: []const u8) !void {
        var buf: [acme.limits.max_name + 32]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&buf, ".{s}.new", .{path});
        const group: std.posix.mode_t = if (s.dir.statFile(s.io, path, .{ .follow_symlinks = false })) |st| st.permissions.toMode() & 0o040 else |_| 0;
        // Left over from a crash: nobody else works here while we hold the lock.
        s.dir.deleteFile(s.io, tmp) catch |e| if (e != error.FileNotFound) return e;
        {
            const f = try s.dir.createFile(s.io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            errdefer s.dir.deleteFile(s.io, tmp) catch {};
            defer f.close(s.io);
            if (group != 0) try f.setPermissions(s.io, .fromMode(0o600 | group));
            try f.writeStreamingAll(s.io, bytes);
            try f.sync(s.io);
        }
        try s.dir.rename(tmp, s.dir, path, s.io);
        const d = try s.dir.openFile(s.io, ".", .{ .allow_directory = true });
        defer d.close(s.io);
        try d.sync(s.io);
    }
};

const testing = std.testing;

/// Under $TMPDIR, never inside the repository.
pub fn scratch(buf: []u8) ![]const u8 {
    const base = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    var id: [8]u8 = undefined;
    acme.tls.system.entropy.fill(&id);
    return std.fmt.bufPrint(buf, "{s}/zig-acme-test-{x}", .{ base, &id });
}

fn modeOf(s: *Store, path: []const u8) !std.posix.mode_t {
    return (try s.dir.statFile(s.io, path, .{ .follow_symlinks = false })).permissions.toMode() & 0o7777;
}

test "files, their modes and their replacement" {
    const io = testing.io;
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;
    const path = try scratch(&buf);
    defer Io.Dir.cwd().deleteTree(io, path) catch {};
    var s = try Store.open(io, path);
    try testing.expectError(error.DirectoryInUse, Store.open(io, path));
    try testing.expectEqual(0o700, try modeOf(&s, "."));

    const a = try s.accountKey(gpa, acme.tls.system.entropy);
    const b = try s.accountKey(gpa, acme.tls.system.entropy);
    try testing.expectEqualSlices(u8, &a.secret_key.bytes, &b.secret_key.bytes);
    try testing.expectEqual(0o600, try modeOf(&s, "account.key"));

    try testing.expectEqual(null, try s.readCertificate(gpa, "example.com"));
    try testing.expectError(error.BadName, s.readCertificate(gpa, "../account"));
    var issued: acme.Issued = .{ .key_pem = "key\n", .chain = .{ .certificates = &.{}, .pem = "chain\n", .leaf = undefined } };
    // What a crash left behind is no obstacle, not even a link to somewhere else.
    try s.dir.symLink(io, "account.key", ".example.com.pem.new", .{});
    try s.writeCertificate(gpa, "example.com", &issued);
    try testing.expectEqual(0o600, try modeOf(&s, "example.com.pem"));
    const again = try s.accountKey(gpa, acme.tls.system.entropy);
    try testing.expectEqualSlices(u8, &a.secret_key.bytes, &again.secret_key.bytes);

    const wrote = (try s.dir.statFile(io, "example.com.pem", .{})).mtime.toSeconds();
    try testing.expectEqual(90, try s.certificateAge("example.com", wrote + 90));
    try testing.expectEqual(0, try s.certificateAge("example.com", wrote - 90));

    // A reader that has the old file open keeps the old file.
    const old = try s.dir.openFile(io, "example.com.pem", .{});
    defer old.close(io);
    try s.dir.setFilePermissions(io, "example.com.pem", .fromMode(0o644), .{});
    issued.key_pem = "new key\n";
    try s.writeCertificate(gpa, "example.com", &issued);
    try testing.expectEqual(0o640, try modeOf(&s, "example.com.pem")); // the group's, not the world's
    var text: [64]u8 = undefined;
    try testing.expectEqualStrings("key\nchain\n", text[0..try old.readPositionalAll(io, &text, 0)]);
    const now = (try s.readCertificate(gpa, "example.com")).?;
    defer Store.free(gpa, now);
    try testing.expectEqualStrings("new key\nchain\n", now);
    try testing.expectError(error.FileNotFound, s.dir.statFile(io, ".example.com.pem.new", .{}));

    try testing.expectEqual(Store.Retry{}, try s.readRetry(gpa, "example.com"));
    try s.writeRetry("example.com", .{ .failures = 3, .not_before = 1_800_000_000 });
    try testing.expectEqual(Store.Retry{ .failures = 3, .not_before = 1_800_000_000 }, try s.readRetry(gpa, "example.com"));
    try s.writeRetry("example.com", .{});
    try s.writeRetry("example.com", .{}); // nothing there is fine too
    try testing.expectEqual(Store.Retry{}, try s.readRetry(gpa, "example.com"));

    try Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o770), .{});
    s.close();
    try testing.expectError(error.DirectoryWritableByOthers, Store.open(io, path));
    // Root's, and closed to others.
    if (std.c.geteuid() != 0) try testing.expectError(error.DirectoryOwnedByAnother, Store.open(io, "/usr"));
}
