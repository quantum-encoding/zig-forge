//! Ways to answer challenges: from memory by a server of the caller's, from files another web
//! server serves, or in the TLS handshake of a zerve listener.

const std = @import("std");
const acme = @import("zig_acme");
const zerve = @import("zerve");
const Allocator = std.mem.Allocator;

pub const well_known = "/.well-known/acme-challenge/";

/// http-01 answers held in memory. Any number of threads may ask.
pub const Tokens = struct {
    lock: std.atomic.Mutex = .unlocked,
    slots: [8]Slot = @splat(.{}),
    /// Called when an answer is in place, to be sure that the server is up.
    ready: ?Ready = null,

    pub const Ready = struct { ctx: ?*anyopaque, waitFn: *const fn (ctx: ?*anyopaque) error{PresentFailed}!void };

    const Slot = struct { len: usize = 0, token_len: usize = 0, buf: [acme.limits.max_key_authorization]u8 = undefined };

    pub fn solver(t: *Tokens) acme.Solver {
        return .{ .ctx = t, .type = .@"http-01", .presentFn = present, .removeFn = remove };
    }

    /// The body for a request to `path`, copied into `out`. Serve it as
    /// `application/octet-stream`; null is a 404.
    pub fn answer(t: *Tokens, path: []const u8, out: *[acme.limits.max_key_authorization]u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, well_known)) return null;
        const token = path[well_known.len..];
        if (token.len == 0) return null;
        t.take();
        defer t.lock.unlock();
        for (&t.slots) |*s| if (s.len != 0 and std.mem.eql(u8, s.buf[0..s.token_len], token)) {
            @memcpy(out[0..s.len], s.buf[0..s.len]);
            return out[0..s.len];
        };
        return null;
    }

    fn take(t: *Tokens) void {
        while (!t.lock.tryLock()) std.Thread.yield() catch {};
    }

    fn present(ctx: ?*anyopaque, ch: acme.Challenge) error{PresentFailed}!void {
        const t: *Tokens = @ptrCast(@alignCast(ctx.?));
        if (ch.key_authorization.len > acme.limits.max_key_authorization) return error.PresentFailed;
        {
            t.take();
            defer t.lock.unlock();
            const slot = for (&t.slots) |*s| {
                if (s.len == 0) break s;
            } else return error.PresentFailed;
            @memcpy(slot.buf[0..ch.key_authorization.len], ch.key_authorization);
            slot.token_len = ch.token.len;
            slot.len = ch.key_authorization.len;
        }
        errdefer remove(ctx, ch);
        if (t.ready) |r| try r.waitFn(r.ctx);
    }

    fn remove(ctx: ?*anyopaque, ch: acme.Challenge) void {
        const t: *Tokens = @ptrCast(@alignCast(ctx.?));
        t.take();
        defer t.lock.unlock();
        for (&t.slots) |*s| if (std.mem.eql(u8, s.buf[0..s.token_len], ch.token)) {
            s.* = .{};
        };
    }
};

/// http-01 answers as files under the root directory of a web server that already runs.
pub const Webroot = struct {
    io: std.Io,
    root: std.Io.Dir,

    pub fn solver(w: *Webroot) acme.Solver {
        return .{ .ctx = w, .type = .@"http-01", .presentFn = present, .removeFn = remove };
    }

    fn present(ctx: ?*anyopaque, ch: acme.Challenge) error{PresentFailed}!void {
        const w: *Webroot = @ptrCast(@alignCast(ctx.?));
        w.write(ch) catch return error.PresentFailed;
    }

    fn write(w: *Webroot, ch: acme.Challenge) !void {
        var dir = try w.root.createDirPathOpen(w.io, well_known[1..], .{});
        defer dir.close(w.io);
        // The token is base64url, checked by the client: no slash, no dot. A file from before a
        // crash may be there, as a server can offer the same token again.
        dir.deleteFile(w.io, ch.token) catch |e| if (e != error.FileNotFound) return e;
        const f = try dir.createFile(w.io, ch.token, .{ .exclusive = true, .permissions = .fromMode(0o644) });
        defer f.close(w.io);
        errdefer dir.deleteFile(w.io, ch.token) catch {};
        try f.setPermissions(w.io, .fromMode(0o644)); // whatever the umask says: the server reads it
        try f.writeStreamingAll(w.io, ch.key_authorization);
    }

    fn remove(ctx: ?*anyopaque, ch: acme.Challenge) void {
        const w: *Webroot = @ptrCast(@alignCast(ctx.?));
        var dir = w.root.openDir(w.io, well_known[1..], .{}) catch return;
        defer dir.close(w.io);
        dir.deleteFile(w.io, ch.token) catch {};
    }
};

/// The certificates of a zerve HTTPS listener: those in the store, and while a tls-alpn-01
/// check goes on, the one that answers it.
pub const Front = struct {
    live: *zerve.LiveTls,
    entropy: acme.tls.Entropy,
    io: std.Io,
    /// PEM text, key and chain, by certificate. Owned.
    gpa: Allocator,
    texts: std.ArrayList([]u8) = .empty,
    challenge: ?Answer = null,
    ready: ?Tokens.Ready = null,

    const Answer = struct { name: []const u8, der: []const u8, key: acme.KeyPair };

    pub fn deinit(f: *Front) void {
        f.clear();
        f.texts.deinit(f.gpa);
    }

    fn clear(f: *Front) void {
        for (f.texts.items) |t| {
            std.crypto.secureZero(u8, t);
            f.gpa.free(t);
        }
        f.texts.clearRetainingCapacity();
    }

    /// Serve these from now on. Copies them. After an error the old ones stay.
    pub fn setCertificates(f: *Front, texts: []const []const u8) !void {
        const old = f.texts;
        f.texts = .empty;
        errdefer {
            f.clear();
            f.texts.deinit(f.gpa);
            f.texts = old;
        }
        for (texts) |t| {
            const copy = try f.gpa.dupe(u8, t);
            f.texts.append(f.gpa, copy) catch |e| {
                std.crypto.secureZero(u8, copy);
                f.gpa.free(copy);
                return e;
            };
        }
        try f.install();
        var gone: Front = .{ .live = f.live, .entropy = f.entropy, .io = f.io, .gpa = f.gpa, .texts = old };
        gone.deinit();
    }

    pub fn solver(f: *Front) acme.Solver {
        return .{ .ctx = f, .type = .@"tls-alpn-01", .presentFn = present, .removeFn = remove };
    }

    fn install(f: *Front) !void {
        var arena: std.heap.ArenaAllocator = .init(f.live.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const list = try a.alloc(acme.tls.Credential, f.texts.items.len + @intFromBool(f.challenge != null));
        for (f.texts.items, list[0..f.texts.items.len]) |t, *c| c.* = try .fromPem(a, t, t);
        if (f.challenge) |ch| list[list.len - 1] = .{
            .chain = try a.dupe([]const u8, &.{try a.dupe(u8, ch.der)}),
            .key = .{ .ecdsa_p256 = ch.key },
            .names = try a.dupe([]const u8, &.{try a.dupe(u8, ch.name)}),
            .alpn = "acme-tls/1",
        };
        try f.live.replace(arena, list);
    }

    fn present(ctx: ?*anyopaque, ch: acme.Challenge) error{PresentFailed}!void {
        const f: *Front = @ptrCast(@alignCast(ctx.?));
        var arena: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena.deinit();
        var random: [48]u8 = undefined;
        f.entropy.fill(&random);
        random[0] = random[0] & 0x7f | 1; // a serial that is neither negative nor zero
        const key = acme.keys.generate(f.entropy);
        const now = std.Io.Timestamp.now(f.io, .real).toSeconds();
        const der = acme.x509.challengeCertificate(arena.allocator(), &key, ch.name, ch.key_authorization, random[0..16].*, now, random[16..48].*) catch return error.PresentFailed;
        f.challenge = .{ .name = ch.name, .der = der, .key = key };
        defer f.challenge = null; // the set has its own copy
        f.install() catch return error.PresentFailed;
        errdefer remove(ctx, ch);
        if (f.ready) |r| try r.waitFn(r.ctx);
    }

    fn remove(ctx: ?*anyopaque, _: acme.Challenge) void {
        const f: *Front = @ptrCast(@alignCast(ctx.?));
        f.challenge = null;
        f.install() catch {}; // out of memory: the answer to an old question does no harm
    }
};

const testing = std.testing;

test Tokens {
    var t: Tokens = .{};
    const s = t.solver();
    const one: acme.Challenge = .{ .type = .@"http-01", .name = "a.example", .token = "abc", .key_authorization = "abc.thumb" };
    var out: [acme.limits.max_key_authorization]u8 = undefined;
    try testing.expectEqual(null, t.answer(well_known ++ "abc", &out));
    try s.presentFn(s.ctx, one);
    try testing.expectEqualStrings("abc.thumb", t.answer(well_known ++ "abc", &out).?);
    for ([_][]const u8{ well_known, well_known ++ "ab", well_known ++ "abcd", well_known ++ "abc.thumb", "/abc", well_known ++ "abc/", "" }) |p|
        try testing.expectEqual(null, t.answer(p, &out));
    s.removeFn(s.ctx, one);
    try testing.expectEqual(null, t.answer(well_known ++ "abc", &out));
}

test "Webroot: an answer left over from a crash" {
    const io = testing.io;
    var buf: [512]u8 = undefined;
    const path = try @import("store.zig").scratch(&buf);
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};
    var root = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer root.close(io);
    var w: Webroot = .{ .io = io, .root = root };
    const s = w.solver();
    var ch: acme.Challenge = .{ .type = .@"http-01", .name = "a.example", .token = "abc", .key_authorization = "abc.old" };
    try s.presentFn(s.ctx, ch);
    ch.key_authorization = "abc.new";
    try s.presentFn(s.ctx, ch);
    var text: [32]u8 = undefined;
    try testing.expectEqualStrings("abc.new", try root.readFile(io, well_known[1..] ++ "abc", &text));
    s.removeFn(s.ctx, ch);
    try testing.expectError(error.FileNotFound, root.statFile(io, well_known[1..] ++ "abc", .{}));
}

test "Front: certificates, a challenge beside them, and a file that cannot be used" {
    const gpa = testing.allocator;
    const entropy = acme.tls.system.entropy;
    var live: zerve.LiveTls = try .init(gpa, .{ .entropy = entropy, .credentials = &.{} });
    defer live.deinit();
    var front: Front = .{ .live = &live, .entropy = entropy, .io = testing.io, .gpa = gpa };
    defer front.deinit();

    // Any certificate with its key will do: one made for a challenge.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const key = acme.keys.generate(entropy);
    const now = std.Io.Timestamp.now(testing.io, .real).toSeconds();
    const der = try acme.x509.challengeCertificate(a, &key, "site.example", "x.y", @splat(1), now, @splat(2));
    const base64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(der.len));
    const text = try std.mem.concat(a, u8, &.{ try acme.keys.toPem(a, &key), "-----BEGIN CERTIFICATE-----\n", std.base64.standard.Encoder.encode(base64, der), "\n-----END CERTIFICATE-----\n" });
    try front.setCertificates(&.{text});

    try testing.expect(std.meta.isError(front.setCertificates(&.{"garbage"})));
    const s = front.solver();
    const ch: acme.Challenge = .{ .type = .@"tls-alpn-01", .name = "new.example", .token = "abc", .key_authorization = "abc.thumb" };
    try s.presentFn(s.ctx, ch);
    {
        const set = live.acquire();
        defer set.release();
        try testing.expectEqual(2, set.credentials.len);
        try testing.expect(set.credentials[0].answersFor("site.example"));
        try testing.expectEqual(null, set.credentials[0].alpn);
        try testing.expectEqualStrings("new.example", set.credentials[1].names[0]);
        try testing.expectEqualStrings("acme-tls/1", set.credentials[1].alpn.?);
    }
    s.removeFn(s.ctx, ch);
    const set = live.acquire();
    defer set.release();
    try testing.expectEqual(1, set.credentials.len);
}
