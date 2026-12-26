//! Keeps a set of certificates in a `Store` present and fresh.

const std = @import("std");
const acme = @import("zig_acme");
const Store = @import("store.zig").Store;
const Transport = @import("http.zig").Transport;
const Allocator = std.mem.Allocator;
const renewal = acme.renewal;

pub const Manager = struct {
    gpa: Allocator,
    store: *Store,
    transport: *Transport,
    account_key: *const acme.KeyPair,
    options: acme.Options,
    solver: acme.Solver,
    /// Each a certificate, by its names; it is filed under the first.
    certificates: []const []const []const u8,
    /// Called after a certificate was replaced in the store.
    changed: ?Changed = null,
    /// Told what happens, one line at a time.
    log: *const fn (line: []const u8) void,

    pub const Changed = struct { ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque, name: []const u8) void };

    pub const Result = struct {
        renewed: usize = 0,
        failed: usize = 0,
        /// Seconds until the next look is worthwhile.
        next: u64 = renewal.max_check_s,
    };

    pub const How = struct {
        /// Get new certificates whether due or not, and do not wait after failures.
        force: bool = false,
        /// Seconds until the caller looks again, if it cannot follow `Result.next`.
        interval: ?u64 = null,
    };

    /// Look at every certificate once and replace those that are due.
    pub fn pass(m: *Manager, how: How) error{ Canceled, OutOfMemory }!Result {
        var result: Result = .{};
        for (m.certificates) |names| {
            const next = m.one(names, how, &result) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => return error.OutOfMemory,
                else => next: {
                    // The store itself failed. An order would only be lost.
                    m.say(names[0], "the store failed: {s}", .{@errorName(e)});
                    result.failed += 1;
                    break :next 3600;
                },
            };
            result.next = @min(result.next, next);
        }
        return result;
    }

    /// Until `Transport.stop`.
    pub fn run(m: *Manager) error{OutOfMemory}!void {
        while (true) {
            const r = m.pass(.{}) catch |e| switch (e) {
                error.Canceled => return,
                error.OutOfMemory => return error.OutOfMemory,
            };
            const env = m.transport.env();
            env.waitFn(env.ctx, r.next * 1000) catch return;
        }
    }

    fn say(m: *Manager, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        var buf: [2048]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print("{s}: " ++ fmt, .{name} ++ args) catch {}; // cut short, but said
        m.log(w.buffered());
    }

    fn one(m: *Manager, names: []const []const u8, how: How, result: *Result) !u64 {
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const env = m.transport.env();
        const now = env.now();
        const name = names[0];

        var client: acme.Client = .init(a, env, m.account_key, m.options);
        const current = try m.load(a, names, now);
        if (current) |*leaf| if (!how.force) {
            const next_look = if (how.interval) |s| now +| @as(i64, @intCast(@min(s, 1 << 40))) else null;
            switch (try m.decide(&client, leaf, now, next_look, name)) {
                .wait => |s| return s,
                .renew => {},
            }
        };

        const retry = try m.store.readRetry(m.gpa, name);
        // A `not_before` further off than any pause this library makes is a clock set wrong.
        if (!how.force and now < retry.not_before and retry.not_before - now <= 8 * renewal.max_check_s) {
            const s: u64 = @intCast(retry.not_before - now);
            m.say(name, "the last attempt failed; the next is in {d} s", .{s});
            result.failed += 1;
            return s;
        }

        const replaces = if (current) |*leaf| try leaf.renewalId(a) else null;
        // Written before the order: a store that cannot be written to costs no certificate, and a
        // crash on the way counts as a failure.
        const failures = retry.failures +| 1;
        const left: u64 = if (current) |*leaf| @intCast(@max(1, leaf.not_after -| now)) else 0;
        try m.store.writeRetry(name, .{ .failures = failures, .not_before = now +| @as(i64, @intCast(renewal.backoff(failures, null, left, env.entropy))) });
        const issued = client.issue(names, m.solver, replaces) catch |e| {
            if (e == error.Canceled) {
                try m.store.writeRetry(name, retry);
                return error.Canceled;
            }
            if (e == error.OutOfMemory) return error.OutOfMemory;
            result.failed += 1;
            const pause = renewal.backoff(failures, client.retry_after, left, env.entropy);
            try m.store.writeRetry(name, .{ .failures = failures, .not_before = env.now() +| @as(i64, @intCast(pause)) });
            try m.explain(a, &client, name, e, pause);
            return pause;
        };
        try m.store.writeCertificate(m.gpa, name, &issued);
        try m.store.writeRetry(name, .{});
        std.crypto.secureZero(u8, @constCast(issued.key_pem));
        result.renewed += 1;
        m.say(name, "new certificate, valid until {d} (Unix time)", .{issued.chain.leaf.not_after});
        if (m.changed) |c| c.func(c.ctx, name);
        return renewal.min_check_s; // the server may have an opinion on the new one already
    }

    fn explain(m: *Manager, a: Allocator, client: *const acme.Client, name: []const u8, e: anyerror, pause: u64) !void {
        const p: acme.Problem = client.problem orelse .{ .type = "" };
        const why = if (e == error.ConnectionFailed or e == error.TlsFailed) (if (m.transport.last_error) |x| @errorName(x) else "") else "";
        m.say(name, "failed: {s} {s}{s} {s}; next attempt in {d} s", .{
            @errorName(e), why, try acme.printable(a, p.type), try acme.printable(a, p.detail), pause,
        });
        if (e == error.TermsNotAgreed) m.say(name, "terms of service: {s}", .{try acme.printable(a, client.terms orelse "?")});
        for (p.subproblems) |s| {
            m.say(name, "  {s}: {s}", .{ try acme.printable(a, if (s.identifier) |i| i.value else "?"), try acme.printable(a, s.detail) });
        }
    }

    /// The certificate in the store, if it can go on being used: whole, for these names, and
    /// not expired.
    fn load(m: *Manager, a: Allocator, names: []const []const u8, now: i64) !?acme.x509.Leaf {
        const text = try m.store.readCertificate(m.gpa, names[0]) orelse return null;
        defer Store.free(m.gpa, text);
        var cred = acme.tls.Credential.fromPem(a, text, text) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            m.say(names[0], "the file cannot be used ({s}); asking for a new certificate", .{@errorName(e)});
            return null;
        };
        defer cred.key.wipe();
        for (names) |n| if (!cred.answersFor(n)) {
            m.say(names[0], "the certificate lacks {s}; asking for a new one", .{n});
            return null;
        };
        const leaf = acme.x509.Leaf.parse(cred.chain[0]) catch return null;
        return if (now > leaf.not_after) null else leaf;
    }

    fn decide(m: *Manager, client: *acme.Client, leaf: *const acme.x509.Leaf, now: i64, next_look: ?i64, name: []const u8) !renewal.Decision {
        const info = client.renewalInfo(leaf) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => none: {
                m.say(name, "no renewal information: {s}", .{@errorName(e)});
                break :none null;
            },
        };
        const decision = renewal.decide(leaf, try m.store.certificateAge(name, now), info, now, next_look, client.env.entropy);
        if (decision == .renew) if (info) |i| if (i.explanation_url) |url| {
            m.say(name, "the server suggests renewal: {s}", .{try acme.printable(client.arena, url)});
        };
        return decision;
    }
};
