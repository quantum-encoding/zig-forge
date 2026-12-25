//! Compiled for freestanding targets by `zig build test`, so that nothing in the core can come to
//! need an operating system. Every public function of the client is reached from here.

const zpkg = @import("zpkg");
const std = @import("std");

export fn zpkg_check(c: *zpkg.client.Client, u: *zpkg.tuf.Updater, f: *const zpkg.tuf.Fetcher, io: *const zpkg.boot.Io, n: usize) usize {
    return run(c, u, f, io, n) catch |e| @intFromError(e);
}

fn run(c: *zpkg.client.Client, u: *zpkg.tuf.Updater, f: *const zpkg.tuf.Fetcher, io: *const zpkg.boot.Io, n: usize) !usize {
    switch (n) {
        0 => try c.setUp(""),
        1 => u.* = try c.refresh(f.*),
        2 => _ = try c.install(u, &.{}),
        3 => _ = try c.upgrade(u),
        4 => _ = try c.remove(&.{}),
        5 => _ = try c.rollback(null),
        6 => return (try c.verify()).len,
        7 => _ = try c.activate(),
        8 => _ = try c.confirm(),
        9 => _ = try c.collect(),
        10 => _ = try c.list(),
        11 => _ = try c.stored(),
        12 => {
            const s: zpkg.repo.Signer = try .fromSeed(c.arena, @splat(1));
            const by: zpkg.repo.RoleKeys = .{ .signers = &.{s}, .threshold = 1 };
            const root = try zpkg.repo.root(c.arena, .{ .version = 1, .expires = 1, .root = by, .timestamp = by, .snapshot = by, .targets = by }, &.{});
            return root.len;
        },
        13 => return switch (zpkg.boot.choose(io.*)) {
            .kernel => |k| k.image.len,
            else => 0,
        },
        else => {},
    }
    return 0;
}

pub const panic = std.debug.no_panic;
